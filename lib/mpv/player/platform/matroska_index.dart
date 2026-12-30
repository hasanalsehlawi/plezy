import 'dart:math';
import 'dart:typed_data';

/// Reads [length] bytes at [start]; fewer when the file ends first.
typedef RangeReader = Future<Uint8List> Function(int start, int length);

/// A cluster playback can start from.
typedef MatroskaCluster = ({Duration time, int ticks, int offset});

abstract final class _Id {
  static const ebml = 0x1A45DFA3;
  static const segment = 0x18538067;
  static const seekHead = 0x114D9B74;
  static const seek = 0x4DBB;
  static const seekId = 0x53AB;
  static const seekPosition = 0x53AC;
  static const info = 0x1549A966;
  static const timestampScale = 0x2AD7B1;
  static const duration = 0x4489;
  static const tracks = 0x1654AE6B;
  static const trackEntry = 0xAE;
  static const trackNumber = 0xD7;
  static const trackType = 0x83;
  static const codecId = 0x86;
  static const cluster = 0x1F43B675;
  static const timestamp = 0xE7;
  static const crc32 = 0xBF;
  static const voidElement = 0xEC;
  static const cues = 0x1C53BB6B;
  static const cuePoint = 0xBB;
  static const cueTime = 0xB3;
  static const cueTrackPositions = 0xB7;
  static const cueTrack = 0xF7;
  static const cueClusterPosition = 0xF1;
}

/// An element's id and where its payload lies. [size] is null when the file
/// leaves it unknown, as a live muxer does.
typedef _Element = ({int id, int start, int payload, int? size});

/// The element header at [at], or null when [data] ends inside it or holds no
/// valid header there.
_Element? _readHeader(Uint8List data, int at) {
  if (at < 0 || at >= data.length) return null;
  final idLength = data[at] == 0 ? 9 : 9 - data[at].bitLength;
  if (idLength > 4 || at + idLength >= data.length) return null;
  var id = 0;
  for (var i = 0; i < idLength; i++) {
    id = id << 8 | data[at + i];
  }
  final sizeAt = at + idLength;
  if (data[sizeAt] == 0) return null;
  final sizeLength = 9 - data[sizeAt].bitLength;
  if (sizeAt + sizeLength > data.length) return null;
  var size = data[sizeAt] & (0xFF >> sizeLength);
  var unknown = size == 0xFF >> sizeLength;
  for (var i = 1; i < sizeLength; i++) {
    size = size << 8 | data[sizeAt + i];
    unknown = unknown && data[sizeAt + i] == 0xFF;
  }
  return (id: id, start: at, payload: sizeAt + sizeLength, size: unknown ? null : size);
}

/// The complete child elements of [data] between [from] and [to].
Iterable<_Element> _children(Uint8List data, int from, int to) sync* {
  var at = from;
  while (at < to) {
    final element = _readHeader(data, at);
    final size = element?.size;
    if (element == null || size == null || element.payload + size > to) return;
    yield element;
    at = element.payload + size;
  }
}

int _uint(Uint8List data, _Element element) {
  var value = 0;
  for (var i = 0; i < element.size!; i++) {
    value = value << 8 | data[element.payload + i];
  }
  return value;
}

double _float(Uint8List data, _Element element) {
  final view = ByteData.sublistView(data, element.payload, element.payload + element.size!);
  return switch (element.size) {
    4 => view.getFloat32(0),
    8 => view.getFloat64(0),
    _ => 0,
  };
}

/// Where things are in a Matroska or WebM file, read with a few small range
/// requests. It finds the cluster to start from for a given time, so that a
/// player that cannot seek in the file can be handed a stream that begins
/// there: [headFor] the cluster, then the file from that cluster on, passed
/// through a [MatroskaRebaser].
class MatroskaIndex {
  MatroskaIndex._(
    this._read, {
    required this._ebml,
    required this._info,
    required this._tracks,
    required this._videoTrack,
    required this.end,
    required this.summary,
    required this._firstCluster,
    required this._scale,
    required this.duration,
    required this._cues,
  });

  final RangeReader _read;

  final Uint8List _ebml;
  final Uint8List _info;
  final Uint8List _tracks;
  final int _videoTrack;

  /// Where the clusters end; the elements behind them describe the original
  /// layout.
  final int end;

  /// What the file looks like, for the log.
  final String summary;

