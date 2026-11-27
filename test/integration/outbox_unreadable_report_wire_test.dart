import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

class _FailFirstReadPrefs extends Prefs {
  _FailFirstReadPrefs() : super.forTesting();
  bool _first = true;

  @override
  Future<Map<String, String?>> readOutboxEntries() async {
    if (_first) {
      _first = false;
      throw StateError('preferences unavailable');
    }
    return super.readOutboxEntries();
  }
}

void main() {
  final reporter = ErrorReporter.instance;
  final originalNow = Clock.now;
  final originalDisableNetwork = ErrorReporter.disableNetworkForTests;
  final originalEndpoint = ErrorReporter.endpointForTests;
  final originalSend = ErrorReporter.sendOverride;
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
  late HttpServer server;
  late OutboxStore store;
  late OutboxDispatcher dispatcher;
  late DateTime now;
  final reports = <Map<String, dynamic>>[];
  var errorStatus = 200;
  Completer<void>? holdReport;

  Future<void> waitFor(bool Function() condition, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await pumpEventQueue();
    }
  }

  Future<void> settled() => waitFor(() => reporter.inFlightForTests == 0, 'the report must settle');

  setUp(() async {
    now = DateTime.utc(2026, 11, 27, 12);
    Clock.now = () => now;
    final future = OutboxEntry(
      id: 'future',
      kind: OutboxKind.event,
      createdAt: now,
      namespace: 'ns',
      body: const {'id': 'future'},
    );
    SharedPreferences.setMockInitialValues({
      '${Prefs.outboxEntryPrefix}ns:broken-a': '{broken',
      '${Prefs.outboxEntryPrefix}ns:broken-b': '[]',
      future.storageKey: jsonEncode({...future.toJson(), 'v': OutboxEntry.schemaVersion + 1}),
    });
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('unreadable-report-user');
    reporter.resetLaunchFingerprintsForTests();
    reporter.resetRateLimitForTests();
    reports.clear();
    errorStatus = 200;
    holdReport = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final payload = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
      final status = errorStatus;
      reports.add(payload);
      await holdReport?.future;
      request.response.statusCode = status;
      request.response.write('{}');
      await request.response.close();
    });
    ErrorReporter.disableNetworkForTests = false;
    ErrorReporter.endpointForTests = 'http://127.0.0.1:${server.port}/error';
    ErrorReporter.sendOverride = null;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    store = OutboxStore(prefs: Prefs.forTesting());
    dispatcher = OutboxDispatcher(
      store: store,
      sender: (_) async => fail('no readable entry should be sent'),
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => 'ns',
    );
  });

  tearDown(() async {
    final hold = holdReport;
    if (hold != null && !hold.isCompleted) hold.complete();
    await settled();
    await server.close(force: true);
    ErrorReporter.disableNetworkForTests = originalDisableNetwork;
    ErrorReporter.endpointForTests = originalEndpoint;
    ErrorReporter.sendOverride = originalSend;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
    Clock.now = originalNow;
  });

  for (final status in [503, 429]) {
    test('unreadable entries are reported once even when sdk-sentry answers $status', () async {
      errorStatus = status;
      final hold = Completer<void>();
      holdReport = hold;
      await dispatcher.start();
      await waitFor(() => reports.length == 1, 'the first report must reach sdk-sentry');

      await dispatcher.load();
      await dispatcher.pendingCount;
      expect(reports, hasLength(1), reason: 'handoff marks the report before delivery');
      hold.complete();
      await settled();

      errorStatus = 200;
      await dispatcher.load();
      await dispatcher.flush();
      await dispatcher.pendingCount;
      await settled();
      expect(reports, hasLength(1), reason: 'failed delivery is never retried by queue callers');
      expect(reports.single['message'], 'Event queue entries unreadable');
      expect(reports.single['level'], 'error');
      expect(reports.single['extra'], {'lost': 2, 'futureVersion': 1});
      expect((reports.single['tags'] as Map)['section'], 'OutboxStore.load');

      // Counters are consumed at handoff too, independently of the
      // dispatcher flag and the reporter's launch fingerprint.
      reporter.resetLaunchFingerprintsForTests();
      store.reportUnreadable();
      await settled();
      expect(reports, hasLength(1));
    });
  }

  test('losses found after a failed report do not produce another launch report', () async {
    errorStatus = 503;
    await dispatcher.start();
    await settled();
    expect(reports.single['extra'], {'lost': 2, 'futureVersion': 1});

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gravity_outbox', '[null]');
    await store.migrateLegacy('ns');

    errorStatus = 200;
    await dispatcher.load();
    await dispatcher.flush();
    await dispatcher.pendingCount;
    await settled();
    expect(reports, hasLength(1));
  });

  test('a rate-limited unreadable report is consumed without buffering or retry', () async {
    ErrorReporter.sendOverride = (_) {};
    for (final letter in 'abcdefghij'.split('')) {
      reporter.report(message: 'Fill $letter', level: 'error', section: 'RateLimit');
    }
    ErrorReporter.sendOverride = null;

    await dispatcher.start();
    await settled();
    expect(reports, isEmpty, reason: 'ten reports already used this minute');

    now = now.add(const Duration(minutes: 1));
    await dispatcher.load();
    await dispatcher.pendingCount;
    await dispatcher.flush();
    reporter.resetLaunchFingerprintsForTests();
    store.reportUnreadable();
    await settled();
    expect(reports, isEmpty, reason: 'handoff consumed the counts even though the limiter refused it');
  });

  test('a failed start reports unreadable entries after the first later successful load only', () async {
    dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: _FailFirstReadPrefs()),
      sender: (_) async => fail('no readable entry should be sent'),
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => 'ns',
    );
    await dispatcher.start();
    await settled();
    expect(reports, hasLength(1));
    expect(reports.single['message'], 'Event queue storage unavailable: load StateError');

    expect(await dispatcher.load(), isTrue);
    await settled();
    expect(reports, hasLength(2));
    expect(reports.last['message'], 'Event queue entries unreadable');
    expect(reports.last['extra'], {'lost': 2, 'futureVersion': 1});

    reporter.resetLaunchFingerprintsForTests();
    expect(await dispatcher.load(), isTrue);
    await dispatcher.pendingCount;
    await dispatcher.start();
    await settled();
    expect(reports, hasLength(2));
  });

  test('a drain reports unreadable entries once after start could not read the queue', () async {
    errorStatus = 503;
    final delivered = <String>[];
    dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: _FailFirstReadPrefs()),
      sender: (entry) async => delivered.add(entry.id),
      settings: () => const OfflineQueueSettings(),
      namespace: () => 'ns',
    );
    await dispatcher.start();
    await settled();
    expect(reports, hasLength(1));
    expect(reports.single['message'], 'Event queue storage unavailable: load StateError');

    // Appending recovers the read. Its poke starts a drain, without a
    // public flush, count or in-app load to submit the unreadable report.
    expect(await dispatcher.enqueue(OutboxEntry(
      id: 'event',
      kind: OutboxKind.event,
      createdAt: now,
      body: const {'id': 'event'},
    )), isTrue);
    await waitFor(() => !dispatcher.isDraining, 'the recovered queue must drain');
    await settled();
    expect(delivered, ['event']);
    expect(reports, hasLength(2));
    expect(reports.last['message'], 'Event queue entries unreadable');
    expect(reports.last['extra'], {'lost': 2, 'futureVersion': 1});

    reporter.resetLaunchFingerprintsForTests();
    await dispatcher.flush();
    await dispatcher.pendingCount;
    await dispatcher.load();
    await settled();
    expect(reports, hasLength(2));
  });

  test('flushQueue and pendingDeliveries do not retry a failed unreadable report', () async {
    errorStatus = 503;
    final originalPrefs = Prefs.instance;
    Prefs.instance = Prefs.forTesting();
    addTearDown(() => Prefs.instance = originalPrefs);
    final sdk = GravitySDK.instance;
    sdk.setOptions(offlineQueue: const OfflineQueueSettings());
    await sdk.initialize(apiKey: 'unreadable-test-key', section: 'unreadable-section', logLevel: LogLevel.none);
    await settled();
    expect(reports, hasLength(1));
    expect(reports.single['message'], 'Event queue entries unreadable');

    errorStatus = 200;
    await sdk.flushQueue();
    expect(await sdk.pendingDeliveries, 0);
    await sdk.flushQueue();
    await settled();
    expect(reports, hasLength(1));
  });
}
