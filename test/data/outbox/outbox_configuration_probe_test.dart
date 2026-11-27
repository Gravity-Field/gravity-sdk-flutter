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
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/inert_timer.dart';
import '../../support/outbox_disk.dart';
import '../../support/always_outbox_owner.dart';

class _OwnerWithPeer extends AlwaysOutboxOwner {
  @override
  bool get hasPeers => true;
}

class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback, this.pause);
  final Duration delay;
  final void Function() callback;
  final OutboxPause pause;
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

class _RefuseRemovalPrefs extends Prefs {
  _RefuseRemovalPrefs() : super.forTesting();
  String? refusedKey;
  final removals = <String>[];
  @override
  Future<void> removeOutboxEntry(String key) async {
    removals.add(key);
    if (key == refusedKey) throw StateError('delete refused');
    return super.removeOutboxEntry(key);
  }
}

class _FailNextWritePrefs extends Prefs {
  _FailNextWritePrefs() : super.forTesting();
  bool failNext = false;
  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    if (failNext) {
      failNext = false;
      throw StateError('write refused once');
    }
    return super.writeOutboxEntry(key, json);
  }
}

class _HoldReplaceStore extends OutboxStore {
  _HoldReplaceStore() : super(prefs: Prefs.forTesting());
  final write = Completer<void>();
  bool hold = true;
  @override
  Future<void> replace(OutboxEntry entry, {bool Function()? precondition, bool rollbackOnFailure = false}) async {
    if (hold) await write.future;
    await super.replace(entry, precondition: precondition, rollbackOnFailure: rollbackOnFailure);
  }
}

