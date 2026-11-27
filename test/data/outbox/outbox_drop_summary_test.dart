import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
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

class _LongError implements Exception {
  @override
  String toString() => 'failed at https://example.com/path?token=SECRET_QUERY ${'x' * 10000}';
}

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
}

void main() {
  final t0 = DateTime.utc(2026, 8, 28, 11);
  late OutboxStore store;
  late List<Map<String, dynamic>> sent; // error reports
  late List<String> delivered;
  late List<Object> failures;
  late List<String> droppedIds;
  var settings = const OfflineQueueSettings();

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late double Function() originalJitter;
  late bool originalLifecycleObserverEnabled;
  late bool originalDisableNetwork;

  OutboxEntry entry(String id, {OutboxKind kind = OutboxKind.event, DateTime? createdAt}) =>
      OutboxEntry(id: id, kind: kind, createdAt: createdAt ?? t0, body: {'id': id});

  DioException badResponse(int status, {String path = '/event'}) {
    final options = RequestOptions(path: 'http://127.0.0.1$path', method: 'POST');
    return DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response(requestOptions: options, statusCode: status),
    );
  }

  OutboxDispatcher dispatcher() => OutboxDispatcher(
    store: store,
    sender: (e) async {
      if (failures.isNotEmpty) throw failures.removeAt(0);
      delivered.add(e.id);
    },
    settings: () => settings,
    onDropped: (e) => droppedIds.add(e.id),
  );

  List<Map<String, dynamic>> drops() =>
      sent.where((p) => p['message'].toString().startsWith('Outbox dropped')).toList();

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
    await SessionManager.instance.restoreUserId('drop-summary-user');
    store = OutboxStore(prefs: Prefs.forTesting());
    sent = [];
    delivered = [];
    failures = [];
    droppedIds = [];
    settings = const OfflineQueueSettings();
    ErrorReporter.sendOverride = sent.add;
    Clock.now = () => t0;
    OutboxDispatcher.timerFactory = _FakeTimer.new;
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

  test('row 10 / sentry rule 4: expired entries in one pass make one summary', () async {
    await store.append(entry('a', kind: OutboxKind.visit), maxEntries: 500);
    await store.append(entry('b'), maxEntries: 500);
    await store.append(entry('c', kind: OutboxKind.engagement), maxEntries: 500);
    await store.append(entry('d'), maxEntries: 500);
    Clock.now = () => t0.add(const Duration(days: 7, seconds: 1));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(delivered, isEmpty);
    expect(sent, hasLength(1), reason: '$sent');
    final report = sent.single;
    expect(report['message'], 'Outbox dropped 4 entries: expired');
    expect(report['level'], 'warning');
    expect((report['tags'] as Map)['section'], 'OutboxDispatcher');
    expect(report['tags'], containsPair('category', 'delivery'));
    expect(report['tags'], containsPair('outcome', 'expired'));
    expect(report['extra'], containsPair('count', 4));
    expect(report['extra'], containsPair('reason', 'expired'));
    expect((report['extra'] as Map)['kinds'], ['engagement', 'event', 'visit'], reason: 'sorted, distinct kind names');
    // The payload must survive JSON encoding: a Set would not.
    expect(() => jsonEncode(report), returnsNormally);
    expect(await d.pendingCount, 0);
  });

  test('an entry exactly 7 days old expires without being sent', () async {
    await store.append(entry('edge'), maxEntries: 500);
    Clock.now = () => t0.add(const Duration(days: 7));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(delivered, isEmpty);
    expect(store.snapshot(), isEmpty);
    expect(droppedIds, ['edge']);
    expect(drops().single['extra'], containsPair('reason', 'expired'));
  });

  test('row 11 / sentry rule 4: overflow beyond 500 is one summary with the count', () async {
    // A larger limit while writing, then the default 500: one drain pass
    // evicts both oldest entries and must report them together.
    for (var i = 0; i < 502; i++) {
      await store.append(entry('e$i'), maxEntries: 600);
    }
    settings = const OfflineQueueSettings(maxEntries: 500);
    // Keep the survivors on disk: the first send fails on the network.
    failures.add(DioException(requestOptions: RequestOptions(path: '/event'), type: DioExceptionType.connectionError));

    final d = dispatcher();
    await d.start();
    await d.flush();

    final overflow = sent.where((p) => (p['tags'] as Map)['outcome'] == 'overflow').toList();
    expect(overflow, hasLength(1), reason: '$sent');
    expect(overflow.single['message'], 'Outbox dropped 2 entries: overflow');
    expect(overflow.single['extra'], containsPair('count', 2));
    expect(droppedIds, ['e0', 'e1']);
    expect(await d.pendingCount, 500);
  });

  test('onDropped is still called once per dropped entry', () async {
    await store.append(entry('a'), maxEntries: 500);
    await store.append(entry('b'), maxEntries: 500);
    await store.append(entry('c'), maxEntries: 500);
    Clock.now = () => t0.add(const Duration(days: 8));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(droppedIds, ['a', 'b', 'c']);
    expect(drops(), hasLength(1));
  });

  test('rejected entries of one pass make one summary with the first error', () async {
    await store.append(entry('a'), maxEntries: 500);
    await store.append(entry('b'), maxEntries: 500);
    await store.append(entry('ok'), maxEntries: 500);
    failures
      ..add(badResponse(400))
      ..add(badResponse(400));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(delivered, ['ok']);
    expect(droppedIds, ['a', 'b']);
    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['message'], 'Outbox dropped 2 entries: HTTP 400');
    expect(sent.single['extra'], containsPair('count', 2));
    expect((sent.single['extra'] as Map)['error'], contains('-> 400'));
    expect(() => jsonEncode(sent.single), returnsNormally);
  });

  test('a long non-Dio error is bounded in extra.error and loses its URL query', () async {
    // A local exception that spends the retry budget is dropped with it.
    await store.append(
      OutboxEntry(
        id: 'long',
        kind: OutboxKind.event,
        createdAt: t0,
        body: const {'id': 'long'},
        attempts: OutboxDispatcher.retryBudgetAttempts - 1,
        firstServerErrorAt: t0.subtract(OutboxDispatcher.retryBudgetAge),
      ),
      maxEntries: 500,
    );
    failures.add(_LongError());

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(drops(), hasLength(1), reason: '$sent');
    final extra = drops().single['extra'] as Map;
    final error = extra['error'] as String;
    expect(error.length, lessThanOrEqualTo(1000));
    expect(error, startsWith('failed at https://example.com/path'));
    expect(error, isNot(contains('SECRET_QUERY')));
    expect(extra['errors'], [error]);
  });

  test('400 and 422 in one pass drop both entries and send exactly one summary', () async {
    await store.append(entry('a'), maxEntries: 500);
    await store.append(entry('b'), maxEntries: 500);
    await store.append(entry('ok'), maxEntries: 500);
    failures
      ..add(badResponse(400))
      ..add(badResponse(422));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(delivered, ['ok']);
    expect(droppedIds, ['a', 'b']);
    expect(store.snapshot(), isEmpty);
    // One report type for every code: the launch rule lets the first through.
    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['message'], 'Outbox dropped 1 entries: HTTP 400');
  });

  test('a summary lists at most five distinct error descriptions', () async {
    for (var i = 0; i < 7; i++) {
      await store.append(entry('r$i'), maxEntries: 500);
    }
    // r0 and r1 fail the same way; r2..r6 add five more distinct failures.
    failures.addAll(['/a', '/a', '/b', '/c', '/d', '/e', '/f'].map((path) => badResponse(400, path: path)));

    final d = dispatcher();
    await d.start();
    await d.flush();

    expect(drops(), hasLength(1), reason: '$sent');
    final extra = drops().single['extra'] as Map;
    expect(extra['count'], 7);
    expect(extra['error'], endsWith('/a -> 400'));
    final errors = (extra['errors'] as List).cast<String>();
    expect(errors, hasLength(5));
    expect(errors.map((e) => Uri.parse(e.split(' ')[3]).path), ['/a', '/b', '/c', '/d', '/e']);
  });

  test('a summary without an error has neither error nor errors', () async {
    await store.append(entry('old'), maxEntries: 500);
    Clock.now = () => t0.add(const Duration(days: 8));

    final d = dispatcher();
    await d.start();
    await d.flush();

    final extra = drops().single['extra'] as Map;
    expect(extra.containsKey('error'), isFalse);
    expect(extra.containsKey('errors'), isFalse);
  });

  test('an overflow on append reports one summary for that write', () async {
    settings = const OfflineQueueSettings(maxEntries: 2);
    final d = dispatcher();
    await store.append(entry('a'), maxEntries: 2);
    await store.append(entry('b'), maxEntries: 2);
    // The first send fails on the network, so the pause keeps both on disk.
    failures.add(DioException(requestOptions: RequestOptions(path: '/event'), type: DioExceptionType.connectionError));
    await d.start();
    await d.flush();
    sent.clear();

    expect(await d.enqueue(entry('c')), isTrue);
    expect(droppedIds, ['a']);
    expect(drops(), hasLength(1));
    expect(drops().single['message'], 'Outbox dropped 1 entries: overflow');
    expect(drops().single['extra'], containsPair('count', 1));
  });
}
