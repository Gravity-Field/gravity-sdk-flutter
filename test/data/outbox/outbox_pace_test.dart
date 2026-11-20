import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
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
  late List<String> sentIds;
  late List<Object> failures;
  late List<_FakeTimer> timers;
  late List<_FakeTimer> paceTimers;
  void Function(String id)? onSend;
  late List<Map<String, dynamic>> reports;
  late DateTime now;
  late Duration sendTime;
  late String namespace;

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late double Function() originalJitter;
  late bool originalLifecycleObserverEnabled;
  late bool originalDisableNetwork;

  OutboxEntry entry(String id, {DateTime? createdAt}) =>
      OutboxEntry(id: id, kind: OutboxKind.event, createdAt: createdAt ?? t0, body: {'id': id});

  OutboxEntry wrimp(String id, {DateTime? retryAt}) => OutboxEntry(
    id: id,
    kind: OutboxKind.engagement,
    createdAt: t0,
    url: 'http://127.0.0.1/pixel/$id',
    body: {'modalImpression': true, 'retryAt': ?retryAt?.toIso8601String()},
  );

  DioException badResponse(int status) {
    final options = RequestOptions(path: 'http://127.0.0.1/event', method: 'POST');
    return DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response(requestOptions: options, statusCode: status),
    );
  }

  OutboxDispatcher dispatcher() => OutboxDispatcher(
    store: store,
    sender: (e) async {
      now = now.add(sendTime);
      onSend?.call(e.id);
      if (failures.isNotEmpty) throw failures.removeAt(0);
      sentIds.add(e.id);
    },
    settings: () => const OfflineQueueSettings(),
    namespace: () => namespace,
  );

  Future<OutboxDispatcher> started(List<String> ids, {List<OutboxEntry> more = const []}) async {
    await store.load();
    for (final e in [...ids.map(entry), ...more]) {
      await store.append(e.copyWith(namespace: namespace), maxEntries: 500);
    }
    final d = dispatcher();
    await d.start();
    await pumpEventQueue();
    return d;
  }

  List<Map<String, dynamic>> drops() =>
      reports.where((r) => r['message'].toString().startsWith('Outbox dropped')).toList();

  setUp(() async {
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalJitter = OutboxDispatcher.jitter;
    originalLifecycleObserverEnabled = OutboxDispatcher.lifecycleObserverEnabled;
    originalDisableNetwork = ErrorReporter.disableNetworkForTests;

    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('pace-user');
    store = OutboxStore(prefs: Prefs.forTesting());
    sentIds = [];
    failures = [];
    timers = [];
    paceTimers = [];
    onSend = null;
    reports = [];
    ErrorReporter.sendOverride = reports.add;
    now = t0;
    sendTime = Duration.zero;
    namespace = 'ns-a';
    Clock.now = () => now;
    OutboxDispatcher.timerFactory = (delay, cb) {
      final t = _FakeTimer(delay, cb);
      timers.add(t);
      return t;
    };
    OutboxDispatcher.paceTimerFactory = (delay, cb) {
      final t = _FakeTimer(delay, cb);
      timers.add(t);
      paceTimers.add(t);
      return t;
    };
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.lifecycleObserverEnabled = false;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.paceTimerFactory = null;
    OutboxDispatcher.jitter = originalJitter;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycleObserverEnabled;
    ErrorReporter.disableNetworkForTests = originalDisableNetwork;
  });

  test('row 19: a backlog drains no faster than 5 per second', () async {
    final d = await started(['a', 'b', 'c']);

    expect(sentIds, ['a']);
    expect(paceTimers.last.delay, const Duration(milliseconds: 200));
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b']);
    expect(paceTimers.last.delay, const Duration(milliseconds: 200));
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b', 'c']);
    expect(d.isIdle, isTrue);
    expect(await d.pendingCount, 0);
    // Nothing waits after the last send: the pass ends as soon as the queue is empty.
    expect(paceTimers, hasLength(2));
  });

  test('row 19: time already spent on the previous send counts toward the interval', () async {
    sendTime = const Duration(milliseconds: 150);
    await started(['a', 'b']);

    expect(sentIds, ['a']);
    expect(paceTimers.last.delay, const Duration(milliseconds: 50));
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b']);
  });

  test('row 19: a slow send needs no extra wait', () async {
    sendTime = const Duration(milliseconds: 300);
    await started(['a', 'b', 'c']);

    expect(sentIds, ['a', 'b', 'c']);
    expect(timers, isEmpty);
  });

  test('row 19: a clock that moved back waits no longer than the interval', () async {
    sendTime = const Duration(hours: -1);
    await started(['a', 'b']);

    expect(paceTimers.last.delay, OutboxDispatcher.minSendInterval);
  });

  test('clearQueue during the pacing wait sends nothing more', () async {
    final d = await started(['a', 'b', 'c']);
    expect(sentIds, ['a']);
    final pace = paceTimers.last;

    await d.clear();
    await pumpEventQueue();
    pace.fire();
    await pumpEventQueue();

    expect(sentIds, ['a']);
    expect(d.isIdle, isTrue);
    expect(d.pause, OutboxPause.none);

    // The queue is not stuck: a new event goes out at once.
    await d.enqueue(entry('d'));
    await pumpEventQueue();
    expect(sentIds, ['a', 'd']);
  });

  test('flush waiting on a paced drain completes when clear cuts the wait short', () async {
    final d = await started(['a', 'b']);
    var flushed = false;
    unawaited(d.flush().then((_) => flushed = true));
    await pumpEventQueue();
    expect(flushed, isFalse);

    await d.clear();
    await pumpEventQueue();
    expect(flushed, isTrue);
    expect(sentIds, ['a']);
  });

  test('row 18/19: going to the background ends the pacing wait and the pass; the return resumes it', () async {
    final d = await started(['a', 'b', 'c']);
    final pace = paceTimers.last;

    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    await pumpEventQueue();
    expect(pace.isActive, isFalse);
    expect(d.isIdle, isTrue);
    expect(sentIds, ['a']);

    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(sentIds, ['a', 'b']);
    expect(paceTimers.last.delay, OutboxDispatcher.minSendInterval);
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b', 'c']);
  });

  test('row 18: going to the background during a pacing wait leaves no modal timer; the return resumes the WRIMP', () async {
    final retryAt = t0.add(const Duration(hours: 1));
    final d = await started(['a', 'b'], more: [wrimp('w', retryAt: retryAt)]);
    expect(sentIds, ['a']);
    expect(paceTimers.single.isActive, isTrue);

    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    await pumpEventQueue();
    expect(d.isIdle, isTrue);
    expect(timers.where((t) => t.isActive), isEmpty);

    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    // The return wakes WRIMP retries at once (no modal timer needed), and
    // the pace still holds between the two sends.
    expect(sentIds, ['a', 'b']);
    expect(paceTimers.last.isActive, isTrue);
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b', 'w']);
  });

  test('row 18: nothing arms the modal timer in the background; the foreground sends the WRIMP', () async {
    final retryAt = t0.add(const Duration(hours: 1));
    final d = await started(['a'], more: [wrimp('w', retryAt: retryAt)]);
    expect(sentIds, ['a']);
    final armed = timers.where((t) => t.isActive).single;
    expect(armed.delay, const Duration(hours: 1));

    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(armed.isActive, isFalse);
    // Anything that ends a pass or pokes in the background arms nothing.
    d.poke();
    await d.enqueue(entry('bg'));
    await pumpEventQueue();
    expect(timers.where((t) => t.isActive), isEmpty);
    expect(sentIds, ['a', 'bg']);

    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(sentIds, ['a', 'bg', 'w']);
  });

  test('row 18: a slow send that ends in the background is the last of the pass', () async {
    sendTime = const Duration(milliseconds: 300);
    late OutboxDispatcher d;
    onSend = (id) {
      if (id == 'a') d.didChangeAppLifecycleState(AppLifecycleState.paused);
    };
    await store.load();
    for (final id in ['a', 'b']) {
      await store.append(entry(id).copyWith(namespace: namespace), maxEntries: 500);
    }
    d = dispatcher();
    await d.start();
    await pumpEventQueue();

    expect(sentIds, ['a']);
    expect(paceTimers, isEmpty);
    expect(d.isIdle, isTrue);
  });

  test('row 19: modal WRIMP is paced too', () async {
    await started([], more: [wrimp('w1'), wrimp('w2')]);

    expect(sentIds, ['w1']);
    expect(paceTimers.single.delay, OutboxDispatcher.minSendInterval);
    paceTimers.single.fire();
    await pumpEventQueue();
    expect(sentIds, ['w1', 'w2']);
  });

  test('the pacing wait is not a pause and a network signal does not skip it', () async {
    final d = await started(['a', 'b']);
    expect(d.pause, OutboxPause.none);
    expect(d.isDraining, isTrue);

    d.onRequestSucceeded();
    unawaited(d.flush());
    await pumpEventQueue();
    expect(sentIds, ['a']);

    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a', 'b']);
  });

  test('a server pause that starts during the pacing wait holds the next send', () async {
    final d = await started(['a', 'b']);
    final pace = paceTimers.last;
    final online = entry('online');
    expect(await d.reserve(online), isTrue);
    await d.release(online.id, failure: badResponse(503));
    expect(d.pause, OutboxPause.server);

    pace.fire();
    await pumpEventQueue();
    expect(sentIds, ['a']);
    expect(d.isIdle, isTrue);
  });

  test('a namespace change during the pacing wait sends nothing of the old key', () async {
    final d = await started(['a', 'b']);
    namespace = 'ns-b';

    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['a']);
    expect(d.isIdle, isTrue);
  });

  test('flush drains a backlog when the pacing wait elapses', () async {
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    final d = await started(['a', 'b', 'c']);
    await d.flush();
    expect(sentIds, ['a', 'b', 'c']);
    expect(await d.pendingCount, 0);
  });

  test('sentry rule 4: the prune summary goes out before the paced pass; the pass keeps one summary per reason', () async {
    await store.load();
    await store.append(entry('old', createdAt: t0.subtract(const Duration(days: 8))).copyWith(namespace: namespace), maxEntries: 500);
    failures.addAll([badResponse(400), badResponse(400)]);
    final d = await started(['a', 'b', 'c']);

    // 'a' was refused, the drain waits before 'b': the expiry is reported already.
    expect(drops().map((r) => r['message']), ['Outbox dropped 1 entries: expired']);

    paceTimers.last.fire();
    await pumpEventQueue();
    paceTimers.last.fire();
    await pumpEventQueue();
    expect(sentIds, ['c']);
    expect(d.isIdle, isTrue);
    expect(drops().map((r) => r['message']), [
      'Outbox dropped 1 entries: expired',
      'Outbox dropped 2 entries: HTTP 400',
    ]);
  });
}
