import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeTimer implements Timer {
  _FakeTimer(this.delay, this.callback);

  final Duration delay;
  final void Function() callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }
}

void main() {
  final t0 = DateTime.utc(2026, 8, 28, 11);
  late OutboxStore store;
  late List<Map<String, dynamic>> sent; // error reports
  late List<String> delivered;
  late List<Object> failures;
  late List<_FakeTimer> timers;
  late int senderCalls;
  late DateTime now;

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late double Function() originalJitter;
  late bool originalLifecycleObserverEnabled;
  late bool originalDisableNetwork;

  DioException dio(DioExceptionType type, {int? status}) {
    final options = RequestOptions(path: 'http://127.0.0.1/event', method: 'POST');
    return DioException(
      requestOptions: options,
      type: type,
      response: status == null ? null : Response(requestOptions: options, statusCode: status),
    );
  }

  DioException http503() => dio(DioExceptionType.badResponse, status: 503);

  OutboxEntry entry(String id, {int attempts = 0, DateTime? firstServerErrorAt}) => OutboxEntry(
    id: id,
    kind: OutboxKind.event,
    createdAt: t0,
    body: {'id': id},
    attempts: attempts,
    firstServerErrorAt: firstServerErrorAt,
  );

  OutboxDispatcher dispatcher() => OutboxDispatcher(
    store: store,
    sender: (e) async {
      senderCalls++;
      if (failures.isNotEmpty) throw failures.removeAt(0);
      delivered.add(e.id);
    },
    settings: () => const OfflineQueueSettings(),
  );

  Future<void> settle() => pumpEventQueue();

  OutboxEntry stored() => store.snapshot().single;

  List<Map<String, dynamic>> reportsIn(String section) =>
      sent.where((p) => (p['tags'] as Map)['section'] == section).toList();

  setUp(() async {
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalJitter = OutboxDispatcher.jitter;
    originalLifecycleObserverEnabled = OutboxDispatcher.lifecycleObserverEnabled;
    originalDisableNetwork = ErrorReporter.disableNetworkForTests;

    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('retry-rule-user');
    store = OutboxStore(prefs: Prefs.forTesting());
    sent = [];
    delivered = [];
    failures = [];
    timers = [];
    senderCalls = 0;
    now = t0;
    ErrorReporter.sendOverride = sent.add;
    Clock.now = () => now;
    OutboxDispatcher.timerFactory = (delay, callback) {
      final timer = _FakeTimer(delay, callback);
      timers.add(timer);
      return timer;
    };
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.lifecycleObserverEnabled = false;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.jitter = originalJitter;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycleObserverEnabled;
    ErrorReporter.disableNetworkForTests = originalDisableNetwork;
  });

  /// Starts a dispatcher with [seeded] already on disk and lets it drain.
  Future<OutboxDispatcher> startWith(OutboxEntry seeded) async {
    await store.append(seeded, maxEntries: 500);
    final d = dispatcher();
    await d.start();
    await settle();
    return d;
  }

  /// Queues one entry that fails with [failure], and lets the drain finish.
  Future<OutboxDispatcher> failOnce(Object failure) async {
    failures.add(failure);
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    return d;
  }

  test('row 1: network failures pause 5 s → 15 s → 45 s → 2 min → 5 min → 15 min without counting', () async {
    failures.addAll(List.generate(7, (_) => dio(DioExceptionType.connectionError)));
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    for (var i = 0; i < 6; i++) {
      timers.last.fire();
      await settle();
    }

    expect(timers.map((t) => t.delay), const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 45),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 15),
    ]);
    expect(store.snapshot().single.attempts, 0);
    expect(store.snapshot().single.firstServerErrorAt, isNull);
    expect(d.pause, OutboxPause.network);
    expect(d.pauseUntil, t0.add(const Duration(minutes: 15)));
    expect(sent, isEmpty);
  });

  test('row 1: a TLS failure pauses like the network and reports one warning per launch', () async {
    failures.addAll([dio(DioExceptionType.badCertificate), dio(DioExceptionType.badCertificate)]);
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    timers.last.fire();
    await settle();

    expect(senderCalls, 2);
    expect(stored().attempts, 0);
    expect(d.pause, OutboxPause.network);
    expect(timers.map((t) => t.delay), const [Duration(seconds: 5), Duration(seconds: 15)]);
    expect(sent, hasLength(1));
    expect(sent.single['message'], 'TLS handshake failed');
    expect(sent.single['level'], 'warning');
    expect((sent.single['tags'] as Map)['section'], 'Network.tls');
  });

  test('a failed identity write pauses like the network, without an attempt or a report', () async {
    final d = await failOnce(OutboxIdentityPersistenceFailure(StateError('disk full')));

    expect(stored().attempts, 0);
    expect(stored().firstServerErrorAt, isNull);
    expect(d.pause, OutboxPause.network);
    expect(timers.single.delay, const Duration(seconds: 5));
    expect(sent, isEmpty);
  });

  test('a namespace change leaves the entry as it is, without a pause', () async {
    final d = await failOnce(const OutboxNamespaceChanged());

    expect(stored().attempts, 0);
    expect(stored().firstServerErrorAt, isNull);
    expect(d.pause, OutboxPause.none);
    expect(timers, isEmpty);
    expect(sent, isEmpty);
  });

  test('row 3: server failures count attempts and pause 5 s … 30 min', () async {
    failures.addAll(List.generate(8, (_) => http503()));
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    for (var i = 0; i < 7; i++) {
      timers.last.fire();
      await settle();
    }

    expect(timers.map((t) => t.delay), const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 45),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 30),
      Duration(minutes: 30),
    ]);
    expect(stored().attempts, 8);
    expect(stored().firstServerErrorAt, t0);
    expect(d.pause, OutboxPause.server);
    expect(sent, isEmpty);
  });

  test('row 3: a successful request does not end a server pause', () async {
    final d = await failOnce(http503());
    expect(d.pause, OutboxPause.server);

    d.onRequestSucceeded();
    d.notifyNetworkAvailable();
    await settle();

    expect(senderCalls, 1);
    expect(d.pause, OutboxPause.server);
    expect(timers.single.isActive, isTrue);
  });

  test('row 3: switching the queue on does not end a server pause', () async {
    final d = await failOnce(http503());

    d.onSettingsChanged();
    await settle();

    expect(senderCalls, 1);
    expect(d.pause, OutboxPause.server);
    expect(timers.single.isActive, isTrue);
  });

  test('row 3: flushQueue ends a server pause', () async {
    final d = await failOnce(http503());
    expect(d.pause, OutboxPause.server);

    await d.flush();

    expect(senderCalls, 2);
    expect(delivered, ['a']);
    expect(d.pause, OutboxPause.none);
    expect(d.pauseUntil, isNull);
    expect(timers.single.isActive, isFalse);
  });

  test('flushQueue ends a network pause', () async {
    final d = await failOnce(dio(DioExceptionType.connectionError));
    expect(d.pause, OutboxPause.network);

    await d.flush();

    expect(delivered, ['a']);
    expect(d.pause, OutboxPause.none);
  });

  test('row 3: returning to the foreground does not end a server pause', () async {
    final d = await failOnce(http503());
    now = t0.add(const Duration(seconds: 2));

    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();

    expect(senderCalls, 1);
    expect(d.pause, OutboxPause.server);
    expect(timers.first.isActive, isFalse);
    expect(timers.last.isActive, isTrue);
    expect(timers.last.delay, const Duration(seconds: 3));
    expect(d.pauseUntil, t0.add(const Duration(seconds: 5)));
  });

  test('returning to the foreground ends a network pause', () async {
    final d = await failOnce(dio(DioExceptionType.connectionError));
    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(timers.single.isActive, isFalse);
    expect(d.pause, OutboxPause.network);

    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();

    expect(delivered, ['a']);
    expect(d.pause, OutboxPause.none);
  });

  test('row 18: background stops timers and resume continues the remaining pause', () async {
    final d = await failOnce(http503());
    expect(timers.single.delay, const Duration(seconds: 5));

    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(timers[0].isActive, isFalse);
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil, t0.add(const Duration(seconds: 5)));

    // Nothing wakes the queue in the background, a new event included.
    await d.enqueue(entry('b'));
    await settle();
    expect(senderCalls, 1);

    now = t0.add(const Duration(seconds: 10));
    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();

    expect(delivered, ['a', 'b']);
    expect(d.pause, OutboxPause.none);
    expect(timers, hasLength(1), reason: 'the pause is over: no new timer');
  });

  test('row 18: resume before the pause ends waits for the rest of it', () async {
    final d = await failOnce(http503());
    d.didChangeAppLifecycleState(AppLifecycleState.detached);
    expect(timers.single.isActive, isFalse);

    now = t0.add(const Duration(seconds: 4));
    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();
    expect(senderCalls, 1);
    expect(timers.last.delay, const Duration(seconds: 1));

    now = t0.add(const Duration(seconds: 5));
    timers.last.fire();
    await settle();
    expect(delivered, ['a']);
  });

  test('row 18: a send that fails after the app left arms no timer until the return', () async {
    final onWire = Completer<void>();
    final d = OutboxDispatcher(
      store: store,
      sender: (e) async {
        senderCalls++;
        await onWire.future;
        throw http503();
      },
      settings: () => const OfflineQueueSettings(),
    );
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    expect(senderCalls, 1);

    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    onWire.complete();
    await settle();

    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil, t0.add(const Duration(seconds: 5)));
    expect(timers, isEmpty);

    now = t0.add(const Duration(seconds: 2));
    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(timers.single.delay, const Duration(seconds: 3));
  });

  test('resume after the clock moved back caps the remaining server pause at 30 min', () async {
    final d = await failOnce(http503());
    expect(d.pauseUntil, t0.add(const Duration(seconds: 5)));
    d.didChangeAppLifecycleState(AppLifecycleState.paused);

    now = t0.subtract(const Duration(days: 3));
    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();

    expect(senderCalls, 1);
    expect(timers.last.isActive, isTrue);
    expect(timers.last.delay, const Duration(minutes: 30));
    expect(d.pauseUntil, now.add(const Duration(minutes: 30)));
  });

  test('row 5: an entry below 10 attempts is kept even after 24 h', () async {
    now = t0.add(const Duration(hours: 30));
    failures.add(http503());
    final d = await startWith(entry('a', attempts: 8, firstServerErrorAt: t0));

    expect(stored().attempts, 9);
    expect(stored().firstServerErrorAt, t0);
    expect(d.pause, OutboxPause.server);
    expect(sent, isEmpty);
  });

  test('row 5: 10 attempts within 24 h are kept', () async {
    now = t0.add(const Duration(hours: 23, minutes: 59, seconds: 59));
    failures.add(http503());
    final d = await startWith(entry('a', attempts: 9, firstServerErrorAt: t0));

    expect(stored().attempts, 10);
    expect(d.pause, OutboxPause.server);
    expect(sent, isEmpty);
  });

  test('row 5: 10 attempts and 24 h drop the entry with a retry budget summary', () async {
    now = t0.add(const Duration(hours: 24));
    failures.add(http503());
    await startWith(entry('a', attempts: 9, firstServerErrorAt: t0));

    expect(store.snapshot(), isEmpty);
    expect(delivered, isEmpty);
    expect(sent.single['message'], 'Outbox dropped 1 entries: retry budget');
    expect((sent.single['extra'] as Map)['reason'], 'retry budget');
  });

  test('row 5: a firstServerErrorAt in the future is clamped to now', () async {
    failures.add(http503());
    final d = await startWith(entry('a', attempts: 3, firstServerErrorAt: t0.add(const Duration(days: 3))));

    expect(stored().attempts, 4);
    expect(stored().firstServerErrorAt, t0);
    expect(d.pause, OutboxPause.server);
  });

  test('row 5: firstServerErrorAt is set once', () async {
    final d = await failOnce(http503());
    expect(stored().firstServerErrorAt, t0);

    failures.add(http503());
    now = t0.add(const Duration(seconds: 5));
    timers.last.fire();
    await settle();

    expect(senderCalls, 2);
    expect(stored().attempts, 2);
    expect(stored().firstServerErrorAt, t0);
    expect(d.pause, OutboxPause.server);
  });

  test('row 9: a local exception is retried like a server error and reported once per type', () async {
    failures.addAll([StateError('boom'), StateError('boom again')]);
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a'));
    await settle();
    timers.last.fire();
    await settle();

    expect(senderCalls, 2);
    expect(stored().attempts, 2);
    expect(stored().firstServerErrorAt, t0);
    expect(d.pause, OutboxPause.server);
    final reports = reportsIn('OutboxDispatcher.send');
    expect(reports, hasLength(1));
    expect(reports.single['level'], 'error');
    expect(reports.single['message'], 'Outbox send failed locally: StateError');
  });

  test('a successful sdk-sentry delivery does not wake the queue', () async {
    // The real report transport, against a loopback sdk-sentry.
    var reportRequests = 0;
    var reportAnswered = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      reportRequests++;
      await request.drain<void>();
      request.response.statusCode = 200;
      await request.response.close();
      reportAnswered = true;
    });
    final originalHook = Api.onRequestSucceeded;
    addTearDown(() async {
      Api.onRequestSucceeded = originalHook;
      ErrorReporter.endpointForTests = null;
      await server.close(force: true);
    });

    final d = await failOnce(dio(DioExceptionType.connectionError));
    // As GravityRepo wires it: a successful Gravity API request wakes the queue.
    Api.onRequestSucceeded = d.onRequestSucceeded;
    expect(d.pause, OutboxPause.network);

    ErrorReporter.sendOverride = null;
    ErrorReporter.disableNetworkForTests = false;
    ErrorReporter.endpointForTests = 'http://127.0.0.1:${server.port}/error';
    ErrorReporter.instance.report(message: 'probe', level: 'warning', section: 'Probe');

    final watch = Stopwatch()..start();
    while (!reportAnswered) {
      if (watch.elapsed > const Duration(seconds: 3)) fail('the report did not reach the loopback sdk-sentry');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // Let the client read the answer and settle the delivery.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(reportRequests, 1);
    expect(senderCalls, 1);
    expect(d.pause, OutboxPause.network);
    expect(timers.single.isActive, isTrue);
  });
}
