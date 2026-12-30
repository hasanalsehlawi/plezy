import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/mpv/player/platform/player_tizen.dart';
import 'package:plezy/mpv/player/platform/subtitle_cues.dart';
import 'package:plezy/services/playback_open_outcome.dart';
import 'package:video_player_videohole/video_player.dart' as tizen;
import 'package:video_player_videohole/video_player_platform_interface.dart';

import 'matroska_test_file.dart';

class _FakeTizenPlatform extends VideoPlayerPlatform {
  final calls = <String>[];
  final events = <int, StreamController<VideoEvent>>{};
  bool failPrepare = false;
  int refuseSeeks = 0;
  Duration position = Duration.zero;
  bool failCuts = false;
  int _nextId = 1;

  int get lastId => _nextId - 1;

  @override
  Future<void> init() async {}

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = _nextId++;
    events[id] = StreamController<VideoEvent>();
    calls.add('create ${dataSource.uri}');
    if (failCuts) failPrepare = RegExp(r'/\d+/file.mkv$').hasMatch(dataSource.uri!);
    return id;
  }

  @override
  Future<void> prepare(int playerId) async {
    if (failPrepare) {
      events[playerId]!.addError(PlatformException(code: 'error', message: 'cannot open'));
      return;
    }
    events[playerId]!.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: DurationRange(Duration.zero, const Duration(minutes: 10)),
        size: const Size(1920, 1080),
      ),
    );
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => events[playerId]!.stream;

  @override
  Future<void> dispose(int playerId) async => calls.add('dispose $playerId');

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async => calls.add('play');

  @override
  Future<void> pause(int playerId) async => calls.add('pause');

  @override
  Future<void> setVolume(int playerId, double volume) async => calls.add('volume $volume');

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async => calls.add('speed $speed');

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    calls.add('seek ${position.inSeconds}');
    if (refuseSeeks > 0) {
      refuseSeeks--;
      throw PlatformException(code: 'FFI_SEEK_TO_FAILED', message: 'FFI seekTo failed with code: -1');
    }
  }

  @override
  Future<Duration> getPosition(int playerId) async => position;

  @override
  Future<DurationRange> getDuration(int playerId) async => DurationRange(Duration.zero, const Duration(minutes: 10));

  @override
  Future<List<tizen.AudioTrack>> getAudioTracks(int playerId) async => [
    tizen.AudioTrack(trackId: 0, language: 'eng', channel: 6, bitrate: 0),
    tizen.AudioTrack(trackId: 1, language: 'jpn', channel: 2, bitrate: 0),
  ];

  @override
  Future<List<tizen.TextTrack>> getTextTracks(int playerId) async => [tizen.TextTrack(trackId: 0, language: 'eng')];

  @override
  Future<bool> setTrackSelection(int playerId, tizen.Track track) async {
    calls.add('track ${track.trackType.name} ${track.trackId}');
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeTizenPlatform platform;
  late PlayerTizen player;

  setUp(() {
    platform = _FakeTizenPlatform();
    PlayerTizen.debugForgetSeeks();
    VideoPlayerPlatform.instance = platform;
    player = PlayerTizen(useStreamProxy: false);
  });

  tearDown(() => player.dispose());

  test('open seeks to the resume point, plays and publishes tracks', () async {
    final ready = player.streams.playbackRestart.first;

    await player.open(Media('https://example.invalid/a.mkv', start: const Duration(seconds: 30)));
    await ready;

    expect(platform.calls, containsAllInOrder(['create https://example.invalid/a.mkv', 'seek 30', 'play']));
    expect(player.state.duration, const Duration(minutes: 10));
    expect(player.state.position, const Duration(seconds: 30));
    expect(player.state.seekable, isTrue);
    expect(player.state.tracks.audio.map((t) => t.language), ['eng', 'jpn']);
    expect(player.state.track.audio?.id, '0');
  });

  test('an open confirms its first frame to the player screen', () async {
    // The screen keeps its spinner up and its controls away until this does.
    for (final uri in ['https://example.invalid/a.mkv', 'https://example.invalid/b.mkv']) {
      final outcome = PlaybackOpenOutcome.armForTesting(player);

      await player.open(Media(uri));
      await pumpEventQueue();

      expect(outcome.isSettled, isTrue);
      expect(await outcome.firstFrame, isTrue);
    }
  });

  test('the resume point is never replaced by the position from before the seek', () async {
    // Past the position throttle window, where an early zero would be published.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final positions = <Duration>[];
    final subscription = player.streams.position.listen(positions.add);

    await player.open(Media('https://example.invalid/a.mkv', start: const Duration(seconds: 30)));
    await pumpEventQueue();

    expect(positions, everyElement(const Duration(seconds: 30)));
    expect(player.state.position, const Duration(seconds: 30));
    await subscription.cancel();
  });

  test('a resume point the TV refuses at first is tried again while playing', () async {
    platform.refuseSeeks = 2;
    final outcome = PlaybackOpenOutcome.armForTesting(player);

    await player.open(Media('https://example.invalid/a.mkv', start: const Duration(seconds: 30)));
    await pumpEventQueue();

    expect(platform.calls.where((c) => c == 'seek 30' || c == 'play'), ['seek 30', 'play', 'seek 30', 'seek 30']);
    expect(await outcome.firstFrame, isTrue);
  });

  test('a stream that never takes the resume point still plays', () async {
    platform.refuseSeeks = 100;
    final outcome = PlaybackOpenOutcome.armForTesting(player);

    await player.open(Media('https://example.invalid/a.mkv', start: const Duration(seconds: 30)));
    await pumpEventQueue();

    expect(platform.calls.where((c) => c == 'seek 30'), hasLength(4));
    expect(await outcome.firstFrame, isTrue);
  });

  test('a refused skip leaves the playhead where it was and does not throw', () async {
    await player.open(Media('https://example.invalid/a.mkv'));
    platform.refuseSeeks = 1;

    await player.seek(const Duration(seconds: 10));

    expect(player.state.position, Duration.zero);
    await player.seek(const Duration(seconds: 20));
    expect(player.state.position, const Duration(seconds: 20));
  });

  test('a file is opened through the loopback proxy, a playlist directly', () async {
    final proxied = PlayerTizen();
    addTearDown(proxied.dispose);

    await proxied.open(Media('https://example.invalid/a.mkv'));
    expect(platform.calls.first, startsWith('create http://127.0.0.1:'));
    expect(platform.calls.first, endsWith('/a.mkv'));

    platform.calls.clear();
    await proxied.open(Media('https://example.invalid/start.m3u8'));
    expect(platform.calls, contains('create https://example.invalid/start.m3u8'));
  });

  group('a file the TV refuses to seek in', () {
    late PlayerTizen proxied;
    late String address;

    setUp(() async {
      PlayerTizen.reopenDelay = const Duration(milliseconds: 20);
      platform.refuseSeeks = 1000;
      // The test binding answers every request with 400 otherwise.
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await serveFile(matroskaFile());
      address = 'http://127.0.0.1:${server.port}/file.mkv';
      proxied = PlayerTizen();
      addTearDown(() async {
        await proxied.dispose();
        await server.close(force: true);
        HttpOverrides.global = overrides;
      });
    });

    Iterable<String> opened() => platform.calls.where((call) => call.startsWith('create '));

    test('resumes by opening it at the resume point', () async {
      final outcome = PlaybackOpenOutcome.armForTesting(proxied);

      await proxied.open(Media(address, start: const Duration(seconds: 304)));

      expect(await outcome.firstFrame, isTrue);
      expect(opened(), [endsWith('/1/file.mkv')]);
      expect(platform.calls.where((call) => call.startsWith('seek ')), isEmpty);
      expect(platform.calls.last, isNot('pause'));
      platform.position = const Duration(seconds: 1);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(proxied.state.position, const Duration(seconds: 301));
      expect(proxied.state.duration, const Duration(minutes: 10));
    });

    test('skips by opening it there, keeping what was chosen', () async {
      await proxied.open(Media(address));
      await proxied.selectAudioTrack(proxied.state.tracks.audio.last);
      await proxied.setVolume(40);
      platform.calls.clear();

      await proxied.seek(const Duration(seconds: 120));

      expect(platform.calls, containsAllInOrder([endsWith('/1/file.mkv'), 'track audio 1', 'volume 0.4', 'play']));
      expect(proxied.state.position, const Duration(seconds: 120));
      platform.position = const Duration(seconds: 3);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(proxied.state.position, const Duration(seconds: 123));
    });

    test('stays paused when skipping while paused', () async {
      await proxied.open(Media(address));
      await proxied.pause();
      platform.calls.clear();

      await proxied.seek(const Duration(seconds: 120));

      expect(platform.calls, isNot(contains('play')));
      expect(proxied.state.playing, isFalse);
    });

    test('a run of skips opens it only for the last', () async {
      await proxied.open(Media(address));
      await proxied.seek(const Duration(seconds: 20));
      platform.calls.clear();

      await Future.wait([
        for (final s in [30, 40, 50, 60]) proxied.seek(Duration(seconds: s)),
      ]);

      expect(opened(), hasLength(1));
      expect(proxied.state.position, const Duration(seconds: 60));
    });

    test('keeps playing from the start when the TV rejects that too', () async {
      platform.failCuts = true;
      await proxied.open(Media(address));

      await proxied.seek(const Duration(seconds: 120));

      expect(opened().last, endsWith('/file.mkv'));
      expect(opened().last, isNot(endsWith('/1/file.mkv')));
      expect(platform.calls, contains('play'));
      expect(proxied.state.position, Duration.zero);
    });

    test('resumes by opening it from the start when the TV rejects a cut stream', () async {
      platform
        ..failCuts = true
        ..refuseSeeks = 0;

      await proxied.open(Media(address, start: const Duration(seconds: 304)));

      expect(opened(), [endsWith('/1/file.mkv'), isNot(endsWith('/1/file.mkv'))]);
      expect(platform.calls, contains('seek 304'));
      expect(proxied.state.position, const Duration(seconds: 304));
    });

    test('is not asked again in the next file once it refused', () async {
      await proxied.open(Media(address, start: const Duration(seconds: 304)));
      await proxied.seek(const Duration(seconds: 400));
      expect(platform.calls, contains('seek 100'));
      platform.calls.clear();

      await proxied.open(Media(address, start: const Duration(seconds: 304)));
      await proxied.seek(const Duration(seconds: 400));

      expect(platform.calls.where((call) => call.startsWith('seek ')), isEmpty);
      expect(opened(), hasLength(2));
    });

    test('seeks in a cut stream when the TV can, but not before its start', () async {
      platform.refuseSeeks = 0;
      await proxied.open(Media(address, start: const Duration(seconds: 300)));
      platform.calls.clear();
      platform.position = const Duration(seconds: 40);

      await proxied.seek(const Duration(seconds: 340));
      expect(platform.calls, ['seek 40']);
      expect(proxied.state.position, const Duration(seconds: 340));

      await proxied.seek(const Duration(seconds: 200));
      expect(opened(), [endsWith('/2/file.mkv')]);
    });

    test('does not trust a seek that ends up elsewhere', () async {
      platform.refuseSeeks = 0;
      await proxied.open(Media(address, start: const Duration(seconds: 300)));
      platform.calls.clear();
      platform.position = Duration.zero;

      await proxied.seek(const Duration(seconds: 400));

      expect(opened(), [endsWith('/2/file.mkv')]);
    });

    test('is opened again when playback stands still', () async {
      PlayerTizen.stallTimeout = const Duration(milliseconds: 1500);
      addTearDown(() => PlayerTizen.stallTimeout = const Duration(seconds: 15));
      platform.position = const Duration(seconds: 7);
      await proxied.open(Media(address, start: const Duration(seconds: 300)));
      platform.events[platform.lastId]!.add(
        VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true),
      );

      await Future<void>.delayed(const Duration(milliseconds: 4000));

      expect(opened(), hasLength(greaterThan(1)));
      expect(proxied.state.position.inSeconds, greaterThanOrEqualTo(300));
    });

    test('is opened again when it ends long before its end, and ends at its end', () async {
      final completed = <bool>[];
      // The plugin seeks to the end itself then, and nobody catches a refusal.
      platform.refuseSeeks = 0;
      await proxied.open(Media(address, start: const Duration(seconds: 300)));
      final subscription = proxied.streams.completed.listen(completed.add);
      addTearDown(subscription.cancel);

      platform.events[platform.lastId]!.add(VideoEvent(eventType: VideoEventType.completed));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(opened(), hasLength(2));
      expect(completed, isNot(contains(true)));

      await proxied.seek(const Duration(seconds: 590));
      platform.events[platform.lastId]!.add(VideoEvent(eventType: VideoEventType.completed));
      await pumpEventQueue();
      expect(completed, contains(true));
    });

    test('is closed in the background and goes on where it was', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      void state(List<AppLifecycleState> states) => states.forEach(binding.handleAppLifecycleStateChanged);
      addTearDown(() => state([AppLifecycleState.resumed]));
      await proxied.open(Media(address, start: const Duration(seconds: 300)));
      platform.position = const Duration(seconds: 24);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      platform.calls.clear();

      await proxied.pause();
      state([AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
      await pumpEventQueue();
      expect(platform.calls.last, startsWith('dispose '));
      await proxied.play();
      state([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
      platform.position = Duration.zero;
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(opened(), [endsWith('/2/file.mkv')]);
      expect(platform.calls, contains('play'));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(proxied.state.position, const Duration(seconds: 320));
    });

    test('goes back to its place when the plugin restarts it', () async {
      await proxied.open(Media(address));
      await proxied.seek(const Duration(seconds: 120));
      platform.position = const Duration(seconds: 45);
      await Future<void>.delayed(const Duration(milliseconds: 700));

      platform.position = Duration.zero;
      platform.calls.clear();
      await Future<void>.delayed(const Duration(milliseconds: 1000));

      expect(opened(), hasLength(1));
      expect(proxied.state.position, const Duration(seconds: 160));
    });
  });

  test('selecting tracks reaches the TV player', () async {
    await player.open(Media('https://example.invalid/a.mkv'), play: false);

    await player.selectAudioTrack(player.state.tracks.audio.last);
    await player.selectSubtitleTrack(player.state.tracks.subtitle.first);

    expect(platform.calls, containsAllInOrder(['track audio 1', 'track text 0']));
    expect(player.state.track.audio?.language, 'jpn');
    expect(player.state.track.subtitle?.language, 'eng');
  });

  test('a source that cannot be opened reports an error', () async {
    platform.failPrepare = true;
    final error = player.streams.error.first;

    await player.open(Media('https://example.invalid/broken.mkv'));

    expect((await error).message, contains('cannot open'));
  });

  test('opening again releases the previous source', () async {
    await player.open(Media('https://example.invalid/a.mkv'));
    final first = platform.lastId;

    await player.open(Media('https://example.invalid/b.mkv'));

    expect(platform.calls, contains('dispose $first'));
  });

  test('completion is reported', () async {
    await player.open(Media('https://example.invalid/a.mkv'));
    final completed = player.streams.completed.firstWhere((value) => value);

    platform.events[platform.lastId]!.add(VideoEvent(eventType: VideoEventType.completed));

    await completed;
  });

  group('sidecar subtitles', () {
    test('reads SRT and WebVTT timings, dropping markup', () {
      final cues = parseSubtitleCues(
        'WEBVTT\n\n00:01.000 --> 00:02.500\n<i>Hello</i>\n\n2\r\n00:00:03,000 --> 00:00:04,000\r\nWorld\r\n',
      );

      expect(subtitleTextAt(cues, const Duration(seconds: 2)), 'Hello');
      expect(subtitleTextAt(cues, const Duration(milliseconds: 3500)), 'World');
      expect(subtitleTextAt(cues, const Duration(milliseconds: 2700)), isEmpty);
    });

    test('reads ASS dialogue lines as plain text', () {
      final cues = parseSubtitleCues(
        '[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\an8}One, two\\Nthree\n',
      );

      expect(subtitleTextAt(cues, const Duration(milliseconds: 1500)), 'One, two\nthree');
    });
  });
}
