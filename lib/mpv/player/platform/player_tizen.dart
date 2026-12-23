import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:video_player_videohole/video_player.dart' as tizen;

import '../../../utils/app_logger.dart';
import '../../../utils/platform_http_client_io.dart';
import '../../models.dart';
import '../player_base.dart';
import 'subtitle_cues.dart';
import 'tizen_stream_proxy.dart';

/// Samsung Tizen TV backend on the TV's own media player, through Samsung's
/// `video_player_videohole` plugin. Video is decoded onto a hardware plane
/// behind the Flutter window and shows through the hole that
/// `TizenVideoSurface` punches.
///
/// The plugin is driven from Dart, so its state is translated into the property
/// and event calls [PlayerBase] already understands.
///
/// What the platform player cannot do: no mpv properties, shaders or audio
/// filters; only Cookie and User-Agent request headers; subtitles are drawn as
/// plain text, and image-based subtitle tracks are not drawn at all.
class PlayerTizen extends PlayerBase {
  PlayerTizen({this.audioOnly = false, this.useStreamProxy = true});

  /// Whether files are opened through [TizenStreamProxy].
  final bool useStreamProxy;
  TizenStreamProxy? _proxy;

  /// How long to wait before each further try at a resume point the TV refused.
  static const _resumeRetryDelays = [Duration(milliseconds: 500), Duration(seconds: 1), Duration(seconds: 2)];

  /// The plugin queues seeks behind the one in flight, so a completion the TV
  /// never reports would otherwise hold up every later one.
  @visibleForTesting
  static Duration seekTimeout = const Duration(seconds: 8);

  /// How long to collect further skips before the source is opened again for
  /// one; holding a skip button sends several a second.
  @visibleForTesting
  static Duration reopenDelay = const Duration(milliseconds: 250);

  /// How far playback has to fall back, without a seek, to count as restarted.
  static const _restartMargin = Duration(seconds: 10);

  static const _reopenTimeout = Duration(seconds: 40);

  /// Used for music: nothing ever puts this player's video on screen.
  final bool audioOnly;

  /// The plugin's controller for the open source; the surface rebuilds on it.
  final ValueNotifier<tizen.VideoPlayerController?> controller = ValueNotifier(null);

  /// Text the subtitle overlay shows right now; empty when there is none.
  final ValueNotifier<String> subtitleText = ValueNotifier('');

  final ValueNotifier<int> boxFitMode = ValueNotifier(0);

  int _generation = 0;
  double _volume = 100;
  double _rate = 1;
  bool? _lastPlaying;
  bool? _lastBuffering;
  bool _lastCompleted = false;
  bool _failed = false;

  /// Set once the source sits at its resume point. The position the plugin
  /// reports before then would overwrite the one the open was asked for.
  bool _ready = false;

  /// Set once the TV refused to seek in this file. Later seeks open the file
  /// again at the wanted time instead ([_reopenAt]).
  bool _seeksByReopening = false;

  /// That did not work for this file either.
  bool _cannotReopen = false;

  /// Where the open source starts in the file; not zero once it was reopened.
  Duration _sourceStart = Duration.zero;

  /// The position reported last, unless a seek came after it.
  Duration? _lastPosition;

  int _seeksInFlight = 0;

  Duration? _reopenTarget;
  Future<bool>? _reopening;

  /// What the open source is meant to be doing, to carry over to the next.
  bool _wantsPlaying = false;
  tizen.Track? _chosenAudio;
  tizen.Track? _chosenText;

  List<Map<String, Object?>> _trackList = const [];
  String _subtitleId = SubtitleTrack.off.id;
  List<SubtitleCue> _cues = const [];
  final Map<String, List<SubtitleCue>> _cueCache = {};
  bool _subtitlesVisible = true;
  Duration _subtitleDelay = Duration.zero;

  @override
  bool get usesNativeChannels => false;

