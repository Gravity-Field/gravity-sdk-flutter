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
import '../../support/inert_timer.dart';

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

  /// An HTTP error answer, with a `Retry-After` header when [retryAfter] is set.
  DioException http(int status, {String? retryAfter}) {
    final options = RequestOptions(path: 'http://127.0.0.1/event', method: 'POST');
    return DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response(
        requestOptions: options,
        statusCode: status,
        headers: Headers.fromMap({
          if (retryAfter != null) 'retry-after': [retryAfter],
        }),
      ),
    );
  }

  OutboxEntry modal(String id) => OutboxEntry(
    id: id,
    kind: OutboxKind.engagement,
    createdAt: t0,
    body: {'id': id, 'modalImpression': true},
  );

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
    // The clock stands at t0 in every test: the minute never ends.
    ErrorReporter.instance.resetRateLimitForTests();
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
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.lifecycleObserverEnabled = false;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.paceTimerFactory = null;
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

    expect(delivered, ['a', 'b'], reason: 'overload failures do not mark entries');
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

  group('clearQueue and the server pauses', () {
    test('a Retry-After pause outlives clear and holds a new entry until its end', () async {
      final d = await failOnce(http(429, retryAfter: '120'));
      final pauseTimer = timers.single;
      expect(d.pause, OutboxPause.retryAfter);

      await d.clear();
      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 120)));
      expect(pauseTimer.isActive, isTrue);

      await d.enqueue(entry('b'));
      await settle();
      expect(senderCalls, 1, reason: 'nothing goes out before the server said so');

      pauseTimer.fire();
      await settle();
      expect(delivered, ['b']);
    });

    test('a server pause outlives clear, holds a new entry and keeps its step', () async {
      final d = await failOnce(http503());
      final pauseTimer = timers.single;
      expect(d.pause, OutboxPause.server);
      expect(pauseTimer.delay, const Duration(seconds: 5));

      await d.clear();
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 5)));
      expect(pauseTimer.isActive, isTrue);

      await d.enqueue(entry('b'));
      await settle();
      expect(senderCalls, 1, reason: 'nothing goes out before the pause ends');

      failures.add(http503());
      pauseTimer.fire();
      await settle();
      expect(senderCalls, 2);
      expect(timers.last.delay, const Duration(seconds: 15), reason: 'the server schedule is not reset');
    });

    for (final (name, failure, pause) in [
      ('network', () => dio(DioExceptionType.connectionError), OutboxPause.network),
      ('configuration', () => http(401), OutboxPause.configuration),
    ]) {
      test('clear ends a $name pause', () async {
        final d = await failOnce(failure());
        final pauseTimer = timers.single;
        expect(d.pause, pause);

        await d.clear();
        expect(d.pause, OutboxPause.none);
        expect(d.pauseUntil, isNull);
        expect(pauseTimer.isActive, isFalse);

        await d.enqueue(entry('b'));
        await settle();
        expect(delivered, ['b']);
      });
    }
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
    expect(ErrorReporter.instance.inFlightForTests, 1);

    // The delivery is settled once the client has read the answer.
    final watch = Stopwatch()..start();
    while (ErrorReporter.instance.inFlightForTests > 0) {
      if (watch.elapsed > const Duration(seconds: 3)) fail('the report delivery did not settle');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    expect(reportAnswered, isTrue);
    expect(reportRequests, 1);
    expect(senderCalls, 1);
    expect(d.pause, OutboxPause.network);
    expect(timers.single.isActive, isTrue);
  });

  group('row 4: Retry-After', () {
    List<Map<String, dynamic>> retryAfterReports() =>
        sent.where((p) => (p['message'] as String).startsWith('Outbox paused by Retry-After')).toList();

    test('row 4: 429 with Retry-After 120 waits exactly 120 s without counting', () async {
      final d = await failOnce(http(429, retryAfter: '120'));

      expect(timers.last.delay, const Duration(seconds: 120));
      expect(store.snapshot().single.attempts, 0);
      expect(stored().firstServerErrorAt, isNull);
      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 120)));
    });

    test('row 4: Retry-After is clamped to [1 s, 1 h]', () async {
      failures.addAll([http(429, retryAfter: '0'), http(429, retryAfter: '7200'), http(503, retryAfter: '30')]);
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      timers.last.fire();
      await settle();
      timers.last.fire();
      await settle();

      expect(senderCalls, 3);
      expect(timers.map((t) => t.delay), const [Duration(seconds: 1), Duration(hours: 1), Duration(seconds: 30)]);
      expect(stored().attempts, 0);
      expect(d.pause, OutboxPause.retryAfter);
    });

    test('row 4: Retry-After does not climb the server ladder', () async {
      failures.addAll([http(429, retryAfter: '10'), http503()]);
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      timers.last.fire();
      await settle();

      expect(timers.last.delay, const Duration(seconds: 5), reason: 'the first step of the server schedule');
      expect(stored().attempts, 1);
      expect(d.pause, OutboxPause.server);
    });

    test('row 4: one warning per Retry-After incident', () async {
      failures.addAll(List.generate(3, (_) => http(429, retryAfter: '10')));
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      // The incident, not only the launch rule, holds the next ones back.
      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      for (var i = 0; i < 2; i++) {
        timers.last.fire();
        await settle();
      }

      expect(senderCalls, 3);
      expect(d.pause, OutboxPause.retryAfter);
      final reports = retryAfterReports();
      expect(reports, hasLength(1));
      expect(reports.single['level'], 'warning');
      expect(reports.single['message'], 'Outbox paused by Retry-After on HTTP 429');
      expect((reports.single['tags'] as Map)['section'], 'OutboxDispatcher');
    });

    test('row 4: a delivery ends the incident; the next one may report again', () async {
      failures.add(http(429, retryAfter: '10'));
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      timers.last.fire();
      await settle();
      expect(delivered, ['a']);

      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      failures.add(http(503, retryAfter: '10'));
      await d.enqueue(entry('b'));
      await settle();

      expect(d.pause, OutboxPause.retryAfter);
      expect(retryAfterReports().map((r) => r['message']), [
        'Outbox paused by Retry-After on HTTP 429',
        'Outbox paused by Retry-After on HTTP 503',
      ]);
    });

    test('row 4: a successful request does not shorten Retry-After', () async {
      final d = await failOnce(http(429, retryAfter: '120'));

      d.onRequestSucceeded();
      d.notifyNetworkAvailable();
      d.onSettingsChanged();
      await settle();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 120)));
      expect(timers.single.isActive, isTrue);
    });

    test('row 4: flushQueue respects Retry-After', () async {
      final d = await failOnce(http(429, retryAfter: '120'));

      await d.flush();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 120)));

      now = t0.add(const Duration(seconds: 120));
      timers.last.fire();
      await settle();
      expect(delivered, ['a']);
      expect(d.pause, OutboxPause.none);
    });

    test('flushQueue called repeatedly during Retry-After sends nothing and does not spin', () async {
      final d = await failOnce(http(429, retryAfter: '600'));
      final until = d.pauseUntil;

      for (var i = 0; i < 50; i++) {
        await d.flush();
      }

      expect(senderCalls, 1);
      expect(timers.where((t) => t.isActive), hasLength(1));
      expect(timers, hasLength(1), reason: 'no timer was re-armed');
      expect(d.pauseUntil, until);
      expect(d.isIdle, isTrue);
    });

    test('row 4: flushQueue still drains WRIMP during Retry-After', () async {
      final d = await failOnce(http(429, retryAfter: '120'));
      await store.append(modal('m'), maxEntries: 500);

      await d.flush();

      expect(delivered, ['m']);
      expect(senderCalls, 2);
      expect(d.pause, OutboxPause.retryAfter);
      expect(stored().id, 'a');
    });

    test('row 4: a proxyUrl change does not lift Retry-After', () async {
      final d = await failOnce(http(429, retryAfter: '120'));

      d.onConfigurationChanged();
      await settle();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.retryAfter);
      expect(timers.single.isActive, isTrue);
    });

    test('row 4: the return to the foreground waits for the rest of Retry-After', () async {
      final d = await failOnce(http(429, retryAfter: '120'));
      d.didChangeAppLifecycleState(AppLifecycleState.paused);

      now = t0.add(const Duration(seconds: 100));
      d.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await settle();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.retryAfter);
      expect(timers.last.isActive, isTrue);
      expect(timers.last.delay, const Duration(seconds: 20));
    });
  });

  group('row 6: configuration pause', () {
    List<Map<String, dynamic>> configurationReports() =>
        sent.where((p) => (p['tags'] as Map)['outcome'] == 'configuration').toList();

    test('redirects without a status share the 3xx report type and keep 4xx separate', () {
      final d = dispatcher();
      for (final status in <int?>[0, null, 301, 307]) {
        d.reportConfigurationRefusal(status, queuePaused: false);
      }
      d.reportConfigurationRefusal(401, queuePaused: true);

      expect(configurationReports().map((r) => r['message']), [
        'Event delivery refused by configuration: HTTP 3xx',
        'Event delivery refused by configuration: HTTP 401',
      ]);
      expect(configurationReports().first['extra'], {'status': 0, 'context': 'sent without the queue'});
    });

    /// Two queued entries; the first gets [failure] and stops the queue.
    Future<OutboxDispatcher> pausedBy(Object failure) async {
      await store.append(entry('a'), maxEntries: 500);
      await store.append(entry('b'), maxEntries: 500);
      failures.add(failure);
      final d = dispatcher();
      await d.start();
      await settle();
      expect(d.pause, OutboxPause.configuration);
      expect(senderCalls, 1);
      return d;
    }

    test('row 6: 401 pauses the whole queue 1 min → … → 1 h, entries kept and not counted', () async {
      final d = await pausedBy(http(401));
      failures.addAll(List.generate(6, (_) => http(401)));
      for (var i = 0; i < 6; i++) {
        timers.last.fire();
        await settle();
      }

      expect(senderCalls, 7, reason: 'one probe per pause, unmarked entries first');
      expect(timers.map((t) => t.delay), const [
        Duration(minutes: 1),
        Duration(minutes: 2),
        Duration(minutes: 5),
        Duration(minutes: 15),
        Duration(minutes: 30),
        Duration(hours: 1),
        Duration(hours: 1),
      ]);
      expect(store.snapshot().map((e) => e.id), ['a', 'b']);
      expect(store.snapshot().map((e) => e.attempts), [0, 0]);
      expect(store.snapshot().map((e) => e.firstServerErrorAt), [null, null]);
      expect(d.pause, OutboxPause.configuration);
      expect(d.pauseUntil, t0.add(const Duration(hours: 1)));
    });

    test('row 6: 403, 404, 407, 301 and 307 are configuration failures too', () async {
      for (final status in [403, 404, 407, 301, 307]) {
        failures.add(http(status));
      }
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      expect(d.pause, OutboxPause.configuration);
      for (var i = 0; i < 4; i++) {
        timers.last.fire();
        await settle();
        expect(d.pause, OutboxPause.configuration);
      }

      expect(senderCalls, 5);
      expect(stored().attempts, 0);
      expect(delivered, isEmpty);
    });

    test('row 6: a configuration change lifts the pause and sends at once', () async {
      final d = await pausedBy(http(401));

      d.onConfigurationChanged();
      await settle();

      expect(delivered, ['a', 'b'], reason: 'a configuration change clears refusal marks');
      expect(d.pause, OutboxPause.none);
      expect(timers.single.isActive, isFalse);
    });

    test('row 6: a configuration change lifts the pause but the ladder continues', () async {
      final d = await pausedBy(http(401));
      failures.add(http(401));
      timers.last.fire();
      await settle();
      expect(timers.last.delay, const Duration(minutes: 2));

      failures.add(http(404));
      d.onConfigurationChanged();
      await settle();

      expect(senderCalls, 3);
      expect(d.pause, OutboxPause.configuration);
      expect(timers.last.delay, const Duration(minutes: 5), reason: 'only a delivery restarts the ladder');
    });

    test('row 6: a configuration change ends a network pause too', () async {
      final d = await failOnce(dio(DioExceptionType.connectionError));
      expect(d.pause, OutboxPause.network);

      d.onConfigurationChanged();
      await settle();

      expect(delivered, ['a']);
      expect(d.pause, OutboxPause.none);
    });

    test('row 6: a configuration change leaves a server pause alone', () async {
      final d = await failOnce(http503());

      d.onConfigurationChanged();
      await settle();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.server);
      expect(timers.single.isActive, isTrue);
    });

    test('row 6: an answer about the setup before a change does not pause the new one', () async {
      final onWire = Completer<void>();
      final d = OutboxDispatcher(
        store: store,
        sender: (e) async {
          senderCalls++;
          if (senderCalls == 1) {
            await onWire.future;
            throw http(401);
          }
          delivered.add(e.id);
        },
        settings: () => const OfflineQueueSettings(),
      );
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      expect(senderCalls, 1);

      d.onConfigurationChanged();
      onWire.complete();
      await settle();

      expect(delivered, ['a']);
      expect(d.pause, OutboxPause.none);
      expect(timers, isEmpty);
    });

    test('row 6: flushQueue and the timer lift the pause', () async {
      final d = await pausedBy(http(401));
      await d.flush();
      expect(delivered, ['b', 'a']);
      expect(d.pause, OutboxPause.none);

      failures.add(http(403));
      await d.enqueue(entry('c'));
      await settle();
      expect(d.pause, OutboxPause.configuration);
      expect(timers.last.delay, const Duration(minutes: 1), reason: 'a delivery restarted the ladder');
      timers.last.fire();
      await settle();
      expect(delivered, ['b', 'a', 'c']);
      expect(d.pause, OutboxPause.none);
    });

    test('row 6: success, notifyNetworkAvailable and resume do not lift it', () async {
      final d = await pausedBy(http(401));
      final until = d.pauseUntil;

      d.onRequestSucceeded();
      d.notifyNetworkAvailable();
      d.onSettingsChanged();
      await settle();
      d.didChangeAppLifecycleState(AppLifecycleState.paused);
      now = t0.add(const Duration(seconds: 20));
      d.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await settle();

      expect(senderCalls, 1);
      expect(d.pause, OutboxPause.configuration);
      expect(d.pauseUntil, until);
      expect(timers.last.isActive, isTrue);
      expect(timers.last.delay, const Duration(seconds: 40));
    });

    test('row 6: one report per configuration status class per launch', () async {
      final d = await pausedBy(http(401));
      failures.addAll([http(401), http(401)]);
      for (var i = 0; i < 2; i++) {
        timers.last.fire();
        await settle();
      }
      timers.last.fire();
      await settle();
      expect(delivered, ['a', 'b']);

      failures.addAll([http(403), http(403)]);
      await d.enqueue(entry('c'));
      await settle();
      timers.last.fire();
      await settle();
      expect(d.pause, OutboxPause.configuration);
      expect(senderCalls, 7);

      final reports = configurationReports();
      expect(reports, hasLength(1));
      expect(reports.single['level'], 'error');
      expect(reports.single['message'], 'Event delivery refused by configuration: HTTP 401');
      expect((reports.single['tags'] as Map)['section'], 'OutboxDispatcher');
    });

    test('a configuration incident reports both redirect and client classes, then suppresses the delivered type',
        () async {
      failures.addAll([http(302), http(401), http(401)]);
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      timers.last.fire();
      await settle();

      expect(configurationReports().map((r) => r['message']), [
        'Event delivery refused by configuration: HTTP 302',
        'Event delivery refused by configuration: HTTP 401',
      ]);
      timers.last.fire();
      await settle();
      expect(senderCalls, 3);
      expect(configurationReports(), hasLength(2));
      expect(d.pause, OutboxPause.configuration);
    });

    test('a configuration report whose delivery failed is retried within the same incident', () async {
      var attempts = 0;
      ErrorReporter.sendOverride = (payload) async {
        attempts++;
        if (attempts == 1) throw StateError('sdk-sentry unreachable');
        sent.add(payload);
      };
      failures.addAll([http(401), http(401), http(401)]);
      final d = dispatcher();
      await d.start();
      await d.enqueue(entry('a'));
      await settle();
      expect(configurationReports(), isEmpty);

      timers.last.fire();
      await settle();
      expect(attempts, 2);
      expect(configurationReports().single['message'], 'Event delivery refused by configuration: HTTP 401');
      timers.last.fire();
      await settle();
      expect(senderCalls, 3);
      expect(attempts, 2, reason: 'successful delivery suppresses the type for the rest of the launch');
      expect(d.pause, OutboxPause.configuration);
    });

    test('row 6: the report limiter alone suppresses configuration reports', () async {
      await pausedBy(http(401));
      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      failures.add(http(404));
      timers.last.fire();
      await settle();

      expect(configurationReports().map((r) => r['message']), [
        'Event delivery refused by configuration: HTTP 401',
        'Event delivery refused by configuration: HTTP 404',
      ]);
    });
  });

  test('row 7: 422 drops only that entry with an HTTP summary', () async {
    await store.append(entry('a'), maxEntries: 500);
    await store.append(entry('b'), maxEntries: 500);
    failures.add(http(422));
    final d = dispatcher();
    await d.start();
    await settle();

    expect(delivered, ['b']);
    expect(store.snapshot(), isEmpty);
    expect(d.pause, OutboxPause.none);
    expect(sent.single['message'], 'Outbox dropped 1 entries: HTTP 422');
    expect((sent.single['extra'] as Map)['reason'], 'HTTP 422');
  });

  group('pauses the online path and a drain set together', () {
    test('a later Retry-After extends a running Retry-After pause', () async {
      final d = dispatcher();
      await d.start();
      expect(await d.reserve(entry('o1')), isTrue);
      await d.release('o1', failure: http(429, retryAfter: '30'));
      expect(d.pauseUntil, t0.add(const Duration(seconds: 30)));

      expect(await d.reserve(entry('o2')), isTrue);
      await d.release('o2', failure: http(429, retryAfter: '3600'));

      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(hours: 1)));
      expect(timers.where((t) => t.isActive).single.delay, const Duration(hours: 1));
    });

    test('an earlier Retry-After does not shorten a running one', () async {
      final d = dispatcher();
      await d.start();
      expect(await d.reserve(entry('o1')), isTrue);
      await d.release('o1', failure: http(429, retryAfter: '3600'));
      expect(await d.reserve(entry('o2')), isTrue);
      await d.release('o2', failure: http(429, retryAfter: '30'));

      expect(d.pauseUntil, t0.add(const Duration(hours: 1)));
      expect(timers.where((t) => t.isActive).single.delay, const Duration(hours: 1));
    });

    for (final (name, failure) in [
      ('a 503', http503()),
      ('a network failure', dio(DioExceptionType.connectionError)),
    ]) {
      test('$name of a queued send does not cut short a Retry-After the online path set meanwhile', () async {
        final onWire = Completer<void>();
        final d = OutboxDispatcher(
          store: store,
          sender: (e) async {
            await onWire.future;
            throw failure;
          },
          settings: () => const OfflineQueueSettings(),
        );
        await store.append(entry('q'), maxEntries: 500);
        await d.start();
        await settle();
        expect(d.isDraining, isTrue);

        expect(await d.reserve(entry('online')), isTrue);
        await d.release('online', failure: http(429, retryAfter: '3600'));
        onWire.complete();
        await settle();

        expect(d.pause, OutboxPause.retryAfter);
        expect(d.pauseUntil, t0.add(const Duration(hours: 1)));
        expect(timers.where((t) => t.isActive).single.delay, const Duration(hours: 1));
      });
    }
  });

  group('an event kept off the wire by its session request', () {
    test('a server failure of /visit in a drain starts a server pause without an attempt', () async {
      final d = await failOnce(OutboxNotSent(http503()));

      expect(stored().attempts, 0);
      expect(stored().firstServerErrorAt, isNull);
      expect(d.pause, OutboxPause.server);
      expect(timers.single.delay, const Duration(seconds: 5));
      expect(sent, isEmpty, reason: '/visit reports its own failure');

      // A success elsewhere does not end it.
      d.onRequestSucceeded();
      expect(d.pause, OutboxPause.server);
    });

    test('a Retry-After of /visit in a drain is waited out without an attempt', () async {
      final d = await failOnce(OutboxNotSent(http(503, retryAfter: '120')));

      expect(stored().attempts, 0);
      expect(d.pause, OutboxPause.retryAfter);
      expect(d.pauseUntil, t0.add(const Duration(seconds: 120)));
      expect(sent, isEmpty);
    });

    test('a network failure of /visit in a drain still pauses like the network', () async {
      final d = await failOnce(OutboxNotSent(dio(DioExceptionType.connectionError)));

      expect(stored().attempts, 0);
      expect(d.pause, OutboxPause.network);
      expect(sent, isEmpty);
    });

    test('a server failure of /visit on the online path starts a server pause without an attempt', () async {
      final d = dispatcher();
      await d.start();
      expect(await d.reserve(entry('online')), isTrue);
      await d.release('online', cause: http503());

      expect(stored().attempts, 0);
      expect(stored().firstServerErrorAt, isNull);
      expect(d.pause, OutboxPause.server);
      expect(senderCalls, 0, reason: 'the server that just failed is not asked again at once');
      expect(sent, isEmpty);
    });

    test('a network failure of /visit on the online path wakes the drain as before', () async {
      final d = dispatcher();
      await d.start();
      expect(await d.reserve(entry('online')), isTrue);
      await d.release('online', cause: dio(DioExceptionType.connectionError));
      await settle();

      expect(d.pause, OutboxPause.none);
      expect(delivered, ['online']);
    });
  });

  group('a modal WRIMP that could not be stored', () {
    OutboxEntry largeModal() => OutboxEntry(
      id: 'w',
      kind: OutboxKind.engagement,
      createdAt: t0,
      body: {'id': 'w', 'modalImpression': true, 'pad': 'x' * (OutboxDispatcher.maxPersistedBodyBytes + 1)},
    );

    test('a network failure of its one send is not reported', () async {
      failures.add(dio(DioExceptionType.connectionError));
      final d = dispatcher();
      await d.start();

      expect(await d.deliverModal(largeModal()), isFalse);
      expect(senderCalls, 1);
      expect(reportsIn('OutboxDispatcher.modalBestEffort'), isEmpty);
    });

    test('a server failure of its one send is still reported', () async {
      failures.add(http503());
      final d = dispatcher();
      await d.start();

      expect(await d.deliverModal(largeModal()), isFalse);
      expect(reportsIn('OutboxDispatcher.modalBestEffort'), hasLength(1));
    });
  });
}
