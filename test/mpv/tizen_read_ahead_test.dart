import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/tizen_read_ahead.dart';

void main() {
  /// Numbered bytes in chunks of ten, counting how many were taken.
  (Stream<List<int>>, List<int>) source(int from, int to) {
    final taken = <int>[];
    Stream<List<int>> chunks() async* {
      for (var at = from; at < to; at += 10) {
        taken.add(at);
        yield Uint8List.fromList([for (var i = at; i < at + 10; i++) i & 0xFF]);
      }
    }

    return (chunks(), taken);
  }

  Future<List<int>> collect(Stream<List<int>> stream) async => [await for (final chunk in stream) ...chunk];

  test('fetches only so far ahead, and on as it is read', () async {
    final (stream, taken) = source(100, 1000);
    final ahead = TizenReadAhead(100, stream, ahead: 100, behind: 50);
    addTearDown(ahead.close);
    await pumpEventQueue();
    expect(taken.length, inInclusiveRange(10, 12));

    expect(await collect(ahead.read(100, 1000)), [for (var i = 100; i < 1000; i++) i & 0xFF]);
    expect(taken, hasLength(90));
  });

  test('keeps a stretch behind the reader, and says when bytes are gone', () async {
    final (stream, _) = source(0, 1000);
    final ahead = TizenReadAhead(0, stream, ahead: 100, behind: 50);
    addTearDown(ahead.close);
    await collect(ahead.read(0, 500));

    expect(ahead.covers(460), isTrue);
    expect(await collect(ahead.read(455, 475)), [for (var i = 455; i < 475; i++) i & 0xFF]);
    expect(ahead.covers(300), isFalse);
    expect(await collect(ahead.read(300, 310)), isEmpty);
  });

  test('closing lets a waiting reader go, and a failure reaches it', () async {
    final silent = TizenReadAhead(0, StreamController<List<int>>().stream);
    final waiting = collect(silent.read(0, 10));
    await pumpEventQueue();
    silent.close();
    expect(await waiting, isEmpty);

    final failed = TizenReadAhead(0, Stream.error(StateError('lost')));
    addTearDown(failed.close);
    await expectLater(collect(failed.read(0, 10)), throwsStateError);
    expect(failed.covers(0), isFalse);
  });
}
