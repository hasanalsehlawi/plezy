import 'dart:async';
import 'dart:isolate';

import 'package:logger/logger.dart';

import '../../../utils/app_logger.dart';
import 'tizen_stream_proxy.dart';

/// A [TizenStreamProxy] in an isolate of its own.
///
/// Every byte of the video passes through the proxy. Next to the interface it
/// made that stutter, and a busy interface (or the plugin, whose calls block
/// the thread they are made on) held up the video in turn.
class TizenProxyIsolate {
  TizenProxyIsolate._(this._isolate, this._exit);

  final Isolate _isolate;
  final ReceivePort _exit;
  late final SendPort _commands;
  final Map<int, Completer<Object?>> _pending = {};
  int _nextId = 0;
  bool _closed = false;

  /// What the player opens instead of the server's address.
  late final Uri url;

  static Future<TizenProxyIsolate> start(Uri upstream, Map<String, String> headers) async {
    final events = ReceivePort();
    final TizenProxyIsolate proxy;
    try {
      final isolate = await Isolate.spawn(
        _run,
        (events: events.sendPort, upstream: upstream, headers: headers),
        onExit: events.sendPort,
        debugName: 'tizen-proxy',
      );
      proxy = TizenProxyIsolate._(isolate, events);
    } catch (_) {
      events.close();
      rethrow;
    }
    final started = Completer<void>();
    events.listen((message) {
      switch (message) {
        case (final SendPort commands, final Uri url):
          proxy._commands = commands;
          proxy.url = url;
          started.complete();
        case (final Level level, final String text, final String? error):
          appLogger.log(level, text, error: error);
        case (final int id, final Object? result, final Object? error):
          final waiting = proxy._pending.remove(id);
          error == null ? waiting?.complete(result) : waiting?.completeError(error);
        case null:
          // The isolate is gone.
          events.close();
          proxy._closed = true;
          if (!started.isCompleted) started.completeError(StateError('the stream proxy did not start'));
          for (final waiting in proxy._pending.values) {
            waiting.completeError(StateError('the stream proxy ended'));
          }
          proxy._pending.clear();
      }
    });
    await started.future;
    return proxy;
  }

  Future<Object?> _ask(Object? command) {
    if (_closed) return Future.error(StateError('the stream proxy is closed'));
    final id = _nextId++;
    final waiting = _pending[id] = Completer<Object?>();
    _commands.send((id, command));
    return waiting.future;
  }

  /// See [TizenStreamProxy.startAt].
  Future<TizenCut> startAt(Duration target, {Duration? after}) async => await _ask((target, after)) as TizenCut;

  /// See [TizenStreamProxy.prepare].
  Future<void> prepare() => _ask('prepare');

  Future<void> close() async {
    if (_closed) return;
    try {
      await _ask('close').timeout(const Duration(seconds: 2));
    } catch (_) {
      // It is ended either way.
    }
    _isolate.kill(priority: Isolate.immediate);
    _exit.close();
    _closed = true;
  }

  static Future<void> _run(({SendPort events, Uri upstream, Map<String, String> headers}) setup) async {
    final events = setup.events;
    // Log lines belong in the app's log, which lives in the main isolate.
    appLogger = Logger(printer: _ForwardingPrinter(events), output: _NoOutput(), filter: _Everything());
    final commands = ReceivePort();
    final proxy = await TizenStreamProxy.start(setup.upstream, setup.headers);
    events.send((commands.sendPort, proxy.url));
    commands.listen((message) async {
      final (int id, Object? command) = message as (int, Object?);
      Object? result;
      Object? error;
      try {
        switch (command) {
          case (final Duration target, final Duration? after):
            result = await proxy.startAt(target, after: after);
          case 'prepare':
            await proxy.prepare();
          case 'close':
            await proxy.close();
        }
      } on FormatException catch (e) {
        error = FormatException(e.message);
      } catch (e) {
        // The error itself may hold what cannot be sent.
        error = StateError('${e.runtimeType}');
      }
      events.send((id, result, error));
      if (command == 'close') commands.close();
    });
  }
}

class _Everything extends LogFilter {
  @override
  bool shouldLog(LogEvent event) => event.level.value > Level.debug.value;
}

class _NoOutput extends LogOutput {
  @override
  void output(OutputEvent event) {}
}

class _ForwardingPrinter extends LogPrinter {
  _ForwardingPrinter(this._events);

  final SendPort _events;

  @override
  List<String> log(LogEvent event) {
    _events.send((event.level, '${event.message}', event.error?.toString()));
    return const [];
  }
}
