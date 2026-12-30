import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:video_player_videohole/video_player.dart' as tizen;
import 'package:video_player_videohole/video_player_platform_interface.dart' show VideoPlayerOptions;

import '../../../utils/app_logger.dart';
import '../../../utils/platform_http_client_io.dart';
import '../../models.dart';
import '../player_base.dart';
import 'subtitle_cues.dart';
import 'tizen_proxy_isolate.dart';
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
  TizenProxyIsolate? _proxy;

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

  /// How long the picture may stand still, while it should be moving, before
  /// the source is opened again where it stopped.
  @visibleForTesting
  static Duration stallTimeout = const Duration(seconds: 15);

  /// How often in a row a source that broke off is opened again.
  static const _maxRecoveries = 3;

  /// A source that ends this far from the file's end broke off.
  static const _endMargin = Duration(seconds: 30);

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

  /// Set once the TV refused to seek in the open source. Later seeks open the
  /// file again at the wanted time instead ([_reopenAt]).
  bool _seeksByReopening = false;

  /// Whether the TV seeks in the streams the proxy cuts, which carry their
  /// index up front; unknown until the first try. Asking again at every file
  /// would only cost time.
  static bool? _seeksInCuts;

  @visibleForTesting
  static void debugForgetSeeks() => _seeksInCuts = null;

  /// Whether the open source is such a stream.
  bool _isCut = false;

  /// Whether the TV sought in it.
  bool _soughtInCut = false;

  /// This file cannot be cut, or the TV did not open it that way.
  bool _cannotReopen = false;

  AppLifecycleListener? _lifecycle;

  /// Where to go on once the app is back on screen; it holds no source while
  /// it is not.
  Duration? _suspendedAt;
  bool _waking = false;

  /// A source that broke off and is being replaced; what it still reports, such
  /// as having ended, says nothing about the file.
  tizen.VideoPlayerController? _broken;

  Timer? _watchdog;
  Duration? _watchedPosition;
  final Stopwatch _still = Stopwatch();
  int _recoveries = 0;
  Duration _recoveredAt = Duration.zero;

  /// Where the open source starts in the file; not zero once it was reopened.
  Duration _sourceStart = Duration.zero;

  /// The length of the file, once its index told.
  Duration? _fileDuration;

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
      final resumes = media.start != null && sourceStart > Duration.zero;
      final first = await _openSource(
        media,
        isLive: isLive,
        startAt: resumes ? sourceStart : Duration.zero,
        stale: stale,
      );
      if (first == null || stale()) return;
      _listenTo(first);

      handlePlayerEvent('file-loaded', null);
      final duration = _fileDuration ?? first.value.duration.end;
      handlePropertyChange('duration', duration.inMilliseconds / 1000);
      setSeekable(duration > Duration.zero);
      await _publishTracks(first, externalSubtitles ?? const []);
      if (stale()) return;

      var resumePending = resumes && !_isCut;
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
      _watch();
      final source = controller.value;
      if (source != null) _onValue(source);
      // Have the file's index at hand when the first skip comes.
      if (!_isCut) unawaited(_prepareSeeks());
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) _onLifecycle(AppLifecycleState.paused);
    } catch (error) {
      if (stale()) return;
      handlePropertyChange('paused-for-cache', false);
      _fail('$error');
    }
  }

  Future<void> _prepareSeeks() async {
    final proxy = _proxy;
    if (proxy == null || _cannotReopen) return;
    try {
      await proxy.prepare();
    } on FormatException {
      if (_proxy == proxy) _giveUpCuts();
    } catch (_) {
      // The first skip looks again.
    }
  }

  /// Leaves seeking to the TV, which may take a seek another time.
  void _giveUpCuts() {
    _cannotReopen = true;
    _seeksByReopening = false;
  }

  void _listenTo(tizen.VideoPlayerController source) {
    source.addListener(() {
      if (!disposed && controller.value == source) _onValue(source);
    });
  }

  Future<tizen.VideoPlayerController> _initialize(String address, Map<String, String> headers) async {
    final next = tizen.VideoPlayerController.network(
      address,
      httpHeaders: headers,
      // The plugin would open the source again from the start and seek, once
      // the app is back; [_onLifecycle] opens it where it was.
      videoPlayerOptions: _proxy == null ? null : VideoPlayerOptions(allowBackgroundPlayback: true),
    );
    controller.value = next;
    await next.initialize();
    return next;
  }

  /// The initialized controller for [media], or null once another open or a
  /// stop has taken over.
  Future<tizen.VideoPlayerController?> _openSource(
    Media media, {
    required bool isLive,
    required Duration startAt,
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
        final proxy = await TizenProxyIsolate.start(uri, media.headers ?? const {});
        if (stale()) {
          await proxy.close();
          return null;
        }
        _proxy = proxy;
        _lifecycle ??= AppLifecycleListener(onStateChange: _onLifecycle);
        if (startAt > Duration.zero) {
          final cut = await _openCut(proxy, startAt, stale: stale);
          if (stale()) return null;
          if (cut != null) return cut;
        }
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

  /// The file opened at [target] straight away, or null when that is not
  /// possible: opening it from the start and going there takes twice as long.
  Future<tizen.VideoPlayerController?> _openCut(
    TizenProxyIsolate proxy,
    Duration target, {
    required bool Function() stale,
  }) async {
    final TizenCut cut;
    try {
      cut = await proxy.startAt(target).timeout(const Duration(seconds: 20));
    } catch (e) {
      appLogger.i('TizenPlayer: not opening at the resume point directly', error: e);
      if (e is FormatException) _giveUpCuts();
      return null;
    }
    if (stale()) return null;
    try {
      final source = await _initialize('${cut.url}', const {}).timeout(_reopenTimeout);
      if (stale()) return null;
      _tookCut(cut);
      return source;
    } catch (e) {
      if (stale()) return null;
      appLogger.w('TizenPlayer: the TV did not open the file from ${cut.start.inMilliseconds}ms', error: e);
      _giveUpCuts();
      await _closeSource(keepProxy: true);
      return null;
    }
  }

  void _tookCut(TizenCut cut) {
    _isCut = true;
    _soughtInCut = false;
    _sourceStart = cut.start;
    _seeksByReopening = _seeksInCuts == false;
    if (cut.duration > Duration.zero) _fileDuration = cut.duration;
  }

  Future<void> _closeSource({bool keepProxy = false}) async {
    final previous = controller.value;
    final proxy = keepProxy ? null : _proxy;
    controller.value = null;
    if (!keepProxy) _proxy = null;
    try {
      // It waits for good when creating the source failed.
      await previous?.dispose().timeout(const Duration(seconds: 10));
    } catch (e) {
      appLogger.w('TizenPlayer: releasing the previous source failed', error: e);
    }
    await proxy?.close();
  }

  /// Whether the TV took the seek.
  Future<bool> _trySeek(tizen.VideoPlayerController source, Duration position) async {
    _seeksInFlight++;
    try {
      await source.seekTo(position - _sourceStart).timeout(seekTimeout);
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
    if (_suspendedAt != null) {
      _suspendedAt = position;
      return true;
    }
    // A cut stream does not reach back beyond its start.
    if (!_seeksByReopening && _reopening == null && position >= _sourceStart) {
      final source = controller.value;
      if (source == null) return false;
      if (await _seekHere(source, position)) return true;
      if (_proxy == null || _cannotReopen || controller.value != source) return false;
      _seeksByReopening = true;
    } else if (_proxy == null || _cannotReopen) {
      return false;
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

  Future<bool> _seekHere(tizen.VideoPlayerController source, Duration position) async {
    var landed = await _trySeek(source, position);
    if (landed && _isCut) _soughtInCut = true;
    if (!_isCut || _seeksInCuts == true || controller.value != source) return landed;
    if (landed) {
      // The first time, do not take its word for it.
      final at = await source.position;
      // It tells no position before it has played.
      if (at == null) return true;
      landed = (_sourceStart + at - position).abs() < const Duration(seconds: 20);
      if (controller.value != source) return landed;
    }
    _seeksInCuts = landed;
    appLogger.i('TizenPlayer: the TV ${landed ? 'seeks' : 'does not seek'} in a stream with its index up front');
    return landed;
  }

  /// Serves the newest [_reopenTarget], and any that arrives while at it.
  Future<bool> _reopenUntilSettled() async {
    final generation = _generation;
    var landed = false;
    while (true) {
      final target = _reopenTarget;
      if (target == null || disposed || generation != _generation) return landed;
      // Not while opening: there is only the resume point to wait for.
      final settled = _ready || landed ? Future<void>.delayed(reopenDelay) : Future<void>.value();
      final cut = _cutFor(target);
      await settled;
      if (_reopenTarget != target) continue;
      final found = await cut;
      if (_reopenTarget != target) continue;
      if (disposed || generation != _generation) return landed;
      _reopenTarget = null;
      landed = found != null && await _reopenAt(found, generation);
      if (!landed) {
        _reopenTarget = null;
        return false;
      }
      if (_reopenTarget == null) return true;
    }
  }

  /// The old source keeps playing until the new address is known.
  Future<TizenCut?> _cutFor(Duration target) async {
    final generation = _generation;
    final proxy = _proxy;
    if (proxy == null) return null;
    final current = controller.value;
    final position = current == null ? null : _sourceStart + current.value.position;
    try {
      return await proxy.startAt(target, after: _ready && position != null && target > position ? position : null);
    } catch (e) {
      if (disposed || generation != _generation) return null;
      appLogger.w('TizenPlayer: cannot start this file at another time', error: e);
      if (e is FormatException) _giveUpCuts();
      return null;
    }
  }

  /// Opens the file again as [cut], or from its start with null.
  Future<bool> _reopenAt(TizenCut? cut, int generation) async {
    bool stale() => disposed || generation != _generation;
    final proxy = _proxy;
    if (proxy == null) return false;

    final wasReady = _ready;
    final elapsed = Stopwatch()..start();
    if (wasReady) handlePropertyChange('paused-for-cache', true);
    _ready = false;
    var landed = cut != null;
    try {
      try {
        await _openAgain(cut);
      } catch (e) {
        if (stale() || cut == null) rethrow;
        appLogger.w('TizenPlayer: the TV did not open the file from ${cut.start.inMilliseconds}ms', error: e);
        landed = false;
        _giveUpCuts();
        await _openAgain(null);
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
    appLogger.i('TizenPlayer: opened again in ${elapsed.elapsedMilliseconds}ms');
    return landed;
  }

  Future<void> _openAgain(TizenCut? cut) async {
    final generation = _generation;
    await _closeSource(keepProxy: true);
    if (disposed || generation != _generation) return;
    final address = cut?.url ?? _proxy?.url;
    if (address == null) return;
    // Closing the source meanwhile would leave this waiting for good.
    final next = await _initialize('$address', const {}).timeout(_reopenTimeout);
    if (disposed || generation != _generation) return;
    if (cut == null) {
      _isCut = false;
      _sourceStart = Duration.zero;
      _seeksByReopening = false;
    } else {
      _tookCut(cut);
    }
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

  /// Opens a source that broke off again where it was. False when there is no
  /// point in trying.
  bool _recover(String reason) {
    if (_proxy == null || _cannotReopen || _reopening != null || _seeksInFlight > 0) return false;
    final at = _lastPosition ?? sourcePositionFor(state.position);
    // Only a source that keeps breaking off at the same place is given up.
    if ((at - _recoveredAt).abs() > const Duration(seconds: 30)) _recoveries = 0;
    if (++_recoveries > _maxRecoveries) return false;
    _recoveredAt = at;
    appLogger.w('TizenPlayer: $reason, opening again at ${at.inMilliseconds}ms');
    // It took a seek, and did not play on from there.
    if (_isCut && _soughtInCut) _seeksInCuts = false;
    _seeksByReopening = true;
    _broken = controller.value;
    unawaited(_reopenBroken(at));
    return true;
  }

  Future<void> _reopenBroken(Duration at) async {
    final generation = _generation;
    final broken = _broken;
    final reopened = await _seekSource(at);
    if (disposed || generation != _generation) return;
    if (_broken == broken) _broken = null;
    if (reopened || controller.value != broken) return;
    final value = broken?.value;
    if (value == null || value.hasError || value.isCompleted) _fail(value?.errorDescription ?? 'Connection lost');
  }

  void _watch() {
    _still.reset();
    _watchedPosition = null;
    _watchdog ??= Timer.periodic(const Duration(seconds: 1), (_) {
      final value = controller.value?.value;
      final position = value?.position;
      final idle =
          value == null || !_ready || !_wantsPlaying || !value.isPlaying || value.isCompleted || _reopening != null;
      if (idle || position != _watchedPosition) {
        _watchedPosition = position;
        _still
          ..reset()
          ..start();
      } else if (_still.elapsed >= stallTimeout) {
        _still.reset();
        _recover('playback stands still');
      }
    });
  }

  void _onLifecycle(AppLifecycleState state) {
    if (disposed) return;
    if (state == AppLifecycleState.paused) {
      if (!_ready || _suspendedAt != null || _proxy == null) return;
      // Another app may need the TV's decoder now.
      final at = _reopenTarget ?? _lastPosition ?? sourcePositionFor(this.state.position);
      appLogger.i('TizenPlayer: in the background, closed at ${at.inMilliseconds}ms');
      _suspendedAt = at;
      _reopenTarget = null;
      unawaited(_closeSource(keepProxy: true));
    } else if (state == AppLifecycleState.resumed && _suspendedAt != null) {
      unawaited(_wake());
    }
  }

  Future<void> _wake() async {
    if (_waking) return;
    _waking = true;
    final generation = _generation;
    bool stale() => disposed || generation != _generation;
    handlePropertyChange('paused-for-cache', true);
    try {
      // The network is often not back yet when the TV wakes up.
      for (var tries = 0; !stale(); tries++) {
        final at = _suspendedAt;
        if (at == null) return;
        final cut = _cannotReopen ? null : await _cutFor(at);
        if (stale()) return;
        if (cut == null && !_cannotReopen && tries < 8) {
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        if (_suspendedAt != at) continue;
        _suspendedAt = null;
        final opening = _reopening = _reopenAt(cut, generation);
        final landed = await opening;
        if (stale()) return;
        if (identical(_reopening, opening)) _reopening = null;
        // A skip may have come in meanwhile.
        final target = _reopenTarget;
        _reopenTarget = null;
        if (target != null) {
          await _seekSource(target);
        } else if (!landed && controller.value != null) {
          // Files that cannot be cut are usually ones the TV can seek in.
          await _trySeek(controller.value!, at);
        }
        return;
      }
    } finally {
      _waking = false;
    }
  }

  void _fail(String message) {
    if (_failed) return;
    _failed = true;
    handlePlayerEvent('end-file', {'reason': 'error', 'message': message});
  }

  void _onValue(tizen.VideoPlayerController source) {
    if (source == _broken) return;
    final value = source.value;
    if (value.hasError) {
      if (_ready && _recover('the TV reported an error (${value.errorDescription})')) return;
      if (_reopening != null) return;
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
    if (value.isCompleted && !_lastCompleted) {
      // Not the timeline's length, which can span several files.
      final length = _isCut ? _fileDuration : _fileDuration ?? value.duration.end;
      if (length != null && position + _endMargin < length && _recover('the video ended early')) return;
    }
    // A seek of the TV's own is reported from its target on.
    if (_reopening == null && _seeksInFlight == 0) _lastPosition = position;
    handlePropertyChange('time-pos', position.inMilliseconds / 1000);
    final duration = value.duration.end;
    // A source that starts later in the file does not tell the file's length.
    if (!_isCut && _fileDuration == null && duration > Duration.zero && duration != state.duration) {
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
    if (controller.value == null && _reopening == null && _suspendedAt == null) return;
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
    _isCut = false;
    _cannotReopen = false;
    _sourceStart = Duration.zero;
    _fileDuration = null;
    _suspendedAt = null;
    _broken = null;
    _recoveries = 0;
    _recoveredAt = Duration.zero;
    _watchdog?.cancel();
    _watchdog = null;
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
    _lifecycle?.dispose();
    _lifecycle = null;
    await _release();
    await super.dispose(preserveDisplayMode: preserveDisplayMode);
  }
}

/// Tells [PlayerBase.runSeek] that the playhead did not move.
class _SeekRefused implements Exception {
  const _SeekRefused();
}