  final int _firstCluster;
  final int _scale;

  /// The length of the whole file; zero when it does not say.
  final Duration duration;
  final List<({int ticks, int offset})> _cues;

  static const _headLength = 256 * 1024;
  static const _maxElement = 32 * 1024 * 1024;

  /// Throws a [FormatException] when the file is not one this can read. Its
  /// [size] is asked for only after a first read.
  static Future<MatroskaIndex> load(RangeReader read, int Function() size) async {
    var window = await read(0, _headLength);
    final fileSize = size();
    var windowStart = 0;

    final ebml = _readHeader(window, 0);
    if (ebml == null || ebml.id != _Id.ebml || ebml.size == null) throw const FormatException('not Matroska');
    final segment = _readHeader(window, ebml.payload + ebml.size!);
    if (segment == null || segment.id != _Id.segment) throw const FormatException('no Matroska segment');
    final segmentStart = segment.payload;

    /// The element at file offset [at], with its bytes when [whole].
    Future<(_Element, Uint8List)?> elementAt(int at, {bool whole = false}) async {
      if (at < 0 || at >= fileSize) return null;
      if (at < windowStart || at + 12 > windowStart + window.length) {
        window = await read(at, _headLength);
        windowStart = at;
      }
      final header = _readHeader(window, at - windowStart);
      if (header == null) return null;
      if (!whole) return (header, window);
      final size = header.size;
      if (size == null || size > _maxElement) return null;
      final length = header.payload - header.start + size;
      final bytes = header.start + length <= window.length
          ? Uint8List.sublistView(window, header.start, header.start + length)
          : await read(at, length);
      if (bytes.length < length) return null;
      return (_readHeader(bytes, 0)!, bytes);
    }

    Uint8List? info;
    Uint8List? tracks;
    Uint8List? cueBytes;
    int? firstCluster;
    final listed = <int, int>{};
    void readSeekHead(_Element element, Uint8List bytes) {
      for (final seek in _children(bytes, element.payload, bytes.length).where((e) => e.id == _Id.seek)) {
        int? id;
        int? position;
        for (final child in _children(bytes, seek.payload, seek.payload + seek.size!)) {
          if (child.id == _Id.seekId) id = _uint(bytes, child);
          if (child.id == _Id.seekPosition) position = _uint(bytes, child);
        }
        if (id != null && position != null) listed.putIfAbsent(id, () => segmentStart + position!);
      }
    }

    var at = segmentStart;
    // Everything a player needs comes before the first cluster.
    while (at < fileSize) {
      final found = await elementAt(at);
      if (found == null) break;
      final (header, _) = found;
      if (header.id == _Id.cluster) {
        firstCluster = at;
        break;
      }
      final size = header.size;
      if (size == null) break;
      if (header.id case _Id.info || _Id.tracks || _Id.seekHead || _Id.cues) {
        final (element, bytes) = await elementAt(at, whole: true) ?? (throw const FormatException('truncated header'));
        switch (element.id) {
          case _Id.info:
            info = Uint8List.fromList(bytes);
          case _Id.tracks:
            tracks = Uint8List.fromList(bytes);
          case _Id.cues:
            cueBytes = Uint8List.fromList(bytes);
          case _Id.seekHead:
            readSeekHead(element, bytes);
        }
      }
      at += header.payload - header.start + size;
    }
    if (info == null || tracks == null || firstCluster == null) {
      throw const FormatException('no info, tracks or clusters at the start of the file');
    }

    var scale = 1000000;
    var durationTicks = 0.0;
    for (final child in _children(info, _readHeader(info, 0)!.payload, info.length)) {
      if (child.id == _Id.timestampScale) scale = _uint(info, child);
      if (child.id == _Id.duration) durationTicks = _float(info, child);
    }
    if (scale <= 0) throw const FormatException('invalid timestamp scale');

    int? videoTrack;
    final codecs = <String>[];
    final trackElements = _children(tracks, _readHeader(tracks, 0)!.payload, tracks.length);
    for (final entry in trackElements.where((e) => e.id == _Id.trackEntry)) {
      int? number;
      int? type;
      for (final child in _children(tracks, entry.payload, entry.payload + entry.size!)) {
        if (child.id == _Id.trackNumber) number = _uint(tracks, child);
        if (child.id == _Id.trackType) type = _uint(tracks, child);
        if (child.id == _Id.codecId) {
          codecs.add(String.fromCharCodes(tracks, child.payload, child.payload + child.size!));
        }
      }
      if (type == 1) videoTrack ??= number;
    }

    // Some muxers list the index only in a second seek head, at the end.
    final secondSeekHead = listed[_Id.seekHead];
    if (listed[_Id.cues] == null && secondSeekHead != null) {
      final found = await elementAt(secondSeekHead, whole: true);
      if (found != null && found.$1.id == _Id.seekHead) readSeekHead(found.$1, found.$2);
    }
    final listedCues = listed[_Id.cues];
    if (cueBytes == null && listedCues != null) {
      final found = await elementAt(listedCues, whole: true);
      if (found != null && found.$1.id == _Id.cues) cueBytes = found.$2;
    }
    final cues = cueBytes == null
        ? <({int ticks, int offset})>[]
        : _parseCues(cueBytes, segmentStart: segmentStart, videoTrack: videoTrack);
    cues.removeWhere((cue) => cue.offset < firstCluster! || cue.offset >= fileSize);

    final lastCluster = cues.isEmpty ? firstCluster : cues.last.offset;
    var end = fileSize;
    for (final MapEntry(key: id, value: offset) in listed.entries) {
      if (id != _Id.cluster && offset > lastCluster && offset < end) end = offset;
    }
    // Without cues nothing tells how far the clusters reach.
    if (cues.isEmpty) end = fileSize;

    final ebmlLength = ebml.payload + ebml.size!;
    final front = windowStart == 0 && window.length >= ebmlLength ? window : await read(0, ebmlLength);
    return MatroskaIndex._(
      read,
      ebml: Uint8List.fromList(Uint8List.sublistView(front, 0, ebmlLength)),
      info: info,
      tracks: tracks,
      videoTrack: videoTrack ?? 1,
      end: end,
      summary:
          'size=$fileSize firstCluster=$firstCluster '
          'cues=${cues.length}@${listedCues ?? (cueBytes == null ? 'none' : 'front')} codecs=${codecs.join(',')}',
      firstCluster: firstCluster,
      scale: scale,
      duration: _toDuration(durationTicks, scale),
      cues: cues,
    );
  }