  // Never listened on or invoked: see [usesNativeChannels].
  @override
  MethodChannel get methodChannel => const MethodChannel('com.plezy/tizen_player');

  @override
  EventChannel get eventChannel => const EventChannel('com.plezy/tizen_player/events');

  @override
  String get logPrefix => 'TizenPlayer';

  @override
  String get playerType => 'tizen';

  @override
  bool get supportsSecondarySubtitles => false;

  @override
  Future<void> open(
    Media media, {
    bool play = true,
    bool isLive = false,
    List<SubtitleTrack>? externalSubtitles,
    Duration? timelineDuration,
    Duration timelineOffset = Duration.zero,
  }) async {
    if (disposed) return;
    final generation = ++_generation;
    bool stale() => disposed || generation != _generation;

    await _release();
    if (stale()) return;

    final startPosition = media.start ?? timelineOffset;
    configureTimeline(duration: timelineDuration, offset: timelineOffset);
    final sourceStart = sourcePositionFor(startPosition);
    clearTracks();
    // Marks where this file's signals begin: the screen only counts a first
    // frame that follows it.
    handlePlayerEvent('start-file', null);
    setExternalSubtitleMetadata(externalSubtitles);
    resetPlaybackProgress(startPosition);
    setSeekable(false);
    handlePropertyChange('paused-for-cache', true);

    try {
      _wantsPlaying = play;
      final first = await _openSource(media, isLive: isLive, stale: stale);
      if (first == null || stale()) return;
      _listenTo(first);

      handlePlayerEvent('file-loaded', null);
      final duration = first.value.duration.end;
      handlePropertyChange('duration', duration.inMilliseconds / 1000);
      setSeekable(duration > Duration.zero);
      await _publishTracks(first, externalSubtitles ?? const []);
      if (stale()) return;

      var resumePending = media.start != null && sourceStart > Duration.zero;
      if (resumePending) resumePending = !await _seekSource(sourceStart);
      if (stale()) return;

      await controller.value?.setVolume(_volume / 100);
      if (_wantsPlaying) await controller.value?.play();
      if (_rate != 1) await setRate(_rate);
      // Some streams refuse to seek until they have been playing for a moment.
      // A refused resume point is not a reason to fail the whole playback.
      for (final delay in _resumeRetryDelays) {
        if (!resumePending || stale()) break;
        await Future<void>.delayed(delay);
        if (stale()) return;
        final source = controller.value;
        if (source != null) resumePending = !await _trySeek(source, sourceStart);
      }
      if (stale()) return;

      handlePropertyChange('paused-for-cache', false);
      handlePlayerEvent('playback-restart', null);
      _ready = true;
      final source = controller.value;
      if (source != null) _onValue(source);
    } catch (error) {
      if (stale()) return;
      handlePropertyChange('paused-for-cache', false);
      _fail('$error');
    }
  }

  void _listenTo(tizen.VideoPlayerController source) {
    source.addListener(() {
      if (!disposed && controller.value == source) _onValue(source);
    });
  }

  Future<tizen.VideoPlayerController> _initialize(String address, Map<String, String> headers) async {
    final next = tizen.VideoPlayerController.network(address, httpHeaders: headers);
    controller.value = next;
    await next.initialize();
    return next;
  }

  /// The initialized controller for [media], or null once another open or a
  /// stop has taken over.
  Future<tizen.VideoPlayerController?> _openSource(
    Media media, {
    required bool isLive,
    required bool Function() stale,
  }) async {
    final uri = Uri.tryParse(media.uri);
    // Playlists name further addresses, which the proxy does not rewrite.
    final proxied =
        useStreamProxy &&
        !isLive &&
        uri != null &&
        (uri.isScheme('http') || uri.isScheme('https')) &&
        !uri.path.endsWith('.m3u8') &&
        !uri.path.endsWith('.mpd');

    if (proxied) {
      try {
        final proxy = await TizenStreamProxy.start(uri, media.headers ?? const {});
        if (stale()) {
          await proxy.close();
          return null;
        }
        _proxy = proxy;
        // The headers go to the server, from the proxy.
        return await _initialize('${proxy.url}', const {});
      } catch (e) {
        if (stale()) return null;
        appLogger.w('TizenPlayer: could not open through the proxy, opening directly', error: e.runtimeType);
        await _closeSource();
        if (stale()) return null;
      }
    }
    return _initialize(media.uri, media.headers ?? const {});
  }

