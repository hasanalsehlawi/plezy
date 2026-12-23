import 'dart:io';
import 'dart:typed_data';

List<int> element(List<int> id, List<int> payload) => [
  ...id,
  // An eight-byte size, as muxers that patch it later write.
  0x01,
  for (var shift = 48; shift >= 0; shift -= 8) (payload.length >> shift) & 0xFF,
  ...payload,
];

List<int> number(int value, [int length = 4]) => [for (var i = length - 1; i >= 0; i--) (value >> (8 * i)) & 0xFF];

const clusterId = [0x1F, 0x43, 0xB6, 0x75];
const _cuesId = [0x1C, 0x53, 0xBB, 0x6B];

/// A Matroska file with a video and an audio track, ten minutes long, with a
/// cluster every ten seconds and its index behind them, or without one.
Uint8List matroskaFile({bool cues = true, int clusterSize = 2000}) {
  final info = element(
    [0x15, 0x49, 0xA9, 0x66],
    [
      ...element([0x2A, 0xD7, 0xB1], number(1000000)),
      ...element([0x44, 0x89], (ByteData(8)..setFloat64(0, 600000)).buffer.asUint8List()),
    ],
  );
  List<int> track(int id, int type, String codec) => element(
    [0xAE],
    [
      ...element([0xD7], [id]),
      ...element([0x83], [type]),
      ...element([0x86], codec.codeUnits),
    ],
  );
  final tracks = element([0x16, 0x54, 0xAE, 0x6B], [...track(1, 1, 'V_MPEGH/ISO/HEVC'), ...track(2, 2, 'A_EAC3')]);

  List<int> seekHead(int cuesAt) => element(
    [0x11, 0x4D, 0x9B, 0x74],
    element(
      [0x4D, 0xBB],
      [
        ...element([0x53, 0xAB], _cuesId),
        ...element([0x53, 0xAC], number(cuesAt)),
      ],
    ),
  );

  final offsets = <int>[];
  final clusters = <int>[];
  final before = seekHead(0).length + info.length + tracks.length;
  for (var i = 0; i < 60; i++) {
    offsets.add(before + clusters.length);
    clusters.addAll(
      element(clusterId, [
        ...element([0xBF], [1, 2, 3, 4]),
        ...element([0xE7], number(i * 10000)),
        ...element([0xA3], [0x81, 0, 0, 0x80, ...List.filled(clusterSize, i)]),
      ]),
    );
  }
  final index = element(_cuesId, [
    for (final (i, offset) in offsets.indexed) ...[
      ...element(
        [0xBB],
        [
          ...element([0xB3], number(i * 10000)),
          ...element(
            [0xB7],
            [
              ...element([0xF7], [1]),
              ...element([0xF1], number(offset)),
            ],
          ),
        ],
      ),
      // An entry for the audio, which is no place to start the picture from.
      ...element(
        [0xBB],
        [
          ...element([0xB3], number(i * 10000 + 5000)),
          ...element(
            [0xB7],
            [
              ...element([0xF7], [2]),
              ...element([0xF1], number(offset)),
            ],
          ),
        ],
      ),
    ],
  ]);
  final segment = [
    ...cues ? seekHead(before + clusters.length) : element([0xEC], List.filled(seekHead(0).length - 9, 0)),
    ...info,
    ...tracks,
    ...clusters,
    if (cues) ...index,
  ];
  return Uint8List.fromList([
    ...element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], 'matroska'.codeUnits)),
    ...element([0x18, 0x53, 0x80, 0x67], segment),
  ]);
}

/// Serves [file] with range support; [cutAfter] ends every answer early.
Future<HttpServer> serveFile(Uint8List file, {int? cutAfter, List<String>? seen}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final header = request.headers.value('range') ?? '';
    seen?.add(header);
    final range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header)!;
    final start = int.parse(range.group(1)!);
    final last = int.tryParse(range.group(2)!) ?? file.length - 1;
    final end = (last < file.length ? last : file.length - 1) + 1;
    final response = request.response
      ..statusCode = HttpStatus.partialContent
      ..contentLength = end - start;
    response.headers.set('content-range', 'bytes $start-${end - 1}/${file.length}');
    try {
      if (cutAfter != null && end - start > cutAfter) {
        response.add(Uint8List.sublistView(file, start, start + cutAfter));
        await response.flush();
        await response.close();
        return;
      }
      response.add(Uint8List.sublistView(file, start, end));
      await response.close();
    } catch (_) {
      // Closing short of the announced length is the point of [cutAfter].
    }
  });
  return server;
}