  static List<({int ticks, int offset})> _parseCues(Uint8List data, {required int segmentStart, int? videoTrack}) {
    final cues = <({int ticks, int offset})>[];
    for (final point in _children(data, _readHeader(data, 0)!.payload, data.length)) {
      if (point.id != _Id.cuePoint) continue;
      int? ticks;
      int? offset;
      for (final child in _children(data, point.payload, point.payload + point.size!)) {
        if (child.id == _Id.cueTime) ticks = _uint(data, child);
        if (child.id != _Id.cueTrackPositions) continue;
        int? track;
        int? position;
        for (final part in _children(data, child.payload, child.payload + child.size!)) {
          if (part.id == _Id.cueTrack) track = _uint(data, part);
          if (part.id == _Id.cueClusterPosition) position = _uint(data, part);
        }
        // Only the picture's entries are places decoding can start.
        if (position != null && (videoTrack == null || track == videoTrack)) offset = segmentStart + position;
      }
      if (ticks != null && offset != null) cues.add((ticks: ticks, offset: offset));
    }
    return cues..sort((a, b) => a.ticks.compareTo(b.ticks));
  }

  static Duration _toDuration(num ticks, int scale) => Duration(microseconds: (ticks * scale / 1000).round());

  /// What goes in front of the clusters from [cluster] on: a segment with the
  /// file's info and tracks, and its index ahead of the clusters, where a
  /// player finds it without looking for it at the end. Times and places in it
  /// are those of the cut stream.
  Uint8List headFor(MatroskaCluster cluster) {
    final info = Uint8List.fromList(_info);
    for (final child in _children(info, _readHeader(info, 0)!.payload, info.length)) {
      if (child.id == _Id.crc32) info[child.start] = _Id.voidElement;
      if (child.id != _Id.duration) continue;
      final left = max<double>(0, _float(info, child) - cluster.ticks);
      final view = ByteData.sublistView(info, child.payload, child.payload + child.size!);
      if (child.size == 4) view.setFloat32(0, left);
      if (child.size == 8) view.setFloat64(0, left);
    }

    // Every number has a fixed width, so the lengths are known before the
    // places that depend on them.
    Uint8List cues(int clustersAt) => _master(_Id.cues, [
      for (final cue in _cues)
        if (cue.offset >= cluster.offset)
          _master(_Id.cuePoint, [
            _number(_Id.cueTime, max<int>(0, cue.ticks - cluster.ticks)),
            _master(_Id.cueTrackPositions, [
              _number(_Id.cueTrack, _videoTrack),
              _number(_Id.cueClusterPosition, clustersAt + cue.offset - cluster.offset),
            ]),
          ]),
    ]);
    Uint8List seekHead(List<(int, int)> entries) => _master(_Id.seekHead, [
      for (final (id, position) in entries)
        _master(_Id.seek, [_number(_Id.seekId, id, 4), _number(_Id.seekPosition, position)]),
    ]);

    final hasCues = _cues.any((cue) => cue.offset >= cluster.offset);
    final infoAt = seekHead([(_Id.info, 0), (_Id.tracks, 0), if (hasCues) (_Id.cues, 0)]).length;
    final tracksAt = infoAt + info.length;
    final cuesAt = tracksAt + _tracks.length;
    final clustersAt = cuesAt + (hasCues ? cues(0).length : 0);
    return (BytesBuilder(copy: false)
          ..add(_ebml)
          ..add(_header(_Id.segment, clustersAt + end - cluster.offset))
          ..add(seekHead([(_Id.info, infoAt), (_Id.tracks, tracksAt), if (hasCues) (_Id.cues, cuesAt)]))
          ..add(info)
          ..add(_tracks)
          ..add(hasCues ? cues(clustersAt) : Uint8List(0)))
        .toBytes();
  }

