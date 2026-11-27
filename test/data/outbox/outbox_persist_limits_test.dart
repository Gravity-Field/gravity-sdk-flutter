import 'dart:async';
import 'dart:convert';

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

import '../../support/outbox_disk.dart';

/// A timer that never fires: these tests never wait for the drain.
class _InertTimer implements Timer {
  @override
  bool get isActive => true;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

/// Storage that refuses every entry write.
class _RefusingPrefs extends Prefs {
  _RefusingPrefs() : super.forTesting();

  @override
  Future<void> writeOutboxEntry(String key, String json) async => throw StateError('disk full');
}

/// Rows 12 and 20 on the dispatcher: an oversized body never reaches the
/// disk, and a refused write is one error per launch.
void main() {
  final t0 = DateTime.utc(2026, 11, 20, 12);
  late OutboxStore store;
  final reports = <({String section, Map<String, dynamic> payload})>[];

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late bool originalLifecycleObserverEnabled;
  late bool originalDisableNetwork;

  OutboxDispatcher dispatcher() => OutboxDispatcher(
    store: store,
    sender: (_) async {},
    settings: () => const OfflineQueueSettings(),
  );

  /// An event entry whose `jsonEncode(body)` is `{"p":"<padding>"}`, eight
  /// bytes around the padding.
  OutboxEntry entry(String id, String padding) =>
      OutboxEntry(id: id, kind: OutboxKind.event, createdAt: t0, body: {'p': padding});

  int bodyBytes(OutboxEntry e) => utf8.encode(jsonEncode(e.body)).length;

  Iterable<({String section, Map<String, dynamic> payload})> persistReports() =>
      reports.where((r) => r.section == 'OutboxDispatcher.persist');

  setUp(() async {
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalLifecycleObserverEnabled = OutboxDispatcher.lifecycleObserverEnabled;
    originalDisableNetwork = ErrorReporter.disableNetworkForTests;

    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    store = OutboxStore(prefs: Prefs.forTesting());
    Clock.now = () => t0;
    OutboxDispatcher.timerFactory = (_, _) => _InertTimer();
    OutboxDispatcher.lifecycleObserverEnabled = false;

    reports.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.instance.resetRateLimitForTests();
    ErrorReporter.observer = (section, payload) => reports.add((section: section, payload: payload));
    // A known uid: the report reaches the observer synchronously instead of
    // after an identity lookup.
    await SessionManager.instance.restoreUserId('persist-limits-user');
  });

  tearDown(() {
    ErrorReporter.observer = null;
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycleObserverEnabled;
    ErrorReporter.disableNetworkForTests = originalDisableNetwork;
  });

  test('the limit is 64 KB', () {
    expect(OutboxDispatcher.maxPersistedBodyBytes, 65536);
  });

  test('row 12: a body of exactly 64 KB is persisted', () async {
    final e = entry('exact', 'x' * (65536 - 8));
    expect(bodyBytes(e), 65536);
    final d = dispatcher();
    await d.start();

    expect(await d.reserve(e), isTrue);
    expect((await readDiskOutbox()).single['id'], 'exact');
    expect(persistReports(), isEmpty);
  });

  test('row 12: a body over 64 KB is not persisted', () async {
    final e = entry('over', 'x' * (65537 - 8));
    expect(bodyBytes(e), 65537);
    final d = dispatcher();
    await d.start();

    expect(await d.reserve(e), isFalse);
    expect(await d.enqueue(entry('over-2', 'x' * (65537 - 8))), isFalse);
    expect(await readDiskOutbox(), isEmpty);
    expect(await d.pendingCount, 0);
  });

  test('a Cyrillic body over 64 KB in UTF-8 bytes is not persisted', () async {
    // 32 769 characters of two bytes each: well under 65 536 characters,
    // over 65 536 bytes.
    final e = entry('cyrillic', 'я' * 32769);
    expect(jsonEncode(e.body).length, lessThan(65536));
    expect(bodyBytes(e), 65546);
    final d = dispatcher();
    await d.start();

    expect(await d.reserve(e), isFalse);
    expect(await readDiskOutbox(), isEmpty);
    final report = persistReports().single.payload;
    expect((report['extra'] as Map)['bytes'], 65546);
  });

  test('row 12: one warning per launch for oversized bodies', () async {
    final d = dispatcher();
    await d.start();

    expect(await d.reserve(entry('a', 'x' * 70000)), isFalse);
    expect(await d.enqueue(entry('b', 'y' * 80000)), isFalse);

    final report = persistReports().single.payload;
    expect(report['message'], 'Outbox entry too large to persist');
    expect(report['level'], 'warning');
    expect(report['extra'], {'bytes': 70008});
  });

  Iterable<({String section, Map<String, dynamic> payload})> storageReports() =>
      reports.where((r) => r.section == 'OutboxStore.write');

  test('row 20: a refused write is one error per launch whatever the step', () async {
    store = OutboxStore(prefs: _RefusingPrefs());
    final d = dispatcher();
    await d.start();

    expect(await d.reserve(entry('a', 'a')), isFalse);
    expect(await d.enqueue(entry('b', 'b')), isFalse);
    expect(await d.reserve(entry('c', 'c')), isFalse);

    final report = storageReports().single.payload;
    expect(report['level'], 'error');
    expect(report['extra'], {'phase': 'reserve', 'description': 'Bad state: disk full'});
    expect(storageReports(), hasLength(1));
  });

  test('row 20: a refused enqueue names its step', () async {
    store = OutboxStore(prefs: _RefusingPrefs());
    final d = dispatcher();
    await d.start();

    expect(await d.enqueue(entry('a', 'a')), isFalse);

    final report = storageReports().single.payload;
    expect(report['level'], 'error');
    expect(report['extra'], {'phase': 'enqueue', 'description': 'Bad state: disk full'});
  });
}
