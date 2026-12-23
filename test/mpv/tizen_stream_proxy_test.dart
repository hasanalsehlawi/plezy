import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:plezy/mpv/player/platform/tizen_stream_proxy.dart';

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
}