  static Uint8List _header(int id, int size) {
    final idLength = (id.bitLength + 7) ~/ 8;
    final data = Uint8List(idLength + 8);
    for (var i = 0; i < idLength; i++) {
      data[i] = id >> (8 * (idLength - 1 - i)) & 0xFF;
    }
    // An eight-byte size: a marker bit, then the number.
    for (var i = 1; i < 8; i++) {
      data[idLength + i] = size >> (8 * (7 - i)) & 0xFF;
    }
    data[idLength] = 1;
    return data;
  }

  static Uint8List _master(int id, List<Uint8List> children) {
    final payload = BytesBuilder(copy: false);
    children.forEach(payload.add);
    return (BytesBuilder(copy: false)
          ..add(_header(id, payload.length))
          ..add(payload.takeBytes()))
        .takeBytes();
  }

  static Uint8List _number(int id, int value, [int length = 8]) => _master(id, [
    Uint8List.fromList([for (var i = length - 1; i >= 0; i--) value >> (8 * i) & 0xFF]),
  ]);

  /// Where the index puts the start for [target]; null without an index.
  int? offsetFor(Duration target, {Duration? after}) => _cueFor(target, after)?.offset;

  ({int ticks, int offset})? _cueFor(Duration target, Duration? after) {
    if (_cues.isEmpty) return null;
    var index = _cues.lastIndexWhere((cue) => _toDuration(cue.ticks, _scale) <= target);
    if (index < 0) index = 0;
    if (after != null && target > after) {
      while (index < _cues.length - 1 && _toDuration(_cues[index].ticks, _scale) <= after) {
        index++;
      }
    }
    return _cues[index];
  }

  /// The cluster to start from for [target]: the last one at or before it.
  /// With [after], a target ahead of that point never lands back on or before
  /// it, so skipping forward always makes progress.
  Future<MatroskaCluster> locate(Duration target, {Duration? after}) async {
    final cue = _cueFor(target, after);
    if (cue == null) return _search(target);
    final offset = cue.offset;
    final cluster = _clusterIn(await _read(offset, 256), 0, offset);
    // An index that does not point at clusters is no index.
    return cluster ?? await _search(target);
  }

  /// The start of the last indexed cluster at or before byte [offset].
  int? clusterStartBefore(int offset) {
    int? start;
    for (final cue in _cues) {
      if (cue.offset <= offset && (start == null || cue.offset > start)) start = cue.offset;
    }
    return start;
  }

