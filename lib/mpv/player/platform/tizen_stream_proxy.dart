import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../../../utils/app_logger.dart';
import '../../../utils/platform_http_client_io.dart';
import 'matroska_index.dart';
import 'tizen_read_ahead.dart';

/// An address at which a file starts at [start], and the length of the whole
/// file; zero when that is unknown.
typedef TizenCut = ({Uri url, Duration start, Duration duration});

typedef _Cut = ({Uint8List head, MatroskaIndex index, MatroskaCluster cluster});

/// Hands one media file to the TV's player over the loopback interface.
///
/// The TV decides from the first response whether an HTTP source can seek, and
/// reads the header names case-sensitively: behind a server that sends
/// `accept-ranges` or `content-range` in lower case it refuses every seek with
/// "invalid state". This relays the server's bytes and range answers with the
/// header names spelled the way the player expects.
///
/// Some files it will not seek in even then. For a Matroska file [startAt]
/// makes the seek here instead: it gives out an address at which the file
/// begins at the wanted time.
///
/// A connection the server drops is picked up where it broke off, so that a
/// long pause does not reach the player as the end of the file. What the player
/// is about to need is fetched ahead ([TizenReadAhead]).
class TizenStreamProxy {
  TizenStreamProxy._(this._server, this._client, this._upstream, this._headers, this.url);

  final HttpServer _server;
  final http.Client _client;
  final Uri _upstream;
  final Map<String, String> _headers;

  /// What the player opens instead of the server's address.
  final Uri url;

  /// Only the first requests of a file are logged; a player can make hundreds.
  static const _loggedRequests = 12;
  int _requests = 0;

  @visibleForTesting
  static Duration retryDelay = const Duration(milliseconds: 500);

  static const _maxRetries = 5;

  /// A request this close to the file's end looks something up there, and is
  /// not where playback goes on.
  static const _tail = 4 << 20;

  static const _relayed = {
    'content-type': 'Content-Type',
    'content-length': 'Content-Length',
    'content-range': 'Content-Range',
    'accept-ranges': 'Accept-Ranges',
    'last-modified': 'Last-Modified',
    'etag': 'ETag',
  };

  static final _contentRange = RegExp(r'bytes (\d+)-(\d+)/(\d+)');

  bool _closed = false;
  Future<MatroskaIndex>? _index;
  int? _fileSize;

  /// The cuts [startAt] made last, by the path they are served under. Quick
  /// skips ask for the next one before the last is opened.
  final Map<String, _Cut> _served = {};
  int _cuts = 0;

  TizenReadAhead? _readAhead;

  static Future<TizenStreamProxy> start(Uri upstream, Map<String, String> headers, {http.Client? client}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.defaultResponseHeaders.clear();
    // Other apps on the TV can reach loopback; the path keeps them out.
    final random = Random.secure();
    final secret = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final name = upstream.pathSegments.isEmpty ? 'media' : upstream.pathSegments.last;
    final url = Uri(scheme: 'http', host: server.address.address, port: server.port, pathSegments: [secret, name]);
    final proxy = TizenStreamProxy._(server, client ?? createPlatformClient(), upstream, headers, url);
    server.listen((request) => unawaited(proxy._serve(request)));
    return proxy;
  }

  /// An address where the file starts at (or just before) [target], and the
  /// time it really starts at. With [after], a target beyond that point is not
  /// answered with a start at or before it.
  ///
  /// Throws when the file is not Matroska or the server does not serve ranges.
  Future<TizenCut> startAt(Duration target, {Duration? after}) async {
    final index = await (_index ??= _loadIndex());
    // Start fetching where the player will: by the time it asks, it is there.
    if (index.offsetFor(target, after: after) case final offset?) _aheadFrom(offset);
    final cluster = await index.locate(target, after: after);
    _aheadFrom(cluster.offset);
    final cut = url.replace(pathSegments: [url.pathSegments.first, '${++_cuts}', url.pathSegments.last]);
    _served[cut.path] = (head: index.headFor(cluster), index: index, cluster: cluster);
    if (_served.length > 4) _served.remove(_served.keys.first);
    appLogger.i(
      'TizenStreamProxy: start for ${target.inMilliseconds}ms is '
      '${cluster.time.inMilliseconds}ms at byte ${cluster.offset}',
    );
    return (url: cut, start: cluster.time, duration: index.duration);
  }

  /// Looks up now what the first [startAt] needs.
  Future<void> prepare() async => await (_index ??= _loadIndex());