  Future<void> _closeSource({bool keepProxy = false}) async {
    final previous = controller.value;
    final proxy = keepProxy ? null : _proxy;
    controller.value = null;
    if (!keepProxy) _proxy = null;
    try {
      await previous?.dispose();
    } catch (e) {
      appLogger.w('TizenPlayer: releasing the previous source failed', error: e);
    }
    await proxy?.close();
  }

  /// Whether the TV took the seek.
  Future<bool> _trySeek(tizen.VideoPlayerController source, Duration position) async {
    _seeksInFlight++;
    try {
      await source.seekTo(position).timeout(seekTimeout);
      return true;
    } on PlatformException catch (e) {
      appLogger.w('TizenPlayer: seek to ${position.inMilliseconds}ms refused', error: e);
    } on TimeoutException catch (e) {
      appLogger.w('TizenPlayer: seek to ${position.inMilliseconds}ms never finished', error: e);
    } finally {
      _seeksInFlight--;
      _lastPosition = null;
    }
    return false;
  }

  /// Brings playback to [position] in the source, by seeking or, where the TV
  /// refuses that, by opening the file again from there.
  Future<bool> _seekSource(Duration position) async {
    _lastPosition = null;
    if (!_seeksByReopening) {
      final source = controller.value;
      if (source == null) return false;
      if (await _trySeek(source, position)) return true;
      if (_proxy == null || _cannotReopen || controller.value != source) return false;
      _seeksByReopening = true;
    }
    _reopenTarget = position;
    if (_reopening case final running?) return running;
    final started = _reopening = _reopenUntilSettled();
    try {
      return await started;
    } finally {
      // Another file may have been opened meanwhile, with a seek of its own.
      if (identical(_reopening, started)) _reopening = null;
    }
  }

  /// Serves the newest [_reopenTarget], and any that arrives while at it.
  Future<bool> _reopenUntilSettled() async {
    final generation = _generation;
    var landed = false;
    while (true) {
      // Not while opening: there is only the resume point to wait for.
      if (_ready || landed) await Future<void>.delayed(reopenDelay);
      final target = _reopenTarget;
      if (target == null || disposed || generation != _generation) return landed;
      _reopenTarget = null;
      landed = await _reopenAt(target, generation);
      if (!landed) {
        _reopenTarget = null;
        return false;
      }
      if (_reopenTarget == null) return true;
    }
  }

  Future<bool> _reopenAt(Duration target, int generation) async {
    bool stale() => disposed || generation != _generation;
    final proxy = _proxy;
    final current = controller.value;
    if (proxy == null || current == null) return false;

    final wasReady = _ready;
    final position = _sourceStart + current.value.position;
    final ({Uri url, Duration start}) cut;
    if (wasReady) handlePropertyChange('paused-for-cache', true);
    try {
      // The old source keeps playing until the new address is known.
      cut = await proxy.startAt(target, after: wasReady && target > position ? position : null);
    } catch (e) {
      appLogger.w('TizenPlayer: cannot start this file at another time', error: e);
      if (e is FormatException) {
        _seeksByReopening = false;
        _cannotReopen = true;
      }
      if (wasReady && !stale()) handlePropertyChange('paused-for-cache', false);
      return false;
    }
    if (stale()) return false;

    _ready = false;
    var landed = true;
    try {
      try {
        await _openAgain('${cut.url}', cut.start);
      } catch (e) {
        if (stale()) return false;
        appLogger.w('TizenPlayer: the TV did not open the file from ${cut.start.inMilliseconds}ms', error: e);
        landed = false;
        _seeksByReopening = false;
        _cannotReopen = true;
        await _openAgain('${proxy.url}', Duration.zero);
      }
      if (stale()) return false;
      if (wasReady) {
        await controller.value?.setVolume(_volume / 100);
        if (_wantsPlaying) await controller.value?.play();
        if (_rate != 1) await setRate(_rate);
      }
    } catch (e) {
      if (!stale()) {
        handlePropertyChange('paused-for-cache', false);
        _fail('$e');
      }
      return false;
    }
    if (stale()) return false;
    if (wasReady) {
      _lastPlaying = null;
      _lastBuffering = null;
      _ready = true;
      handlePropertyChange('paused-for-cache', false);
    }
    return landed;
  }