  /// Finds the cluster by looking into the file, for one without an index.
  Future<MatroskaCluster> _search(Duration target) async {
    var low = _clusterIn(await _read(_firstCluster, 256), 0, _firstCluster);
    if (low == null) throw const FormatException('unreadable first cluster');
    var highOffset = end;
    var highTime = duration > low.time ? duration : null;
    for (var step = 0; step < 16; step++) {
      final gap = target - low!.time;
      if (gap <= const Duration(seconds: 5) || highOffset - low.offset < 256 * 1024) break;
      final span = highTime == null ? 0 : (highTime - low.time).inMilliseconds;
      // Aim a little early: overshooting costs another round.
      var share = span <= 0 ? 0.5 : (gap.inMilliseconds - 2000) / span;
      if (step.isOdd) share = (share + 0.5) / 2;
      final probe = low.offset + 1 + ((highOffset - low.offset - 1) * share.clamp(0.01, 0.99)).round();
      final found = await _nextCluster(probe, highOffset);
      if (found == null || found.time > target) {
        highOffset = probe;
        if (found != null) highTime = found.time;
      } else {
        low = found;
      }
    }
    return low!;
  }

  Future<MatroskaCluster?> _nextCluster(int from, int limit) async {
    const step = 1024 * 1024;
    // Longer than a cluster's header, so none is missed between two reads.
    const overlap = 64;
    for (var at = from; at < limit && at - from < _maxElement; at += step - overlap) {
      final data = await _read(at, step);
      for (var i = 0; i + overlap <= data.length; i++) {
        if (data[i] != 0x1F || data[i + 1] != 0x43 || data[i + 2] != 0xB6 || data[i + 3] != 0x75) continue;
        if (at + i >= limit) return null;
        final cluster = _clusterIn(data, i, at + i);
        if (cluster != null) return cluster;
      }
      if (data.length < step) return null;
    }
    return null;
  }

  MatroskaCluster? _clusterIn(Uint8List data, int at, int offset) {
    final header = _readHeader(data, at);
    if (header == null || header.id != _Id.cluster) return null;
    for (final child in _children(data, header.payload, data.length)) {
      if (child.id == _Id.timestamp && child.size! <= 8) {
        final ticks = _uint(data, child);
        return (time: _toDuration(ticks, _scale), ticks: ticks, offset: offset);
      }
      if (child.id != _Id.crc32 && child.id != _Id.voidElement) return null;
    }
    return null;
  }
}

/// Moves the clusters of a stream [ticks] earlier without changing its length,
/// so that a file cut at a later cluster starts at zero. The bytes fed in have
/// to begin at an element of the segment.
class MatroskaRebaser {
  MatroskaRebaser(this.ticks);

  final int ticks;

  Uint8List _held = Uint8List(0);
  int _skip = 0;
  bool _lost = false;

  /// What can be sent on of everything fed in so far; a header split between
  /// two chunks is held back until the rest of it arrives.
  List<int> convert(List<int> chunk) {
    if (_lost) return chunk;
    if (_held.isEmpty && _skip >= chunk.length) {
      _skip -= chunk.length;
      return chunk;
    }
    final data = Uint8List(_held.length + chunk.length)
      ..setAll(0, _held)
      ..setAll(_held.length, chunk);
    var at = _skip;
    while (at < data.length) {
      final element = _readHeader(data, at);
      if (element == null) {
        if (data.length - at < 12) break;
        // Damaged data: hand the rest over as it is.
        _lost = true;
        at = data.length;
        break;
      }
      // A cluster is entered, so its own size does not matter.
      if (element.id == _Id.cluster) {
        at = element.payload;
        continue;
      }
      final size = element.size;
      if (size == null) {
        _lost = true;
        at = data.length;
        break;
      }
      final next = element.payload + size;
      if (element.id == _Id.timestamp && size <= 8) {
        if (next > data.length) break;
        var value = _uint(data, element) - ticks;
        if (value < 0) value = 0;
        for (var i = next - 1; i >= element.payload; i--) {
          data[i] = value & 0xFF;
          value >>= 8;
        }
      } else if (element.id == _Id.crc32 && size == 4) {
        // The checksum no longer holds once the timestamp has changed.
        data[at] = _Id.voidElement;
      }
      at = next;
    }
    if (at >= data.length) {
      _skip = at - data.length;
      _held = Uint8List(0);
      return data;
    }
    _skip = 0;
    _held = Uint8List.fromList(Uint8List.sublistView(data, at));
    return Uint8List.sublistView(data, 0, at);
  }

  /// Whatever is still held back when the stream ends.
  List<int> close() {
    final rest = _held;
    _held = Uint8List(0);
    return rest;
  }
}