  /// Fetches from [offset] on, unless that is under way already. [first] is an
  /// answer that delivers it.
  TizenReadAhead _aheadFrom(int offset, {http.StreamedResponse? first}) {
    final current = _readAhead;
    if (first == null && current != null && current.covers(offset)) return current;
    current?.close();
    return _readAhead = TizenReadAhead(offset, _bytes(offset, _fileSize!, first: first));
  }

  /// The file's bytes from [start] up to [end], out of what was fetched ahead
  /// as far as possible.
  Stream<List<int>> _content(int start, int end) async* {
    var at = start;
    final ahead = _readAhead;
    if (ahead != null && ahead.covers(at)) {
      try {
        await for (final chunk in ahead.read(at, end)) {
          at += chunk.length;
          yield chunk;
        }
      } catch (e) {
        if (_closed) return;
        appLogger.w('TizenStreamProxy: fetching ahead failed', error: e.runtimeType);
      }
    }
    if (at < end && !_closed) yield* _bytes(at, end);
  }

  Future<MatroskaIndex> _loadIndex() async {
    try {
      final index = await MatroskaIndex.load(_read, () => _fileSize!);
      appLogger.i('TizenStreamProxy: Matroska ${index.summary}');
      return index;
    } catch (e) {
      // A lost connection may be back at the next try; a wrong format is not.
      if (e is! FormatException) _index = null;
      rethrow;
    }
  }

  Future<http.StreamedResponse> _request(String method, String? range, {String? userAgent}) {
    final request = http.Request(method, _upstream)
      ..headers.addAll({'User-Agent': ?userAgent, ..._headers, 'Range': ?range, 'Accept-Encoding': 'identity'});
    return _client.send(request).timeout(const Duration(seconds: 30));
  }

  Future<Uint8List> _read(int start, int length) async {
    final data = BytesBuilder(copy: false);
    await for (final chunk in _content(start, start + length)) {
      data.add(chunk);
    }
    return data.takeBytes();
  }

