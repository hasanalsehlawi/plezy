import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

/// The stretch of a file around where it is being read, fetched ahead of the
/// reader over a single connection and kept for a while behind it.
///
/// It carries playback over a slow moment of the network, and a short skip is
/// answered from it without asking the server again.
class TizenReadAhead {
  /// [source] delivers the file's bytes from [start] on, up to the file's end.
  TizenReadAhead(this.start, Stream<List<int>> source, {this.ahead = 32 << 20, this.behind = 8 << 20})
    : _from = start,
      _end = start,
      _reader = start {
    _source = source.listen(
      _add,
      onError: (Object error) {
        _error = error;
        _finish();
      },
      onDone: _finish,
      cancelOnError: true,
    );
  }

  final int start;
  final int ahead;
  final int behind;

  late final StreamSubscription<List<int>> _source;
  final ListQueue<Uint8List> _chunks = ListQueue();
  int _from;
  int _end;

  /// How many chunks were dropped from the front.
  int _dropped = 0;

  /// How far the newest reader has come.
  int _reader;
  bool _done = false;
  bool _closed = false;
  Object? _error;
  Completer<void> _changed = Completer();

  /// Still open, and neither dropped [at] already nor far from having it.
  bool covers(int at) => !_closed && _error == null && at >= _from && at <= _end + (1 << 20);

  bool get closed => _closed;

  void _notify() {
    final changed = _changed;
    _changed = Completer();
    changed.complete();
  }

  void _add(List<int> data) {
    if (_closed) return;
    final chunk = data is Uint8List ? data : Uint8List.fromList(data);
    _chunks.add(chunk);
    _end += chunk.length;
    _balance();
    _notify();
  }

  void _finish() {
    _done = true;
    if (!_closed) _notify();
  }

  /// Drops what lies too far behind the reader and fetches only while there is
  /// room ahead of it.
  void _balance() {
    while (_chunks.isNotEmpty && _from + _chunks.first.length <= _reader - behind) {
      _from += _chunks.removeFirst().length;
      _dropped++;
    }
    if (_done) return;
    final full = _end - _reader >= ahead;
    if (full && !_source.isPaused) _source.pause();
    // Not at every chunk, which would leave the connection stuttering.
    if (!full && _source.isPaused && _end - _reader < ahead - min(ahead ~/ 4, 4 << 20)) _source.resume();
  }

  /// The bytes from [from] up to [to] or the file's end. Ends early when they
  /// are no longer kept or this is closed; the reader has to look elsewhere
  /// for the rest then. Fails when fetching them did.
  Stream<Uint8List> read(int from, int to) async* {
    var at = from;
    _reader = at;
    _balance();
    // The chunk that holds [at], counted from the first one ever fetched.
    int? number;
    var chunkStart = 0;
    while (at < to && !_closed && at >= _from) {
      if (at >= _end) {
        if (_error case final error?) throw error;
        if (_done) return;
        await _changed.future;
        continue;
      }
      if (number == null) {
        number = _dropped;
        chunkStart = _from;
        for (final chunk in _chunks) {
          if (at < chunkStart + chunk.length) break;
          chunkStart += chunk.length;
          number = number! + 1;
        }
      }
      final chunk = _chunks.elementAt(number! - _dropped);
      final part = Uint8List.sublistView(chunk, at - chunkStart, min(chunk.length, to - chunkStart));
      at += part.length;
      if (at == chunkStart + chunk.length) {
        chunkStart += chunk.length;
        number++;
      }
      _reader = at;
      _balance();
      yield part;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _chunks.clear();
    unawaited(_source.cancel());
    _changed.complete();
  }
}
