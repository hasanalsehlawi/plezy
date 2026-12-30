import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:plezy/mpv/player/platform/tizen_stream_proxy.dart';

import 'matroska_test_file.dart';

void main() {
  late HttpServer upstream;
  late TizenStreamProxy proxy;
  final seen = <String?>[];
  const body = '0123456789';

  setUp(() async {
    seen.clear();
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      seen.add(request.headers.value('range'));
      final range = RegExp(r'bytes=(\d+)-').firstMatch(request.headers.value('range') ?? '');
      final start = range == null ? 0 : int.parse(range.group(1)!);
      final response = request.response;
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('content-range', 'bytes $start-9/10');
      }
      response.contentLength = body.length - start;
      response.write(body.substring(start));
      await response.close();
    });
    proxy = await TizenStreamProxy.start(
      Uri.parse('http://127.0.0.1:${upstream.port}/file.mkv?token=x'),
      const {},
      client: IOClient(HttpClient()),
    );
  });

  tearDown(() async {
    await proxy.close();
    await upstream.close(force: true);
  });

  /// The response exactly as it goes over the wire, header case included.
  Future<String> raw(String path, String range) async {
    final socket = await Socket.connect(proxy.url.host, proxy.url.port);
    socket.write('GET $path HTTP/1.1\r\nHost: x\r\nRange: $range\r\nConnection: close\r\n\r\n');
    final answer = await utf8.decodeStream(socket);
    socket.destroy();
    return answer;
  }

  test('relays a range with header names the TV recognises', () async {
    final answer = await raw(proxy.url.path, 'bytes=4-');

    expect(answer, startsWith('HTTP/1.1 206'));
    expect(answer, contains('Content-Range: bytes 4-9/10'));
    expect(answer, contains('Accept-Ranges: bytes'));
    expect(answer, contains('Content-Length: 6'));
    expect(answer, endsWith('456789'));
    expect(seen, ['bytes=4-']);
  });

  test('serves nothing under any other path', () async {
    expect(await raw('/file.mkv', 'bytes=0-'), startsWith('HTTP/1.1 404'));
    expect(seen, isEmpty);
  });

  group('a Matroska file', () {
    Future<TizenStreamProxy> open(Uint8List file, {int? cutAfter, List<String>? requests}) async {
      TizenStreamProxy.retryDelay = Duration.zero;
      final server = await serveFile(file, cutAfter: cutAfter, seen: requests);
      addTearDown(() => server.close(force: true));
      final proxy = await TizenStreamProxy.start(
        Uri.parse('http://127.0.0.1:${server.port}/file.mkv'),
        const {},
        client: IOClient(HttpClient()),
      );
      addTearDown(proxy.close);
      return proxy;
    }

    Future<(HttpClientResponse, List<int>)> fetch(Uri url, {String? range}) async {
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(url);
      if (range != null) request.headers.set('range', range);
      final response = await request.close();
      return (response, [await for (final chunk in response) ...chunk]);
    }

    /// The timestamps of the clusters in [data], in order.
    List<int> clusterTimes(List<int> data) => [
      for (var i = 0; i + 40 < data.length; i++)
        if (data[i] == 0x1F && data[i + 1] == 0x43 && data[i + 2] == 0xB6 && data[i + 3] == 0x75)
          // The cluster's header, its checksum and the timestamp's header.
          ByteData.sublistView(Uint8List.fromList(data.sublist(i + 34, i + 38))).getUint32(0),
    ];

    for (final cues in [true, false]) {
      test('starts at a later time ${cues ? 'from its index' : 'without an index'}', () async {
        final proxy = await open(matroskaFile(cues: cues, clusterSize: cues ? 2000 : 40000));

        final cut = await proxy.startAt(const Duration(seconds: 307));
        final (response, body) = await fetch(cut.url);

        // Without an index the search stops once it is close.
        final behind = const Duration(seconds: 307) - cut.start;
        expect(behind.inSeconds, inInclusiveRange(0, cues ? 9 : 60));
        final left = 60 - cut.start.inSeconds ~/ 10;
        expect(response.contentLength, body.length);
        expect(clusterTimes(body), [for (var i = 0; i < left; i++) i * 10000]);
        // The old checksums are gone.
        expect([
          for (var i = 0; i + 1 < body.length; i++)
            if (body[i] == 0xBF && body[i + 1] == 1) i,
        ], isEmpty);
      });
    }

    test('a skip ahead never lands back where it began', () async {
      final proxy = await open(matroskaFile());

      final cut = await proxy.startAt(const Duration(seconds: 309), after: const Duration(seconds: 301));

      expect(cut.start, const Duration(seconds: 310));
    });

    test('any range of a cut holds the same bytes as the whole', () async {
      final proxy = await open(matroskaFile());
      final cut = await proxy.startAt(const Duration(seconds: 200));
      final (_, whole) = await fetch(cut.url);

      for (final (from, to) in [(0, 99), (50, 5000), (30000, 30100), (whole.length - 10, whole.length - 1)]) {
        final (response, part) = await fetch(cut.url, range: 'bytes=$from-$to');
        expect(response.headers.value('content-range'), 'bytes $from-$to/${whole.length}');
        expect(part, whole.sublist(from, to + 1));
      }
    });

    test('a connection the server drops is picked up where it broke off', () async {
      final file = matroskaFile();
      final requests = <String>[];
      final proxy = await open(file, cutAfter: 50000, requests: requests);

      final (_, body) = await fetch(proxy.url, range: 'bytes=0-');

      expect(body, file);
      expect(requests, containsAllInOrder(['bytes=0-', 'bytes=50000-${file.length - 1}']));
    });

    test('a cut tells its own length and carries its index in front', () async {
      final proxy = await open(matroskaFile());
      final cut = await proxy.startAt(const Duration(seconds: 200));
      expect(cut.duration, const Duration(minutes: 10));
      final (_, body) = await fetch(cut.url);
      final again = await serveFile(Uint8List.fromList(body));
      addTearDown(() => again.close(force: true));

      final reread = await TizenStreamProxy.start(
        Uri.parse('http://127.0.0.1:${again.port}/cut.mkv'),
        const {},
        client: IOClient(HttpClient()),
      );
      addTearDown(reread.close);
      final part = await reread.startAt(const Duration(seconds: 105));

      expect(part.duration, const Duration(seconds: 400));
      expect(part.start, const Duration(seconds: 100));
    });

    test('a skip within what was fetched ahead asks the server nothing', () async {
      final requests = <String>[];
      final proxy = await open(matroskaFile(clusterSize: 200000), requests: requests);
      await fetch((await proxy.startAt(const Duration(seconds: 100))).url);
      requests.clear();

      final cut = await proxy.startAt(const Duration(seconds: 400));
      final (response, body) = await fetch(cut.url);

      expect(body, hasLength(response.contentLength));
      expect(requests, isEmpty);
    });

    test('quick skips leave every address usable', () async {
      final proxy = await open(matroskaFile());
      final cuts = await Future.wait([
        for (final s in [100, 200, 300]) proxy.startAt(Duration(seconds: s)),
      ]);

      for (final cut in cuts) {
        final (response, body) = await fetch(cut.url);
        expect(response.statusCode, 200);
        expect(body, hasLength(response.contentLength));
      }
    });

    test('another format is refused', () async {
      final proxy = await open(Uint8List(5000));

      await expectLater(proxy.startAt(const Duration(seconds: 5)), throwsFormatException);
    });
  });
}