void main() {
  final t0 = DateTime.utc(2026, 11, 27, 12);
  late DateTime now;
  late OutboxStore store;
  late OfflineQueueSettings settings;
  late OutboxDispatcher d;
  late List<String> attempted;
  late List<String> delivered;
  late List<String> dropped;
  late List<_ManualTimer> timers;
  late List<Map<String, dynamic>> reports;
  late Future<void> Function(OutboxEntry) send;
  final originalNow = Clock.now;
  final originalTimer = OutboxDispatcher.timerFactory;
  final originalPace = OutboxDispatcher.paceTimerFactory;
  final originalJitter = OutboxDispatcher.jitter;
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;

  DioException http(int status, {String? retryAfter}) {
    final options = RequestOptions(
      path: 'http://127.0.0.1/event',
      method: 'POST',
    );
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

  OutboxEntry entry(String id) => OutboxEntry(
    id: id,
    kind: OutboxKind.event,
    createdAt: now,
    body: {'id': id},
  );

  List<Map<String, dynamic>> configurationReports() =>
      reports.where((r) => (r['tags'] as Map)['outcome'] == 'configuration').toList();
  List<Map<String, dynamic>> rejectionReports() =>
      reports.where((r) => (r['extra'] as Map?)?['reason'] == 'HTTP 403').toList();

  Future<void> settle() async {
    await pumpEventQueue(times: 50);
  }

  Future<void> start(List<String> ids, {bool background = false, bool peers = false}) async {
    for (final id in ids) {
      await store.append(entry(id), maxEntries: 500);
    }
    d = OutboxDispatcher(
      store: store,
      owner: peers ? _OwnerWithPeer() : null,
      sender: (e) async {
        now = now.add(const Duration(milliseconds: 1));
        attempted.add(e.id);
        await send(e);
        delivered.add(e.id);
      },
      settings: () => settings,
      onDropped: (e) => dropped.add(e.id),
    );
    if (background) d.didChangeAppLifecycleState(AppLifecycleState.paused);
    await d.start();
    await settle();
  }

  Future<void> endPause() async {
    final timer = timers.lastWhere((t) => t.isActive);
    now = d.pauseUntil!;
    timer.fire();
    await settle();
  }

  Future<void> onlineSuccess(String id) async {
    await d.reserve(entry(id));
    now = now.add(const Duration(seconds: 1));
    final sentAt = now;
    await d.complete(id, sentAt: sentAt);
    await settle();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SessionManager.instance.restoreUserId('probe-user');
    now = t0;
    Clock.now = () => now;
    store = OutboxStore(prefs: Prefs.forTesting());
    settings = const OfflineQueueSettings();
    attempted = [];
    delivered = [];
    dropped = [];
    timers = [];
    reports = [];
    send = (_) async {};
    ErrorReporter.sendOverride = reports.add;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    OutboxDispatcher.timerFactory = (delay, callback) {
      final timer = _ManualTimer(delay, callback, d.pause);
      timers.add(timer);
      return timer;
    };
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimer;
    OutboxDispatcher.paceTimerFactory = originalPace;
    OutboxDispatcher.jitter = originalJitter;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
  });

  for (final status in [403, 500]) {
    test('T22 queued_late_success_keeps_the_${status}_pause_and_next_step', () async {
      await start([]);
      final reply = Completer<void>();
      send = (e) async {
        if (e.id == 'N') return reply.future;
        throw http(status);
      };
      final sentAt = now;
      await d.enqueue(entry('N'));
      await settle();
      expect(attempted, ['N']);
      now = now.add(const Duration(seconds: 1));
      await d.reserve(entry('A'));
      await d.release('A', failure: http(status));
      final until = d.pauseUntil;
      reply.complete();
      await settle();
      expect(d.pause, status == 403 ? OutboxPause.configuration : OutboxPause.server);
      expect(d.pauseUntil, until);
      expect(d.lastEventDeliveredAt, sentAt);
      expect(delivered, ['N']);
      expect(dropped, isEmpty);
      await endPause();
      expect(store.snapshot().single.id, 'A');
      expect(d.personalRetryTimes, isEmpty);
      expect(timers.last.delay, status == 403 ? const Duration(minutes: 2) : const Duration(seconds: 15));
      expect(dropped, isEmpty);
    });
  }

  test('D36 a_slow_queued_success_does_not_refresh_the_ten_minute_window', () async {
    send = (_) async => throw http(403);
    await start(['A']);
    final reply = Completer<void>();
    send = (e) async {
      if (e.id == 'N') return reply.future;
      throw http(403);
    };
    now = now.add(const Duration(seconds: 1));
    await d.enqueue(entry('N'));
    final sentAt = now;
    final flushing = d.flush();
    await settle();
    expect(attempted, ['A', 'N']);
    now = now.add(const Duration(minutes: 11));
    reply.complete();
    await flushing;
    await settle();
    expect(d.lastEventDeliveredAt, sentAt);
    expect(dropped, isEmpty);
    expect(store.snapshot().single.id, 'A');
    expect(d.pause, OutboxPause.configuration);
  });

  test('D38 online_success_between_overload_pauses_preserves_the_server_step', () async {
    send = (_) async => throw http(503);
    await start(['A']);
    expect(timers.single.delay, const Duration(seconds: 5));
    settings = const OfflineQueueSettings(enabled: false);
    await endPause();
    await onlineSuccess('N');
    settings = const OfflineQueueSettings();
    d.poke();
    await settle();
    expect(timers.last.delay, const Duration(seconds: 15));
    expect(store.snapshot().single.attempts, 2);
  });

  test('T1 bad_event_first_is_skipped_then_dropped', () async {
    send = (e) async {
      if (e.id == 'A') throw http(403);
    };
    await start(['A', 'B', 'C']);
    expect(d.pause, OutboxPause.configuration);
    expect(timers.single.delay, const Duration(minutes: 1));
    expect(dropped, isEmpty);
    await endPause();
    expect(attempted, ['A', 'B', 'C', 'A']);
    expect(delivered, ['B', 'C']);
    expect(dropped, ['A']);
    expect(store.snapshot(), isEmpty);
    expect(timers, hasLength(1));
    expect(d.pause, OutboxPause.none);
    expect(configurationReports(), hasLength(1));
    expect(rejectionReports().single['extra'], containsPair('count', 1));
  });

  test('T2 general_refusal_drops_nothing_even_with_recent_success', () async {
    await start(['before-1', 'before-2']);
    now = now.add(const Duration(seconds: 1));
    settings = const OfflineQueueSettings(enabled: false);
    for (final id in ['A', 'B', 'C']) {
      await store.append(entry(id), maxEntries: 500);
    }
    send = (_) async => throw http(403);
    settings = const OfflineQueueSettings();
    d.poke();
    await settle();
    for (var i = 0; i < 3; i++) {
      expect(dropped, isEmpty);
      await endPause();
    }
    expect(attempted.skip(2), ['A', 'B', 'C', 'A']);
    expect(timers.map((t) => t.delay), const [
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
    ]);
    expect(store.snapshot().map((e) => e.attempts), [0, 0, 0]);
    expect(configurationReports(), hasLength(1));
    send = (_) async {};
    await endPause();
    expect(delivered, ['before-1', 'before-2', 'A', 'B', 'C']);
    expect(dropped, isEmpty);
    expect(store.snapshot(), isEmpty);
  });

  test('T3 single_entry_waits_until_another_event_is_delivered', () async {
    send = (_) async => throw http(404);
    await start(['A']);
    await endPause();
    expect(dropped, isEmpty);
    expect(store.snapshot().single.id, 'A');
    await onlineSuccess('N');
    expect(attempted, ['A', 'A', 'A']);
    expect(dropped, ['A']);
    expect(d.pause, OutboxPause.none);
    expect(store.snapshot(), isEmpty);
    expect(timers.map((t) => t.delay), const [
      Duration(minutes: 1),
      Duration(minutes: 2),
    ]);
  });

  test('T4 only_event_success_is_evidence', () async {
    send = (_) async => throw http(403);
    await start(['A']);
    // The shared success hook receives /visit, /choose and connectivity.
    d.onRequestSucceeded();
    d.onRequestSucceeded();
    await settle();
    expect(d.pause, OutboxPause.configuration);
    await endPause();
    expect(dropped, isEmpty);
    expect(store.snapshot().single.id, 'A');
    expect(timers.last.delay, const Duration(minutes: 2));
  });

  test(
    'T7 flapping_server_delivers_B_C_E_and_drops_A_D_after_two_first_steps',
    () async {
      send = (e) async {
        if (['A', 'D'].contains(e.id)) throw http(403);
      };
      await start(['A', 'B', 'C', 'D', 'E']);
      await endPause();
      expect(dropped, isEmpty);
      expect(d.pause, OutboxPause.configuration);
      await endPause();
      expect(attempted, ['A', 'B', 'C', 'D', 'E', 'A', 'D']);
      expect(delivered, ['B', 'C', 'E']);
      expect(dropped, ['A', 'D']);
      expect(store.snapshot(), isEmpty);
      expect(timers.map((t) => t.delay), const [
        Duration(minutes: 1),
        Duration(minutes: 1),
      ]);
      expect(configurationReports(), hasLength(1));
      expect(rejectionReports().single['extra'], containsPair('count', 2));
      expect(d.pause, OutboxPause.none);
    },
  );

  test('T8 stale_evidence_does_not_convict', () async {
    send = (e) async {
      if (e.id == 'A') throw http(403);
    };
    await start(['A', 'B'], background: true);
    now = d.pauseUntil!;
    await d.flush(); // One background probe: B delivers, A is still marked.
    expect(delivered, ['B']);
    now = now.add(const Duration(minutes: 10, seconds: 1));
    await d.flush();
    expect(dropped, isEmpty);
    expect(d.pause, OutboxPause.configuration);
    expect(timers, isEmpty, reason: 'background has no timers');
    expect(d.pauseUntil!.difference(now), const Duration(minutes: 1));
  });

  test('T10 background_pass_probes_one_unmarked_entry', () async {
    send = (e) async {
      if (e.id == 'A') throw http(403);
    };
    await start(['A', 'B', 'C'], background: true);
    now = d.pauseUntil!;
    await d.flush();
    expect(attempted, ['A', 'B']);
    expect(delivered, ['B']);
    expect(store.snapshot().map((e) => e.id), ['A', 'C']);
    expect(dropped, isEmpty);
  });

  for (final prune in ['expiry', 'append overflow', 'prune overflow']) {
    test('mark_dies_with_its_entry_on_$prune', () async {
      send = (e) async {
        if (e.id == 'A') throw http(403);
      };
      await start(['A']);
      settings = OfflineQueueSettings(
        enabled: false,
        maxEntries: prune == 'expiry' ? 500 : 1,
      );
      if (prune == 'expiry') {
        now = now.add(const Duration(days: 8));
      } else if (prune == 'append overflow') {
        settings = const OfflineQueueSettings(maxEntries: 1);
        await d.reserve(entry('B'));
        settings = const OfflineQueueSettings(enabled: false);
      } else {
        await store.append(entry('B'), maxEntries: 500);
      }
      settings = OfflineQueueSettings(
        maxEntries: prune == 'prune overflow' ? 1 : 500,
      );
      await d.flush();
      expect(dropped, contains('A'));
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      // Reuse the id: a stale mark would put A behind the unmarked C.
      send = (_) async {};
      await d.discard('B');
      settings = const OfflineQueueSettings(enabled: false);
      await store.append(entry('A'), maxEntries: 500);
      await store.append(entry('C'), maxEntries: 500);
      settings = const OfflineQueueSettings();
      final before = attempted.length;
      await d.flush();
      expect(attempted.skip(before), ['A', 'C']);
    });
  }

  for (final failure in [403, 422]) {
    test(
      'conviction_and_rejection_share_delete_failure_path_$failure',
      () async {
        final prefs = _RefuseRemovalPrefs();
        store = OutboxStore(prefs: prefs);
        send = (e) async {
          if (e.id == 'A') throw http(failure);
        };
        if (failure == 422) prefs.refusedKey = entry('A').storageKey;
        await start(['A', 'B', 'C']);
        if (failure == 403) {
          prefs.refusedKey = entry('A').storageKey;
          await endPause();
        }
        expect(delivered, ['B', 'C']);
        expect(dropped, ['A']);
        expect(
          attempted.where((id) => id == 'A'),
          hasLength(failure == 403 ? 2 : 1),
        );
        expect(store.snapshot(), isEmpty);
        expect((await readDiskOutbox()).map((e) => e['id']), ['A']);
        final deletes = reports.where(
          (r) => (r['tags'] as Map)['section'] == 'OutboxStore.delete',
        );
        expect(deletes, hasLength(1));
        expect(
          deletes.single['extra'],
          containsPair('reason', 'HTTP $failure'),
        );
        prefs.refusedKey = null;
        await store.sync();
        expect(await readDiskOutbox(), isEmpty);
      },
    );
  }

  for (final status in [429]) {
    test('online_delivery_keeps_server_pause_$status', () async {
      send = (_) async => throw http(status, retryAfter: status == 429 ? '120' : null);
      await start(['A']);
      final pause = d.pause;
      final until = d.pauseUntil;
      final timer = timers.single;
      await onlineSuccess('N');
      expect(d.pause, pause);
      expect(d.pauseUntil, until);
      expect(timer.isActive, isTrue);
      expect(attempted, ['A']);
    });
  }

  for (final failure in [500, 501, 505, 519, 528, 529, 531, 599, 'local']) {
    test(
      'T11 poison_${failure}_retries_personally_and_keeps_good_events_moving',
      () async {
        send = (e) async {
          if (e.id == 'X') throw failure == 'local' ? StateError('local failure') : http(failure as int);
        };
        await start(['X', 'A', 'B', 'C']);
        expect(d.pause, OutboxPause.server);
        expect(store.snapshot().first.attempts, 1);
        expect(timers.single.delay, const Duration(seconds: 5));
        final reportsAfterFirstFailure = reports.length;
        await endPause();
        expect(attempted, ['X', 'A', 'B', 'C', 'X']);
        expect(delivered, ['A', 'B', 'C']);
        expect(store.snapshot().single.attempts, 2);
        expect(d.pause, OutboxPause.none);
        expect(dropped, isEmpty);
        expect(
          reports,
          hasLength(reportsAfterFirstFailure),
          reason: 'personal failures are quiet',
        );
        // First personal deadline: 5 s; the next is 15 s. No new success is
        // needed for a personal retry while the original evidence is fresh.
        now = now.add(const Duration(seconds: 4));
        d.poke();
        await settle();
        expect(store.snapshot().single.attempts, 2);
        now = now.add(const Duration(seconds: 1));
        d.poke();
        await settle();
        expect(store.snapshot().single.attempts, 3);
        expect(d.pause, OutboxPause.none);
        now = now.add(const Duration(seconds: 14));
        d.poke();
        await settle();
        expect(store.snapshot().single.attempts, 3);
        now = now.add(const Duration(seconds: 1));
        d.poke();
        await settle();
        expect(store.snapshot().single.attempts, 4);
        expect(d.pause, OutboxPause.none);
        expect(dropped, isEmpty);
      },
    );
  }

  test(
    'T12 general_503_retries_the_head_and_keeps_overload_pause_after_online_success',
    () async {
      await start(['before-1', 'before-2']);
      now = now.add(const Duration(seconds: 1));
      for (final id in ['A', 'B', 'C']) {
        await store.append(entry(id), maxEntries: 500);
      }
      send = (_) async => throw http(503);
      d.poke();
      await settle();
      final until = d.pauseUntil;
      await onlineSuccess('N');
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil, until);
      await endPause();
      await endPause();
      expect(attempted.skip(2), ['A', 'A', 'A']);
      expect(timers.map((t) => t.delay), const [
        Duration(seconds: 5),
        Duration(seconds: 15),
        Duration(seconds: 45),
      ]);
      expect(store.snapshot().map((e) => e.attempts), [3, 0, 0]);
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(dropped, isEmpty);
      expect(reports, isEmpty);
      send = (_) async {};
      await endPause();
      expect(delivered, ['before-1', 'before-2', 'A', 'B', 'C']);
    },
  );

  test(
    'T13 flapping_500_delivers_B_C_E_and_keeps_A_D_on_personal_timers',
    () async {
      send = (e) async {
        if (['A', 'D'].contains(e.id)) throw http(500);
      };
      await start(['A', 'B', 'C', 'D', 'E']);
      await endPause();
      await endPause();
      expect(attempted, ['A', 'B', 'C', 'D', 'E', 'A', 'D']);
      expect(delivered, ['B', 'C', 'E']);
      expect(dropped, isEmpty);
      expect(store.snapshot().map((e) => e.id), ['A', 'D']);
      expect(store.snapshot().map((e) => e.attempts), [2, 2]);
      expect(d.pause, OutboxPause.none);
      expect(timers.where((t) => t.pause == OutboxPause.server).map((t) => t.delay), const [
        Duration(seconds: 5),
        Duration(seconds: 5),
      ]);
      expect(reports, isEmpty);
    },
  );

  test(
    'T17 online_event_delivery_ends_server_pause_and_starts_personal_retry',
    () async {
      send = (_) async => throw http(500);
      await start(['A']);
      await onlineSuccess('N');
      expect(attempted, ['A', 'A']);
      expect(store.snapshot().single.attempts, 2);
      expect(d.pause, OutboxPause.none);
      expect(timers.first.isActive, isFalse);
      expect(reports, isEmpty);
    },
  );

  test('stale_evidence_ends_sticky_personal_mode', () async {
    send = (e) async {
      if (e.id == 'X') throw http(500);
    };
    await start(['X', 'A']);
    await endPause();
    expect(d.pause, OutboxPause.none);
    now = now.add(const Duration(minutes: 10, seconds: 1));
    d.poke();
    await settle();
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(store.snapshot().single.attempts, 3);
  });

  for (final first in [403, 500]) {
    test('sandwich_uses_current_kind_after_$first', () async {
      var status = first;
      send = (e) async {
        if (e.id == 'X') throw http(status);
      };
      await start(['X', 'A']);
      status = first == 403 ? 500 : 403;
      await endPause();
      expect(d.pause, OutboxPause.none);
      if (status == 403) {
        expect(dropped, ['X']);
        expect(store.snapshot(), isEmpty);
      } else {
        expect(dropped, isEmpty);
        expect(store.snapshot().single.attempts, 1);
      }
    });
  }

  test('non_event_completion_is_not_delivery_evidence', () async {
    await start([]);
    for (final modal in [true, false]) {
      await d.reserve(OutboxEntry(
        id: 'tracking', kind: OutboxKind.engagement, createdAt: now,
        body: {if (modal) 'modalImpression': true},
      ));
      await d.complete('tracking', sentAt: now);
      expect(d.lastEventDeliveredAt, isNull);
    }
  });

  for (final status in [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]) {
    test('overload_${status}_has_no_mark_and_online_event_does_not_end_its_pause', () async {
      send = (_) async => throw http(status);
      await start(['A']);
      final until = d.pauseUntil;
      await onlineSuccess('N');
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil, until);
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(store.snapshot().single.attempts, 1);
      await endPause();
      expect(timers.last.delay, const Duration(seconds: 15));
      expect(store.snapshot().single.attempts, 2);
      expect(dropped, isEmpty);
    });
  }

  test('T18 partial_503_keeps_backpressure_and_delivers_every_entry_in_age_order', () async {
    var requests = 0;
    send = (_) async { if ((++requests).isOdd) throw http(503); };
    await start(['A', 'B', 'C', 'D', 'E', 'F']);
    for (var i = 0; i < 6; i++) {
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      await endPause();
    }
    expect(attempted, ['A', 'A', 'B', 'B', 'C', 'C', 'D', 'D', 'E', 'E', 'F', 'F']);
    expect(delivered, ['A', 'B', 'C', 'D', 'E', 'F']);
    expect(timers.map((t) => t.delay), List.filled(6, const Duration(seconds: 5)));
    expect(dropped, isEmpty);
    expect(d.pause, OutboxPause.none);
  });

  test('T21 overload_during_a_longer_configuration_pause_keeps_its_timer_until_recovery', () async {
    send = (_) async => throw http(403);
    await start(['A']);
    final until = d.pauseUntil;
    final timer = timers.single;
    await d.reserve(entry('N'));
    await d.release('N', failure: http(503));
    expect(d.pause, OutboxPause.configuration);
    expect(d.pauseUntil, until);
    expect(timers, hasLength(1));
    await onlineSuccess('M');
    expect(d.pause, OutboxPause.configuration);
    expect(d.pauseUntil, until);
    expect(timer.isActive, isTrue);
    expect(attempted, ['A']);
    expect(d.refusalMarkCount, 1);
    send = (_) async {};
    await endPause();
    expect(delivered, ['N', 'A']);
    expect(store.snapshot(), isEmpty);
    expect(dropped, isEmpty);
    expect(d.pause, OutboxPause.none);
  });

  test('T21 online_success_does_not_reset_a_configuration_ladder_marked_as_overload', () async {
    send = (_) async => throw http(403);
    await start(['A']);
    final until = d.pauseUntil;
    await d.reserve(entry('N'));
    await d.release('N', failure: http(503));
    await onlineSuccess('M');
    expect(d.pause, OutboxPause.configuration);
    expect(d.pauseUntil, until);
    expect(attempted, ['A']);
    settings = const OfflineQueueSettings(enabled: false);
    await endPause(); // Stop the timer without allowing a queued success to reset the ladder.
    settings = const OfflineQueueSettings();
    await d.reserve(entry('P'));
    await d.release('P', failure: http(403));
    expect(timers.last.delay, const Duration(minutes: 2));
    expect(d.pause, OutboxPause.configuration);
    expect(dropped, isEmpty);
  });

  test('T21 queued_event_success_also_keeps_the_overload_configuration_ladder', () async {
    await start([]);
    final onWire = Completer<void>();
    send = (_) async => onWire.future;
    await d.enqueue(entry('M'));
    await settle();
    expect(attempted, ['M']);
    await d.reserve(entry('A'));
    await d.release('A', failure: http(403));
    final until = d.pauseUntil;
    await d.reserve(entry('N'));
    await d.release('N', failure: http(503));
    onWire.complete();
    await settle();
    expect(delivered, ['M']);
    expect(d.pause, OutboxPause.configuration);
    expect(d.pauseUntil, until);
    settings = const OfflineQueueSettings(enabled: false);
    await endPause();
    settings = const OfflineQueueSettings();
    await d.reserve(entry('P'));
    await d.release('P', failure: http(403));
    expect(timers.last.delay, const Duration(minutes: 2));
  });

  test('T20 online_overload_flips_per_event_pause_without_changing_its_end', () async {
    send = (e) async { if (e.id == 'A') throw http(500); };
    await start(['A']);
    final until = d.pauseUntil;
    await d.reserve(entry('N'));
    await d.release('N', failure: http(503));
    expect(d.pauseUntil, until);
    expect(timers, hasLength(1));
    expect(d.refusalMarkCount, 1);
    await onlineSuccess('good');
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil, until);
    expect(attempted, ['A']);
    send = (_) async {};
    await endPause();
    expect(delivered, ['N', 'A']);
    expect(d.pause, OutboxPause.none);
    send = (_) async => throw http(503);
    await d.enqueue(entry('next'));
    await settle();
    expect(timers.last.delay, const Duration(seconds: 5), reason: 'queued delivery resets the ladder');
  });

  test('D31 overload_clears_retry_time_but_preserves_personal_step_and_history', () async {
    var status = 500;
    send = (e) async { if (e.id == 'X') throw http(status); };
    await start(['X', 'A']);
    await endPause();
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(seconds: 5));
    status = 503;
    now = d.personalRetryTimes['X']!;
    d.poke();
    await settle();
    expect(d.pause, OutboxPause.server);
    expect(d.refusalMarkCount, 1);
    expect(d.personalRetryTimes, isEmpty);
    status = 500;
    await endPause();
    expect(d.pause, OutboxPause.none);
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(seconds: 15));
    expect(store.snapshot().single.attempts, 4);
    expect(dropped, isEmpty);
  });

  test('D32 configuration_refusal_ends_sticky_mode_and_keeps_the_personal_step', () async {
    var status = 500;
    send = (e) async { if (e.id == 'X') throw http(status); };
    await start(['X', 'A']);
    await endPause();
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(seconds: 5));
    status = 403;
    await d.flush();
    expect(d.pause, OutboxPause.configuration);
    expect(d.personalRetryTimes, isEmpty);
    expect(dropped, isEmpty);
    status = 500;
    await endPause();
    expect(d.pause, OutboxPause.server, reason: '500 needs evidence after the latest configuration refusal');
    expect(d.personalRetryTimes, isEmpty);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    await onlineSuccess('N');
    expect(d.pause, OutboxPause.none);
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(seconds: 15));
    expect(store.snapshot().single.attempts, 4);
    expect(dropped, isEmpty);
  });

  for (final failure in [403, 500]) {
    test('T5 configuration_change_resets_marks_evidence_and_personal_state_$failure', () async {
      send = (e) async { if (e.id == 'A') throw http(failure); };
      await start(['A', 'B'], background: true);
      now = d.pauseUntil!;
      await d.flush(); // B succeeds; A remains for a separate background pass.
      expect(d.lastEventDeliveredAt, isNotNull);
      if (failure == 500) {
        await d.flush();
        expect(d.personalRetryTimes.keys, ['A']);
      }
      settings = const OfflineQueueSettings(enabled: false);
      d.onConfigurationChanged();
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.lastEventDeliveredAt, isNull);
      settings = const OfflineQueueSettings();
      await d.flush();
      expect(dropped, isEmpty);
      expect(d.pause, failure == 403 ? OutboxPause.configuration : OutboxPause.server);
      expect(d.pauseUntil!.difference(now), failure == 403 ? const Duration(minutes: 1) : const Duration(seconds: 5));
      expect(d.refusalMarkCount, 1);
    });

    test('T5 clear_resets_marks_evidence_and_personal_state_$failure', () async {
      send = (e) async { if (e.id == 'A') throw http(failure); };
      await start(['A', 'B'], background: true);
      now = d.pauseUntil!;
      await d.flush();
      if (failure == 500) await d.flush();
      expect(d.lastEventDeliveredAt, isNotNull);
      await d.clear();
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.lastEventDeliveredAt, isNull);
      expect(await readDiskOutbox(), isEmpty);
      await d.enqueue(entry('A'));
      await settle();
      expect(dropped, isEmpty);
      expect(d.pause, failure == 403 ? OutboxPause.configuration : OutboxPause.server);
      expect(d.pauseUntil!.difference(now), failure == 403 ? const Duration(minutes: 1) : const Duration(seconds: 5));
    });
  }

  for (final success in [false, true]) {
    test('T9 stale_generation_${success ? 'success' : 'refusal'}_supplies_no_state', () async {
      final onWire = Completer<void>();
      send = (_) async {
        await onWire.future;
        if (!success) throw http(403);
      };
      await start(['A']);
      expect(attempted, ['A']);
      settings = const OfflineQueueSettings(enabled: false);
      d.onConfigurationChanged();
      onWire.complete();
      await settle();
      expect(d.pause, OutboxPause.none);
      expect(d.refusalMarkCount, 0);
      expect(d.lastEventDeliveredAt, isNull);
      expect(reports, isEmpty);
    });

    test('clear_during_probe_flight_ignores_${success ? 'success' : 'refusal'}', () async {
      final probe = Completer<void>();
      send = (e) async {
        if (e.id == 'A') throw http(403);
        await probe.future;
        if (!success) throw http(403);
      };
      await start(['A', 'B']);
      now = d.pauseUntil!;
      timers.lastWhere((t) => t.isActive).fire();
      await settle();
      expect(attempted, ['A', 'B']);
      await d.clear();
      probe.complete();
      await settle();
      expect(d.pause, OutboxPause.none);
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.lastEventDeliveredAt, isNull);
      expect(store.snapshot(), isEmpty);
      expect(await readDiskOutbox(), isEmpty);
      expect(configurationReports(), hasLength(1));
      expect(rejectionReports(), isEmpty);
    });
  }

  for (final failure in [500, 'local']) {
    test('T9 stale_${failure}_still_counts_pauses_and_reports_without_a_mark', () async {
      final onWire = Completer<void>();
      send = (_) async {
        await onWire.future;
        throw failure == 'local' ? StateError('stale local failure') : http(failure as int);
      };
      await start(['A']);
      settings = const OfflineQueueSettings(enabled: false);
      d.onConfigurationChanged();
      onWire.complete();
      await settle();
      expect(store.snapshot().single.attempts, 1);
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.lastEventDeliveredAt, isNull);
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'local_error'),
          hasLength(failure == 'local' ? 1 : 0));
    });

    test('T9 stale_online_${failure}_still_counts_pauses_and_reports_without_a_mark', () async {
      await start([]);
      await d.reserve(entry('A'));
      final generation = d.configurationGeneration;
      settings = const OfflineQueueSettings(enabled: false);
      d.onConfigurationChanged();
      await d.release('A', failure: failure == 'local' ? StateError('stale online local failure') : http(failure as int),
          configurationGeneration: generation);
      await settle();
      expect(store.snapshot().single.attempts, 1);
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.lastEventDeliveredAt, isNull);
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'local_error'),
          hasLength(failure == 'local' ? 1 : 0));
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'server_error'),
          hasLength(failure == 500 ? 1 : 0));
    });
  }

  test('T9 stale_online_refusal_and_delivery_supply_no_state', () async {
    await start([]);
    final configuration = d.configurationGeneration;
    await d.reserve(entry('A'));
    d.onConfigurationChanged();
    await d.release('A', failure: http(403), configurationGeneration: configuration);
    settings = const OfflineQueueSettings(enabled: false);
    await settle();
    expect(d.pause, OutboxPause.none);
    expect(d.refusalMarkCount, 0);
    await d.complete(null, sentAt: now, epoch: d.epoch, configurationGeneration: configuration);
    expect(d.lastEventDeliveredAt, isNull);
    final epoch = d.epoch;
    await d.clear();
    await d.complete(null, sentAt: now, epoch: epoch, configurationGeneration: d.configurationGeneration);
    expect(d.lastEventDeliveredAt, isNull);
  });

  test('T14 flush_ignores_a_30_minute_personal_timer_and_preserves_its_steps', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    for (var i = 0; i < 6; i++) {
      await d.flush();
    }
    expect(store.snapshot().single.attempts, 8);
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(minutes: 30));
    final before = attempted.length;
    send = (_) async {};
    await d.flush();
    expect(attempted.length, before + 1);
    expect(delivered, ['A', 'X']);
    expect(store.snapshot(), isEmpty);
    expect(d.refusalMarkCount, 0);
  });

  test('T14 retry_after_still_blocks_flush_of_a_personal_entry', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    await d.reserve(entry('R'));
    await d.release('R', failure: http(429, retryAfter: '120'));
    final before = attempted.length;
    final until = d.pauseUntil;
    await d.flush();
    expect(attempted.length, before);
    expect(d.pause, OutboxPause.retryAfter);
    expect(d.pauseUntil, until);
    expect(d.personalRetryTimes.keys, ['X']);
  });

  test('T15 restart_forgets_personal_state_but_keeps_attempts', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    expect(store.snapshot().single.attempts, 2);
    expect(d.personalRetryTimes.keys, ['X']);
    final firstFailure = store.snapshot().single.firstServerErrorAt;
    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    store = OutboxStore(prefs: Prefs.forTesting());
    await start([]);
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(store.snapshot().single.attempts, 3);
    expect(store.snapshot().single.firstServerErrorAt, firstFailure);
    expect(d.personalRetryTimes, isEmpty);
    expect(d.lastEventDeliveredAt, isNull);
    expect(dropped, isEmpty);
  });

  test('T16 lone_poison_wakes_at_its_own_deadline', () async {
    send = (_) async => throw http(500);
    await start(['X']);
    await onlineSuccess('N');
    expect(store.snapshot().single.attempts, 2);
    final wake = timers.last;
    expect(wake.pause, OutboxPause.none);
    expect(wake.isActive, isTrue);
    expect(wake.delay, const Duration(seconds: 5));
    now = d.personalRetryTimes['X']!;
    wake.fire();
    await settle();
    expect(attempted, ['X', 'X', 'X']);
    expect(store.snapshot().single.attempts, 3);
    expect(d.pause, OutboxPause.none);
    expect(timers.last.delay, const Duration(seconds: 15));
    expect(timers.last.isActive, isTrue);
    expect(dropped, isEmpty);
  });

  test('D39 flush_bypass_ends_when_an_unmarked_failure_stops_the_pass', () async {
    send = (e) async {
      if (e.id == 'X') throw http(500);
    };
    await start(['X', 'A']);
    await endPause();
    await d.flush();
    await d.flush();
    final retryAt = d.personalRetryTimes['X'];
    expect(retryAt!.difference(now), const Duration(seconds: 45));
    final attempts = attempted.where((id) => id == 'X').length;
    await store.append(entry('B'), maxEntries: 500);
    var refuseB = true;
    send = (e) async {
      if (e.id == 'B' && refuseB) throw http(503);
      if (e.id == 'X') throw http(500);
    };
    await d.flush();
    expect(d.pause, OutboxPause.server);
    expect(attempted.last, 'B');
    refuseB = false;
    await endPause();
    expect(delivered, ['A', 'B']);
    expect(attempted.where((id) => id == 'X'), hasLength(attempts));
    expect(d.personalRetryTimes['X'], retryAt);
    expect(d.pause, OutboxPause.none);
  });

  test('T16 background_cancels_personal_wake_and_sends_once_when_due', () async {
    send = (_) async => throw http(500);
    await start(['X']);
    await onlineSuccess('N');
    expect(timers.last.isActive, isTrue);
    d.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(timers.last.isActive, isFalse);
    final before = timers.length;
    now = d.personalRetryTimes['X']!;
    d.poke();
    await settle();
    expect(attempted, ['X', 'X', 'X']);
    expect(timers, hasLength(before));
    expect(d.personalRetryTimes['X']!.difference(now), const Duration(seconds: 15));
    d.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();
    expect(attempted, ['X', 'X', 'X']);
    expect(timers.last.isActive, isTrue);
    expect(timers.last.pause, OutboxPause.none);
    expect(timers.last.delay, const Duration(seconds: 15));
  });

  for (final action in ['clear', 'configuration', 'delivery', 'expiry', 'overflow']) {
    test('personal_wake_is_cancelled_after_$action', () async {
      send = (_) async => throw http(500);
      await start(['X']);
      await onlineSuccess('N');
      final wake = timers.last;
      expect(wake.isActive, isTrue);
      if (action == 'clear') {
        await d.clear();
      } else if (action == 'configuration') {
        settings = const OfflineQueueSettings(enabled: false);
        d.onConfigurationChanged();
      } else if (action == 'delivery') {
        send = (_) async {};
        await d.flush();
      } else if (action == 'expiry') {
        now = now.add(const Duration(days: 8));
        d.poke();
        await settle();
      } else {
        settings = const OfflineQueueSettings(maxEntries: 1);
        await d.reserve(entry('R'));
        await d.discard('R');
        d.poke();
        await settle();
      }
      expect(wake.isActive, isFalse);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.refusalMarkCount, 0);
      expect(timers.where((t) => t.isActive), isEmpty);
    });
  }

  test('personal_wake_uses_the_earliest_deadline', () async {
    send = (e) async { if (['A', 'D'].contains(e.id)) throw http(500); };
    await start(['A', 'B', 'C', 'D', 'E']);
    await endPause();
    await endPause();
    final wake = timers.last;
    expect(wake.pause, OutboxPause.none);
    expect(wake.isActive, isTrue);
    expect(now.add(wake.delay), d.personalRetryTimes['A']);
    expect(d.personalRetryTimes['A']!.isBefore(d.personalRetryTimes['D']!), isTrue);
    await d.discard('A');
    d.poke();
    await settle();
    expect(wake.isActive, isFalse);
    expect(now.add(timers.last.delay), d.personalRetryTimes['D']);
  });

  test('review_6_marked_failure_does_not_hide_the_next_unmarked_general_failure', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    final gate = Completer<void>();
    send = (e) async {
      if (e.id == 'X') await gate.future;
      throw http(500);
    };
    now = d.personalRetryTimes['X']!;
    timers.last.fire();
    await settle();
    expect(attempted.last, 'X');
    await d.enqueue(entry('Y'));
    gate.complete();
    await settle();
    expect(attempted.take(3), ['X', 'A', 'X']);
    expect(attempted.skip(3), ['X', 'Y']);
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(d.personalRetryTimes.keys, ['X']);
    expect(store.snapshot().map((e) => e.attempts), [3, 1]);
    expect(dropped, isEmpty);
    expect(reports, isEmpty);
    expect(timers.where((t) => t.isActive).single.pause, OutboxPause.server);
  });

  test('review_7_retry_after_supersedes_personal_timer_then_rearms_it', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    final personalWake = timers.last;
    expect(personalWake.pause, OutboxPause.none);
    await d.reserve(entry('R'));
    await d.release('R', failure: http(429, retryAfter: '120'));
    expect(personalWake.isActive, isFalse);
    expect(timers.where((t) => t.isActive).single.pause, OutboxPause.retryAfter);
    now = d.personalRetryTimes['X']!;
    d.poke();
    await settle();
    expect(attempted, ['X', 'A', 'X']);
    await endPause();
    expect(attempted, ['X', 'A', 'X', 'R', 'X']);
    expect(d.pause, OutboxPause.none);
    expect(timers.where((t) => t.isActive).single.pause, OutboxPause.none);
    expect(timers.last.delay, const Duration(seconds: 15));
    expect(dropped, isEmpty);
  });

  test('T11 review_8_personal_retry_budget_drop_uses_the_existing_summary_and_delete_path', () async {
    final prefs = _RefuseRemovalPrefs();
    store = OutboxStore(prefs: prefs);
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A']);
    await endPause();
    for (var i = 0; i < 7; i++) {
      await d.flush();
    }
    expect(store.snapshot().single.attempts, 9);
    expect(dropped, isEmpty, reason: 'attempt count alone never spends the budget');
    final firstFailure = store.snapshot().single.firstServerErrorAt!;
    prefs.refusedKey = entry('X').storageKey;
    now = firstFailure.add(const Duration(hours: 24));
    await onlineSuccess('N'); // Fresh evidence after X's latest failure.
    expect(attempted.where((id) => id == 'X'), hasLength(10));
    expect(delivered, ['A']);
    expect(dropped, ['X']);
    expect(d.pause, OutboxPause.none);
    expect(store.snapshot(), isEmpty);
    expect(d.refusalMarkCount, 0);
    expect(d.personalRetryTimes, isEmpty);
    expect(timers.where((t) => t.isActive), isEmpty);
    final budget = reports.where((r) => (r['extra'] as Map?)?['reason'] == 'retry budget' &&
      (r['tags'] as Map)['section'] == 'OutboxDispatcher');
    expect(budget.single['extra'], containsPair('count', 1));
    expect(reports.where((r) => (r['tags'] as Map)['section'] == 'OutboxStore.delete'), hasLength(1));
    expect((await readDiskOutbox()).map((e) => e['id']), ['X']);
    prefs.refusedKey = null;
    await store.sync();
    expect(await readDiskOutbox(), isEmpty);
  });

  test('online_local_failure_keeps_the_event_and_counts_its_first_attempt', () async {
    await start([]);
    await d.reserve(entry('L'));
    await d.release('L', failure: StateError('local failure'));
    await settle();
    expect(d.pause, OutboxPause.server);
    expect(store.snapshot().single.attempts, 1);
    expect(d.refusalMarkCount, 1);
    expect(dropped, isEmpty);
    expect(attempted, isEmpty);
  });

  for (final stale in [false, true]) {
    test('online_500_after_eviction_still_pauses_and_reports_${stale ? 'stale' : 'current'}', () async {
      await start([]);
      settings = const OfflineQueueSettings(maxEntries: 1);
      await d.reserve(entry('A'));
      final generation = d.configurationGeneration;
      await d.reserve(entry('B'));
      expect(store.snapshot().single.id, 'B');
      if (stale) d.onConfigurationChanged();
      await d.release('A', failure: http(500), configurationGeneration: generation);
      await settle();
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
      expect(d.refusalMarkCount, 0);
      expect(store.snapshot().single.id, 'B');
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'server_error'), hasLength(1));
      expect(attempted, isEmpty);
    });
  }

  test('online_event_success_after_eviction_records_evidence_and_ends_configuration_pause', () async {
    send = (_) async => throw http(403);
    await start(['X']);
    settings = const OfflineQueueSettings(maxEntries: 1);
    await d.reserve(entry('A'));
    await d.reserve(entry('B'));
    expect(store.snapshot().single.id, 'B');
    now = now.add(const Duration(seconds: 1));
    await d.complete('A', sentAt: now);
    await settle();
    expect(d.lastEventDeliveredAt, now);
    expect(d.pause, OutboxPause.none);
    expect(store.snapshot().single.id, 'B');
    expect(d.refusalMarkCount, 0);
  });

  test('online_wrimp_success_after_eviction_never_records_event_evidence', () async {
    await start([]);
    settings = const OfflineQueueSettings(maxEntries: 1);
    final onWire = Completer<void>();
    send = (_) async => onWire.future;
    final modal = OutboxEntry(id: 'M', kind: OutboxKind.engagement, createdAt: now,
        body: {'modalImpression': true});
    final delivery = d.deliverModal(modal);
    await settle();
    await d.reserve(OutboxEntry(id: 'other-modal', kind: OutboxKind.engagement, createdAt: now,
        body: {'modalImpression': true}));
    expect(store.snapshot().single.id, 'other-modal');
    onWire.complete();
    expect(await delivery, isTrue);
    await settle();
    expect(d.lastEventDeliveredAt, isNull);
  });

  for (final failure in [403, 500, 'local']) {
    test('legacy_engagement_${failure}_uses_shared_pauses_without_marks_or_personal_retries', () async {
      await start(['proof']);
      send = (_) async => throw failure == 'local' ? StateError('legacy local failure') : http(failure as int);
      await store.append(OutboxEntry(id: 'legacy', kind: OutboxKind.engagement, createdAt: now,
          url: 'http://127.0.0.1/engagement', body: const {'id': 'legacy'}), maxEntries: 500);
      d.poke();
      await settle();
      expect(d.pause, failure == 403 ? OutboxPause.configuration : OutboxPause.server);
      expect(d.refusalMarkCount, 0);
      await onlineSuccess('N');
      expect(store.snapshot().single.id, 'legacy');
      expect(store.snapshot().single.attempts, failure == 403 ? 0 : 2);
      expect(d.pause, failure == 403 ? OutboxPause.configuration : OutboxPause.server);
      expect(d.personalRetryTimes, isEmpty);
      expect(d.refusalMarkCount, 0);
      expect(dropped, isEmpty);
      expect(attempted, ['proof', 'legacy', 'legacy']);
    });
  }

  test('queued_legacy_engagement_success_resets_ladders_and_incidents_without_event_evidence', () async {
    await start([]);
    await d.reserve(entry('A'));
    await d.release('A', failure: http(500));
    await d.discard('A');
    await store.append(OutboxEntry(id: 'legacy', kind: OutboxKind.engagement, createdAt: now,
        url: 'http://127.0.0.1/engagement', body: const {'id': 'legacy'}), maxEntries: 500);
    await d.flush();
    expect(delivered, ['legacy']);
    expect(d.lastEventDeliveredAt, isNull);
    expect(d.backoffLevel, 0);
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    await d.reserve(entry('B'));
    await d.release('B', failure: http(500));
    await settle();
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'server_error'), hasLength(2));
  });

  for (final kind in [OutboxKind.event, OutboxKind.engagement]) {
    test('queued_stale_${kind.name}_success_keeps_ladders_and_incidents', () async {
      await start([]);
      await d.reserve(entry('A'));
      await d.release('A', failure: http(500));
      await d.discard('A');
      final onWire = Completer<void>();
      send = (_) async => onWire.future;
      await store.append(OutboxEntry(id: 'stale', kind: kind, createdAt: now,
          body: const {'id': 'stale'}, url: 'http://127.0.0.1/engagement'), maxEntries: 500);
      final flushed = d.flush();
      await settle();
      expect(attempted, ['stale']);
      d.onConfigurationChanged();
      onWire.complete();
      await flushed;
      await settle();
      expect(d.lastEventDeliveredAt, isNull);
      expect(d.backoffLevel, 1);
      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      await d.reserve(entry('B'));
      await d.release('B', failure: http(500));
      await settle();
      expect(d.pauseUntil!.difference(now), const Duration(seconds: 15));
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'server_error'), hasLength(1));
    });
  }

  for (final failure in [500, 'local']) {
    test('a_personal_${failure}_becoming_stale_during_its_budget_write_uses_the_shared_pause', () async {
      final held = _HoldReplaceStore()..hold = false;
      store = held;
      send = (e) async {
        if (e.id == 'X') throw failure == 'local' ? StateError('local failure') : http(failure as int);
      };
      await start(['X', 'A']);
      await endPause();
      expect(store.snapshot().single.attempts, 2);
      expect(d.personalRetryTimes.keys, ['X']);
      reports.clear();
      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      held.hold = true;
      now = d.personalRetryTimes['X']!;
      timers.last.fire();
      await settle();
      settings = const OfflineQueueSettings(enabled: false);
      d.onConfigurationChanged();
      held.write.complete();
      await settle();
      expect(store.snapshot().single.attempts, 3);
      expect(d.pause, OutboxPause.server);
      expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
      expect(d.refusalMarkCount, 0);
      expect(d.personalRetryTimes, isEmpty);
      expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'local_error'),
          hasLength(failure == 'local' ? 1 : 0));
    });
  }

  test('a_personal_local_failure_reports_when_it_spends_the_retry_budget', () async {
    send = (e) async { if (e.id == 'X') throw StateError('local failure'); };
    await start(['X', 'A']);
    await endPause();
    expect(d.personalRetryTimes.keys, ['X']);
    expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'local_error'), hasLength(1),
        reason: 'the first local failure reports; the personal retry stays quiet');
    final current = store.snapshot().single;
    await store.replace(current.copyWith(attempts: 9));
    now = current.firstServerErrorAt!.add(const Duration(hours: 24));
    reports.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    await onlineSuccess('N');
    expect(dropped, ['X']);
    expect(store.snapshot(), isEmpty);
    expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'local_error'), hasLength(1));
    expect(reports.where((r) => (r['extra'] as Map?)?['reason'] == 'retry budget'), hasLength(1));
  });

  test('an_online_server_failure_keeps_its_pause_when_the_budget_write_fails', () async {
    final prefs = _FailNextWritePrefs();
    store = OutboxStore(prefs: prefs);
    await start([]);
    await d.reserve(entry('A'));
    prefs.failNext = true;
    await d.release('A', failure: http(500));
    await settle();
    expect(attempted, isEmpty, reason: 'a failed bookkeeping write cannot cause an immediate retry');
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(store.snapshot().single.attempts, 1);
  });

  test('a_peer_removal_forgets_the_mark_and_cancels_its_personal_wake', () async {
    send = (e) async { if (e.id == 'X') throw http(500); };
    await start(['X', 'A'], peers: true);
    await endPause();
    expect(d.refusalMarkCount, 1);
    expect(timers.last.isActive, isTrue);
    final otherEngine = OutboxStore(prefs: Prefs.forTesting());
    await otherEngine.removeById('X');
    await d.flush();
    expect(attempted, ['X', 'A', 'X']);
    expect(d.refusalMarkCount, 0);
    expect(d.personalRetryTimes, isEmpty);
    expect(timers.where((t) => t.isActive), isEmpty);
  });

  test('a_configuration_change_during_the_budget_write_keeps_the_server_pause_without_a_mark', () async {
    final held = _HoldReplaceStore();
    store = held;
    send = (_) async => throw http(500);
    await start(['A']);
    expect(d.refusalMarkCount, 1);
    settings = const OfflineQueueSettings(enabled: false);
    d.onConfigurationChanged();
    held.write.complete();
    await settle();
    expect(d.refusalMarkCount, 0);
    expect(d.lastEventDeliveredAt, isNull);
    expect(store.snapshot().single.attempts, 1);
    expect(d.pause, OutboxPause.server);
    expect(d.pauseUntil!.difference(now), const Duration(seconds: 5));
    expect(timers.where((t) => t.isActive).single.pause, OutboxPause.server);
  });

  test(
    'online_retry_of_marked_entry_is_convicted_without_another_pause',
    () async {
      send = (_) async => throw http(403);
      await start(['A']);
      settings = const OfflineQueueSettings(enabled: false);
      // A successful online event after A's latest refusal supplies evidence.
      await d.reserve(entry('N')); // Disabled: the wire suite covers this path.
      settings = const OfflineQueueSettings();
      await d.reserve(entry('N'));
      await d.reserve(
        entry('A'),
      ); // Keep A owned by the online path during N's completion.
      now = now.add(const Duration(seconds: 1));
      await d.complete('N', sentAt: now);
      await settle();
      await d.release('A', failure: http(403));
      await settle();
      expect(dropped, ['A']);
      expect(store.snapshot(), isEmpty);
      expect(d.pause, OutboxPause.none);
      expect(timers, hasLength(1));
      expect(rejectionReports().single['extra'], containsPair('count', 1));
    },
  );
}