  /// The file's bytes from [start] up to [end] or the file's end, asking the
  /// server again whenever it stops early. [first] is an answer that already
  /// delivers them.
  Stream<List<int>> _bytes(int start, int end, {http.StreamedResponse? first}) async* {
    var at = start;
    var failures = 0;
    var answer = first;
    while (at < min(end, _fileSize ?? end)) {
      Object? problem;
      try {
        if (answer == null) {
          answer = await _request('GET', 'bytes=$at-${end - 1}');
          final range = _contentRange.firstMatch(answer.headers['content-range'] ?? '');
          if (answer.statusCode != HttpStatus.partialContent || range == null || int.parse(range.group(1)!) != at) {
            unawaited(answer.stream.listen(null).cancel());
            if (answer.statusCode < 500) throw FormatException('HTTP ${answer.statusCode} for a range');
            throw HttpException('HTTP ${answer.statusCode}');
          }
          _fileSize = int.parse(range.group(3)!);
        }
        // Counts only while data is wanted, not while the player is full.
        await for (final chunk in answer.stream.timeout(const Duration(seconds: 30))) {
          failures = 0;
          at += chunk.length;
          yield chunk;
        }
      } on FormatException {
        // Asking again will not make this server serve ranges.
        rethrow;
      } catch (e) {
        problem = e;
      }
      answer = null;
      if (_closed) return;
      if (at >= min(end, _fileSize ?? end)) return;
      if (++failures > _maxRetries) throw problem ?? const HttpException('the server keeps ending the file early');
      appLogger.w('TizenStreamProxy: connection lost at byte $at, retrying', error: problem?.runtimeType);
      await Future<void>.delayed(retryDelay * failures);
      if (_closed) return;
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    // The player drops connections whenever it seeks.
    unawaited(response.done.then<void>((_) {}, onError: (_) {}));
    final cut = _served[request.uri.path];
    var answered = false;
    try {
      final known = request.uri.path == url.path || cut != null;
      if (!known || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (cut != null) {
        answered = true;
        await _serveCut(request, cut);
        return;
      }
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final answer = await _request(
        request.method,
        range,
        userAgent: request.headers.value(HttpHeaders.userAgentHeader),
      );
      _log(
        request,
        '${answer.statusCode} content-range=${answer.headers['content-range'] ?? 'none'} '
        'content-length=${answer.headers['content-length'] ?? 'none'} '
        'content-type=${answer.headers['content-type'] ?? 'none'}',
      );

      final served = answer.statusCode == HttpStatus.partialContent
          ? _contentRange.firstMatch(answer.headers['content-range'] ?? '')
          : null;
      final start = served == null ? 0 : int.parse(served.group(1)!);
      final end = served == null ? 0 : int.parse(served.group(2)!) + 1;
      if (served != null) _fileSize = int.parse(served.group(3)!);

      response.statusCode = answer.statusCode;
      final headers = {
        // A server answering a range request can seek, whether or not it says so.
        if (answer.statusCode == HttpStatus.partialContent) 'accept-ranges': 'bytes',
        // Without a length the answer would go out chunked, which cannot seek.
        if (served != null) 'content-length': '${end - start}',
        ...answer.headers,
      };
      for (final MapEntry(:key, :value) in _relayed.entries) {
        final header = headers[key];
        if (header != null) response.headers.set(value, header, preserveHeaderCase: true);
      }
      answered = true;
      if (request.method == 'HEAD') {
        unawaited(answer.stream.listen(null).cancel());
      } else {
        if (served == null) {
          await response.addStream(answer.stream);
        } else if (end == _fileSize && end - start > _tail) {
          if (_readAhead?.covers(start) ?? false) {
            unawaited(answer.stream.listen(null).cancel());
          } else {
            _aheadFrom(start, first: answer);
          }
          await response.addStream(_content(start, end));
        } else {
          await response.addStream(_bytes(start, end, first: answer));
        }
      }
      await response.close();
    } catch (e) {
      // Once the answer is under way this is usually the player hanging up.
      if (answered) {
        appLogger.d('TizenStreamProxy: request ended early', error: e.runtimeType);
      } else {
        appLogger.w('TizenStreamProxy: the server did not answer', error: e.runtimeType);
        response.statusCode = HttpStatus.badGateway;
      }
      try {
        await response.close();
      } catch (_) {}
    }
  }

  void _log(HttpRequest request, String outcome) {
    if (++_requests > _loggedRequests) return;
    final range = request.headers.value(HttpHeaders.rangeHeader) ?? 'none';
    appLogger.i('TizenStreamProxy: ${request.method} range=$range -> $outcome');
  }

  /// Serves the head for the cut followed by the file from its cluster on,
  /// moved to start at zero.
  Future<void> _serveCut(HttpRequest request, _Cut cut) async {
    final response = request.response;
    final (head: prefix, :index, :cluster) = cut;
    final length = prefix.length + index.end - cluster.offset;
    final range = RegExp(
      r'^bytes=(\d+)-(\d*)$',
    ).firstMatch(request.headers.value(HttpHeaders.rangeHeader)?.trim() ?? '');
    final from = range == null ? 0 : int.parse(range.group(1)!);
    final to = min<int>(length, (int.tryParse(range?.group(2) ?? '') ?? length - 1) + 1);
    if (from >= to) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set('Content-Range', 'bytes */$length', preserveHeaderCase: true);
      _log(request, 'cut, outside its $length bytes');
      await response.close();
      return;
    }
    response.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
    void header(String name, String value) => response.headers.set(name, value, preserveHeaderCase: true);
    header('Content-Type', 'video/x-matroska');
    header('Content-Length', '${to - from}');
    header('Accept-Ranges', 'bytes');
    if (range != null) header('Content-Range', 'bytes $from-${to - 1}/$length');
    _log(request, 'cut ${response.statusCode}, bytes $from-${to - 1}/$length');
    if (request.method != 'HEAD') await response.addStream(_cutBytes(prefix, index, cluster, from, to));
    await response.close();
  }

  Stream<List<int>> _cutBytes(Uint8List prefix, MatroskaIndex index, MatroskaCluster cluster, int from, int to) async* {
    if (from < prefix.length) yield Uint8List.sublistView(prefix, from, min<int>(to, prefix.length));
    if (to <= prefix.length) return;
    // Clusters can only be moved from a cluster's start on, so begin at the
    // last one known before the wanted byte and drop what comes before it.
    final wanted = cluster.offset + max<int>(0, from - prefix.length);
    final start = max<int>(cluster.offset, index.clusterStartBefore(wanted) ?? cluster.offset);
    var drop = wanted - start;
    var left = to - max<int>(from, prefix.length);
    final rebaser = MatroskaRebaser(cluster.ticks);
    List<int> take(List<int> data) {
      if (drop >= data.length) {
        drop -= data.length;
        return const [];
      }
      final part = data.sublist(drop, min(data.length, drop + left));
      drop = 0;
      left -= part.length;
      return part;
    }

    // A seek of the player's own; a look at a few bytes is not worth moving for.
    if (left > _tail) _aheadFrom(start);
    await for (final chunk in _content(start, index.end)) {
      final part = take(rebaser.convert(chunk));
      if (part.isNotEmpty) yield part;
      if (left <= 0) return;
    }
    final rest = take(rebaser.close());
    if (rest.isNotEmpty) yield rest;
  }

  Future<void> close() async {
    _closed = true;
    _readAhead?.close();
    await _server.close(force: true);
    _client.close();
  }
}
