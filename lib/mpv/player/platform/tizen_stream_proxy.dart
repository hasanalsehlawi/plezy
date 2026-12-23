import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../../../utils/app_logger.dart';
import '../../../utils/platform_http_client_io.dart';

/// Hands one media file to the TV's player over the loopback interface.
///
/// The TV decides from the first response whether an HTTP source can seek, and
/// reads the header names case-sensitively: behind a proxy that sends
/// `accept-ranges` or `content-range` in lower case it refuses every seek with
/// "invalid state". This relays the server's bytes and range answers with the
/// header names spelled the way the player expects.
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

  static const _relayed = {
    'content-type': 'Content-Type',
    'content-length': 'Content-Length',
    'content-range': 'Content-Range',
    'accept-ranges': 'Accept-Ranges',
    'last-modified': 'Last-Modified',
    'etag': 'ETag',
  };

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

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    // The player drops connections whenever it seeks.
    unawaited(response.done.then<void>((_) {}, onError: (_) {}));
    try {
      if (request.uri.path != url.path || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final userAgent = request.headers.value(HttpHeaders.userAgentHeader);
      final forward = http.Request(request.method, _upstream)
        ..headers.addAll({'User-Agent': ?userAgent, ..._headers, 'Range': ?range, 'Accept-Encoding': 'identity'});
      final answer = await _client.send(forward).timeout(const Duration(seconds: 30));

      if (++_requests <= _loggedRequests) {
        appLogger.i(
          'TizenStreamProxy: ${request.method} range=${range ?? 'none'} -> ${answer.statusCode} '
          'content-range=${answer.headers['content-range'] ?? 'none'} '
          'accept-ranges=${answer.headers['accept-ranges'] ?? 'none'}',
        );
      }

      response.statusCode = answer.statusCode;
      final headers = {
        // A server answering a range request can seek, whether or not it says so.
        if (answer.statusCode == HttpStatus.partialContent) 'accept-ranges': 'bytes',
        ...answer.headers,
      };
      for (final MapEntry(:key, :value) in _relayed.entries) {
        final header = headers[key];
        if (header != null) response.headers.set(value, header, preserveHeaderCase: true);
      }
      if (request.method == 'HEAD') {
        unawaited(answer.stream.listen(null).cancel());
      } else {
        await response.addStream(answer.stream);
      }
      await response.close();
    } catch (e) {
      // Usually the player hanging up mid-transfer, which is not worth a line.
      if (_requests <= _loggedRequests) appLogger.d('TizenStreamProxy: request ended early', error: e.runtimeType);
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> close() async {
    await _server.close(force: true);
    _client.close();
  }
}