  Future<void> _openAgain(String address, Duration start) async {
    final generation = _generation;
    await _closeSource(keepProxy: true);
    if (disposed || generation != _generation) return;
    // Closing the source meanwhile would leave this waiting for good.
    final next = await _initialize(address, const {}).timeout(_reopenTimeout);
    if (disposed || generation != _generation) return;
    _sourceStart = start;
    _listenTo(next);
    for (final track in [_chosenAudio, _chosenText].nonNulls) {
      await _select(next, track);
    }
  }

  /// The open source, once a seek that is replacing it has finished.
  Future<tizen.VideoPlayerController?> _settledSource() async {
    final generation = _generation;
    while (_reopening != null) {
      await _reopening;
      // Let the seek that started it clear it.
      await Future<void>.delayed(Duration.zero);
    }
    return generation == _generation ? controller.value : null;
  }

  /// Whether the TV took the track.
  Future<bool> _select(tizen.VideoPlayerController source, tizen.Track track) async {
    try {
      final selected = await source.setTrackSelection(track);
      appLogger.i('TizenPlayer: ${track.trackType.name} track ${track.trackId} selected=$selected');
      return selected;
    } on PlatformException catch (e) {
      appLogger.w('TizenPlayer: ${track.trackType.name} track ${track.trackId} refused', error: e);
      return false;
    }
  }

  void _fail(String message) {
    if (_failed) return;
    _failed = true;
    handlePlayerEvent('end-file', {'reason': 'error', 'message': message});
  }

  void _onValue(tizen.VideoPlayerController source) {
    final value = source.value;
    if (value.hasError) {
      _fail(value.errorDescription ?? 'Playback error');
      return;
    }
    if (!_ready || !value.isInitialized) return;

    final position = _sourceStart + value.position;
    final last = _lastPosition;
    if (last != null && position + _restartMargin < last) {
      // The plugin reopens the source when the app returns from the background
      // and then seeks, which these files refuse: they start over.
      appLogger.w('TizenPlayer: the source started over, going back to ${last.inMilliseconds}ms');
      unawaited(_seekSource(last));
      return;
    }
    // A seek of the TV's own is reported from its target on.
    if (_reopening == null && _seeksInFlight == 0) _lastPosition = position;
    handlePropertyChange('time-pos', position.inMilliseconds / 1000);
    final duration = value.duration.end;
    // A source that starts later in the file does not tell the file's length.
    if (_sourceStart == Duration.zero && duration > Duration.zero && duration != state.duration) {
      handlePropertyChange('duration', duration.inMilliseconds / 1000);
    }
    if (value.isPlaying != _lastPlaying) {
      _lastPlaying = value.isPlaying;
      handlePropertyChange('pause', !value.isPlaying);
    }
    if (value.isBuffering != _lastBuffering) {
      _lastBuffering = value.isBuffering;
      handlePropertyChange('paused-for-cache', value.isBuffering);
    }
    if (value.isCompleted != _lastCompleted) {
      _lastCompleted = value.isCompleted;
      handlePropertyChange('eof-reached', value.isCompleted);
    }
    _updateSubtitleText();
  }

