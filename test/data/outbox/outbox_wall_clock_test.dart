import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_namespace.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/inert_timer.dart';
import '../../support/outbox_disk.dart';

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

/// A device without a clock battery boots at 1970 (or 2000) and runs on that
/// date until NTP sets it: no time the queue reads then is a real one.
void main() {
  // Minutes after boot on a device whose clock is not set yet.
  final unset = DateTime.utc(1970, 1, 1, 0, 5);
  // The real date once the clock is synced.
  final synced = DateTime.utc(2026, 11, 21, 12);
  final t0 = DateTime.utc(2026, 8, 28, 11);

  late OutboxStore store;
  late List<Map<String, dynamic>> sent; // error reports
  late List<String> delivered;
  late List<Object> failures;
  late List<_FakeTimer> timers;
  late DateTime now;

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late double Function() originalJitter;
  late bool originalLifecycleObserverEnabled;
  late bool originalDisableNetwork;

  DioException http503() {
    final options = RequestOptions(path: 'http://127.0.0.1/event', method: 'POST');
    return DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response(requestOptions: options, statusCode: 503),
    );
  }

  DioException offline() => DioException(
    requestOptions: RequestOptions(path: 'http://127.0.0.1/event', method: 'POST'),
    type: DioExceptionType.connectionError,
  );

  OutboxEntry entry(String id, {required DateTime createdAt, int attempts = 0, DateTime? firstServerErrorAt}) =>
      OutboxEntry(
        id: id,
        kind: OutboxKind.event,
        createdAt: createdAt,
        body: {'id': id},
        attempts: attempts,
        firstServerErrorAt: firstServerErrorAt,
      );

  OutboxDispatcher dispatcher({String namespace = ''}) => OutboxDispatcher(
    store: store,
    sender: (e) async {
      if (failures.isNotEmpty) throw failures.removeAt(0);
      delivered.add(e.id);
    },
    settings: () => const OfflineQueueSettings(),
    namespace: () => namespace,
  );

  Future<void> settle() => pumpEventQueue();

  OutboxEntry stored() => store.snapshot().single;

  Future<Map<String, dynamic>> onDisk() async => (await readDiskOutbox()).single;

  /// Fires the pending pause timer at [at] and lets the drain finish.
  Future<void> retryAt(DateTime at) async {
    now = at;
    timers.last.fire();
    await settle();
  }

  setUp(() async {
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalJitter = OutboxDispatcher.jitter;
    originalLifecycleObserverEnabled = OutboxDispatcher.lifecycleObserverEnabled;
    originalDisableNetwork = ErrorReporter.disableNetworkForTests;

    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.instance.resetRateLimitForTests();
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('wall-clock-user');
    store = OutboxStore(prefs: Prefs.forTesting());
    sent = [];
    delivered = [];
    failures = [];
    timers = [];
    now = synced;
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

  test('the plausible wall clock starts on 2026-01-01 UTC', () {
    expect(minPlausibleWallClock, DateTime.utc(2026, 1, 1));
  });

  test('ageAt: a creation time from before the clock was set is no age once it is set', () {
    final early = entry('early', createdAt: unset);
    expect(early.ageAt(synced), Duration.zero);
    expect(early.ageAt(unset.add(const Duration(minutes: 1))), const Duration(minutes: 1));
    expect(entry('a', createdAt: t0).ageAt(synced), synced.difference(t0));
  });

  test('row 23: an unset clock does not clamp a creation time it sees as future', () async {
    now = unset;
    final ahead = entry('ahead', createdAt: t0);
    SharedPreferences.setMockInitialValues({ahead.storageKey: jsonEncode(ahead.toJson())});
    // Prefs reads the instance installed when it is created.
    store = OutboxStore(prefs: Prefs.forTesting());

    await store.load();

    expect(stored().createdAt, t0);
    expect((await onDisk())['createdAt'], '2026-08-28T11:00:00.000Z', reason: 'nothing is written back');
    expect(sent, isEmpty);
  });

  test('row 23: an unset clock keeps a future firstServerErrorAt when it counts a failure', () async {
    now = unset;
    failures.add(http503());
    await store.append(entry('a', createdAt: t0, attempts: 3, firstServerErrorAt: t0), maxEntries: 500);
    final d = dispatcher();
    await d.start();
    await settle();

    expect(stored().attempts, 4);
    expect(stored().firstServerErrorAt, t0);
    expect(stored().createdAt, t0);
    expect(d.pause, OutboxPause.server);
  });

  test('an entry stamped by an unset clock is stamped again on load once the clock is synced', () async {
    final early = entry(
      'early',
      createdAt: unset,
      attempts: 2,
      firstServerErrorAt: unset,
    );
    SharedPreferences.setMockInitialValues({early.storageKey: jsonEncode(early.toJson())});
    // Prefs reads the instance installed when it is created.
    store = OutboxStore(prefs: Prefs.forTesting());

    await store.load();

    expect(stored().createdAt, synced);
    expect(stored().firstServerErrorAt, isNull);
    expect(stored().attempts, 2);
    final disk = await onDisk();
    expect(disk['createdAt'], '2026-11-21T12:00:00.000Z');
    expect(disk.containsKey('firstServerErrorAt'), isFalse);
  });

  test('an entry queued with an unset clock is restamped and delivered after the sync in the same launch', () async {
    now = unset;
    failures.add(offline());
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a', createdAt: unset));
    await settle();
    expect(stored().createdAt, unset, reason: 'an unset clock is no time to restamp to');
    expect(d.pause, OutboxPause.network);

    // NTP sets the clock, the network is still down.
    failures.add(offline());
    await retryAt(synced);

    expect(stored().createdAt, synced, reason: 'not EXPIRED by its 1970 stamp');
    expect((await onDisk())['createdAt'], '2026-11-21T12:00:00.000Z');

    await retryAt(synced.add(const Duration(seconds: 20)));

    expect(delivered, ['a']);
    expect(store.snapshot(), isEmpty);
    expect(sent, isEmpty, reason: 'no expired summary');
  });

  for (final (stampName, stamp) in [
    ('1970', unset),
    ('the future', DateTime.utc(2030, 1, 1)),
  ]) {
    for (final modal in [false, true]) {
      for (final reloadAfterSync in [false, true]) {
        final kind = modal ? 'WRIMP' : '/event';
        final syncPath = reloadAfterSync ? 'on reload' : 'in the same launch';
        test(
          'N10: foreign $kind stamped in $stampName gets its full TTL after NTP $syncPath',
          () async {
            const maxAge = Duration(days: 7);
            final foreignNamespace = outboxNamespace(
              'old-api-key',
              'old-section',
            );
            final currentNamespace = outboxNamespace(
              'current-api-key',
              'current-section',
            );
            final queued = OutboxEntry(
              id: 'foreign',
              kind: modal ? OutboxKind.engagement : OutboxKind.event,
              createdAt: stamp,
              namespace: foreignNamespace,
              sequence: 1,
              url: modal ? 'https://example.test/engagement?type=WRIMP&user=original' : null,
              body: modal
                  ? {'modalImpression': true}
                  : {
                      'sec': 'old-section',
                      'user': {'uid': 'original'},
                      'data': [
                        {
                          'type': 'queued',
                          'eventTime': stamp.toIso8601String(),
                        },
                      ],
                    },
            );
            final originalJson = queued.toJson();
            SharedPreferences.setMockInitialValues({
              queued.storageKey: jsonEncode(originalJson),
            });
            store = OutboxStore(prefs: Prefs.forTesting());
            now = unset;
            var d = dispatcher(namespace: currentNamespace);
            await d.start();
            await d.flush();

            expect(
              stored().createdAt,
              stamp,
              reason: '1970 is no time to restamp to',
            );
            expect(await onDisk(), originalJson);
            expect(
              delivered,
              isEmpty,
              reason: 'the current key must never send a foreign entry',
            );
            expect(await d.pendingCount, 0);
            expect(sent, isEmpty);

            now = unset.add(maxAge).add(const Duration(seconds: 1));
            await d.flush();
            expect(store.snapshot(), hasLength(1), reason: 'an unset clock cannot consume the delivery TTL');
            expect(stored().createdAt, stamp);
            expect(await onDisk(), originalJson);

            now = synced;
            if (reloadAfterSync) {
              store = OutboxStore(prefs: Prefs.forTesting());
              d = dispatcher(namespace: currentNamespace);
              await d.start();
            }
            await d.flush();

            expect(
              stored().createdAt,
              synced,
              reason: 'NTP starts a full TTL instead of expiring the entry',
            );
            expect(
              stored().namespace,
              foreignNamespace,
              reason: 'restamping must not adopt the current key',
            );
            expect(stored().attempts, 0);
            final restampedJson = {
              ...originalJson,
              'createdAt': '2026-11-21T12:00:00.000Z',
            };
            expect(
              await onDisk(),
              restampedJson,
              reason: 'the frozen request and storage namespace stay intact',
            );
            expect(delivered, isEmpty);
            expect(sent, isEmpty, reason: 'NTP is not an expiry');

            now = synced.add(maxAge).subtract(const Duration(seconds: 1));
            await d.flush();
            expect(
              stored().createdAt,
              synced,
              reason: 'later drains must not extend the TTL',
            );
            expect(await onDisk(), restampedJson);
            final reloaded = OutboxStore(prefs: Prefs.forTesting());
            await reloaded.load();
            expect(
              reloaded.snapshot().single.createdAt,
              synced,
              reason: 'the restamp survives restart',
            );

            // Prove this dispatcher can send with the current key while the
            // foreign entry stays queued for its own namespace until expiry.
            await d.enqueue(entry('current', createdAt: now));
            await d.flush();
            expect(delivered, ['current']);
            expect(stored().id, 'foreign');
            expect(stored().namespace, foreignNamespace);
            expect(await d.pendingCount, 0);
            expect(sent, isEmpty);

            now = synced.add(maxAge);
            await d.flush();
            expect(
              store.snapshot(),
              isEmpty,
              reason: 'the full TTL ends at restamp + maxAge',
            );
            expect(await readDiskOutbox(), isEmpty);
            expect(delivered, [
              'current',
            ], reason: 'expiry never sends with the current key');
            expect(sent.single['extra'], containsPair('reason', 'expired'));
            expect(sent.single['extra'], containsPair('count', 1));

            now = now.add(const Duration(seconds: 1));
            await d.flush();
            expect(await readDiskOutbox(), isEmpty);
            expect(sent, hasLength(1));
          },
        );
      }
    }
  }

  test('server failures under an unset clock do not start the retry budget', () async {
    now = unset;
    failures.addAll(List.generate(9, (_) => http503()));
    final d = dispatcher();
    await d.start();
    await d.enqueue(entry('a', createdAt: unset));
    await settle();
    for (var i = 1; i < 9; i++) {
      await retryAt(unset.add(Duration(hours: i * 4)));
    }
    expect(stored().attempts, 9);
    expect(stored().firstServerErrorAt, isNull);

    // The first failure with a set clock starts the budget.
    failures.add(http503());
    await retryAt(synced);
    expect(stored().attempts, 10);
    expect(stored().firstServerErrorAt, synced);
    expect(d.pause, OutboxPause.server);

    failures.add(http503());
    await retryAt(synced.add(const Duration(hours: 23)));
    expect(stored().attempts, 11, reason: 'kept: 24 h have not passed since the first counted failure');

    failures.add(http503());
    await retryAt(synced.add(const Duration(hours: 24)));
    expect(store.snapshot(), isEmpty);
    expect(delivered, isEmpty);
    expect(sent.single['message'], 'Outbox dropped 1 entries: retry budget');
  });

  test('a firstServerErrorAt from an unset clock is not the start of the budget', () async {
    failures.add(http503());
    await store.append(
      entry('a', createdAt: synced, attempts: 12, firstServerErrorAt: unset),
      maxEntries: 500,
    );
    final d = dispatcher();
    await d.start();
    await settle();

    expect(stored().attempts, 13, reason: 'not dropped as if 56 years had passed');
    expect(stored().firstServerErrorAt, synced);
    expect(d.pause, OutboxPause.server);
  });
}