  Future<void> _publishTracks(tizen.VideoPlayerController source, List<SubtitleTrack> externalSubtitles) async {
    var audio = const <tizen.AudioTrack>[];
    var text = const <tizen.TextTrack>[];
    // A stream without a track of a kind may answer with an error.
    try {
      audio = await source.audioTracks ?? const [];
    } catch (e) {
      appLogger.w('TizenPlayer: no audio track list', error: e);
    }
    try {
      text = await source.textTracks ?? const [];
    } catch (e) {
      appLogger.w('TizenPlayer: no text track list', error: e);
    }
    if (disposed || controller.value != source) return;
    appLogger.i(
      'TizenPlayer: tracks audio=${[for (final t in audio) '${t.trackId}:${t.language}/${t.channel}ch']} '
      'text=${[for (final t in text) '${t.trackId}:${t.language}']} external=${externalSubtitles.length}',
    );

    _trackList = [
      for (final (index, track) in audio.indexed)
        {
          'type': 'audio',
          'id': '${track.trackId}',
          'lang': track.language,
          'demux-channel-count': track.channel,
          'selected': index == 0,
        },
      for (final track in text) {'type': 'sub', 'id': '${track.trackId}', 'lang': track.language},
      for (final (index, track) in externalSubtitles.indexed)
        if (track.uri?.isNotEmpty == true && !track.isContainer)
          {'type': 'sub', 'id': 'external-$index', 'external': true, 'external-filename': track.uri},
    ];
    handlePropertyChange('track-list', _trackList);
  }

  @override
  Future<void> play() async {
    _wantsPlaying = true;
    await controller.value?.play();
  }

  @override
  Future<void> pause() async {
    _wantsPlaying = false;
    await controller.value?.pause();
  }

  @override
  Future<void> stop() async {
    _generation++;
    await _release();
    setSeekable(false);
    handlePropertyChange('pause', true);
  }

  @override
  Future<void> seek(Duration position) async {
    if (controller.value == null && _reopening == null) return;
    try {
      await runSeek(position, () async {
        if (!await _seekSource(sourcePositionFor(position))) throw const _SeekRefused();
      });
    } on _SeekRefused {
      // runSeek has already put the playhead back.
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0, 100).toDouble();
    await controller.value?.setVolume(_volume / 100);
    if (!disposed) setVolumeState(_volume);
  }

  @override
  Future<void> setRate(double rate) async {
    _rate = rate;
    try {
      await controller.value?.setPlaybackSpeed(rate);
    } on PlatformException catch (e) {
      // The TV accepts only some speeds, and none for some streams.
      appLogger.w('TizenPlayer: playback speed $rate rejected', error: e);
      _rate = 1;
    }
    if (!disposed) setRateState(_rate);
  }

  @override
  Future<bool> setVisible(bool visible, {bool restoreOnWindowVisible = false}) async => !disposed;

  @override
  Future<void> setBoxFitMode(int mode) async {
    if (!disposed) boxFitMode.value = mode;
  }

  @override
  Future<void> selectAudioTrack(AudioTrack track) async {
    final id = int.tryParse(track.id);
    final source = await _settledSource();
    if (source == null || id == null) return;
    final choice = tizen.Track(trackId: id, trackType: tizen.TrackType.audio);
    if (!await _select(source, choice) || disposed) return;
    _chosenAudio = choice;
    handlePropertyChange('aid', track.id);
  }

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async {
    final source = await _settledSource();
    if (source == null) return;
    final id = track.id;
    _subtitleId = id;
    _cues = const [];
    _chosenText = null;
    subtitleText.value = '';

    final entry = _trackList.firstWhereOrNull((t) => t['type'] == 'sub' && t['id'] == id);
    final uri = entry?['external-filename'] as String?;
    final embeddedId = int.tryParse(id);
    if (uri != null) {
      handlePropertyChange('sid', id);
      try {
        final cues = _cueCache[uri] ??= parseSubtitleCues(await _readText(uri));
        // Another selection or another file may have arrived meanwhile.
        if (disposed || _trackList.isEmpty || _subtitleId != id) return;
        _cues = cues;
        appLogger.i('TizenPlayer: subtitle file with ${cues.length} lines loaded');
        _updateSubtitleText();
      } catch (e) {
        appLogger.w('TizenPlayer: could not load a subtitle file', error: e);
      }
      return;
    }
    if (embeddedId != null) {
      final choice = tizen.Track(trackId: embeddedId, trackType: tizen.TrackType.text);
      if (await _select(source, choice)) _chosenText = choice;
    }
    if (!disposed) handlePropertyChange('sid', id);
  }

  Future<String> _readText(String uri) async {
    final parsed = Uri.parse(uri);
    if (parsed.scheme == 'file') return File.fromUri(parsed).readAsString();
    final client = createPlatformClient();
    try {
      final response = await client.get(parsed).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) throw StateError('Subtitle request failed: HTTP ${response.statusCode}');
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  void _updateSubtitleText() {
    final value = controller.value?.value;
    var text = '';
    if (value != null && _subtitlesVisible && _subtitleId != SubtitleTrack.off.id) {
      // The TV reports embedded cues as they come; sidecar cues are looked up.
      text = int.tryParse(_subtitleId) != null
          ? value.caption.text
          : subtitleTextAt(_cues, _sourceStart + value.position - _subtitleDelay);
    }
    subtitleText.value = text;
  }

  @override
  Future<void> setProperty(String name, String value) async {
    if (disposed) return;
    switch (name) {
      case 'pause':
        await (value == 'yes' ? pause() : play());
      case 'volume':
        await setVolume(double.tryParse(value) ?? 100);
      case 'speed':
        await setRate(double.tryParse(value) ?? 1);
      case 'sub-visibility':
        _subtitlesVisible = value != 'no';
        _updateSubtitleText();
      case 'sub-delay':
        _subtitleDelay = Duration(milliseconds: ((double.tryParse(value) ?? 0) * 1000).round());
        _updateSubtitleText();
    }
  }

  @override
  Future<String?> getProperty(String name) async {
    final size = controller.value?.value.size;
    return switch (name) {
      'pause' => state.playing ? 'no' : 'yes',
      'volume' => '${state.volume}',
      'speed' => '${state.rate}',
      'time-pos' => '${state.position.inMilliseconds / 1000}',
      'duration' => '${state.duration.inMilliseconds / 1000}',
      'seekable' => state.seekable ? 'yes' : 'no',
      'width' || 'dwidth' => size == null || size.width <= 0 ? null : '${size.width.round()}',
      'height' || 'dheight' => size == null || size.height <= 0 ? null : '${size.height.round()}',
      _ => null,
    };
  }

  @override
  Future<void> command(List<String> args) async {}

  @override
  Future<void> configureSubtitleFonts() async {}

  Future<void> _release() async {
    _trackList = const [];
    _subtitleId = SubtitleTrack.off.id;
    _cues = const [];
    _cueCache.clear();
    _subtitleDelay = Duration.zero;
    subtitleText.value = '';
    _lastPlaying = null;
    _lastBuffering = null;
    _lastCompleted = false;
    _failed = false;
    _ready = false;
    _seeksByReopening = false;
    _cannotReopen = false;
    _sourceStart = Duration.zero;
    _lastPosition = null;
    _reopenTarget = null;
    _reopening = null;
    _chosenAudio = null;
    _chosenText = null;
    await _closeSource();
  }

  @override
  Future<void> dispose({bool preserveDisplayMode = false}) async {
    if (disposed) return;
    _generation++;
    await _release();
    await super.dispose(preserveDisplayMode: preserveDisplayMode);
  }
}

/// Tells [PlayerBase.runSeek] that the playhead did not move.
class _SeekRefused implements Exception {
  const _SeekRefused();
}
