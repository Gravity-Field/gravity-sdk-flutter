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
    test('unreadable entries are reported again after sdk-sentry answers $status', () async {
      errorStatus = status;
      final hold = Completer<void>();
      holdReport = hold;
      await dispatcher.start();
      await waitFor(() => reports.length == 1, 'the first report must reach sdk-sentry');
      expect(reports.single['message'], 'Outbox entries unreadable: 2 lost');
      expect(reports.single['extra'], {'lostEntries': 2, 'futureVersion': 1});

      await dispatcher.load();
      await dispatcher.load();
      await pumpEventQueue();
      expect(reports, hasLength(1), reason: 'a report still in flight must not be duplicated');
      hold.complete();
      await settled();

      errorStatus = 200;
      await dispatcher.load();
      await settled();
      expect(reports, hasLength(2), reason: 'failed delivery keeps both the counter and the pending report');
      expect(reports.last['message'], 'Outbox entries unreadable: 2 lost');
      expect(reports.last['extra'], {'lostEntries': 2, 'futureVersion': 1});

      await dispatcher.load();
      await dispatcher.pendingCount;
      expect(reports, hasLength(2), reason: 'a delivered report is not retried');
      // Verify the store consumed the counters, independently of the
      // dispatcher's flag and ErrorReporter's once-per-launch suppression.
      reporter.resetLaunchFingerprintsForTests();
      store.reportUnreadable();
      await pumpEventQueue();
      expect(reports, hasLength(2));
    });
  }

  test('losses found after a failed report are included in its retry', () async {
    errorStatus = 503;
    await dispatcher.start();
    await settled();
    expect(reports.single['message'], 'Outbox entries unreadable: 2 lost');
    expect(reports.single['extra'], {'lostEntries': 2, 'futureVersion': 1});

    // A later legacy migration finds one more unreadable entry while the
    // first report is still pending delivery, so the retry must carry all 3.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gravity_outbox', '[null]');
    await store.migrateLegacy('ns');

    errorStatus = 200;
    await dispatcher.load();
    await settled();
    expect(reports, hasLength(2));
    expect(reports.last['message'], 'Outbox entries unreadable: 3 lost');
    expect(reports.last['extra'], {'lostEntries': 3, 'futureVersion': 1});
    await dispatcher.load();
    reporter.resetLaunchFingerprintsForTests();
    store.reportUnreadable();
    await pumpEventQueue();
    expect(reports, hasLength(2), reason: 'the delivered sum consumes all accumulated losses');
  });

  test('the rate limit leaves unreadable counts pending until the next reporting window', () async {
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
    await settled();
    expect(reports, hasLength(1));
    expect(reports.single['extra'], {'lostEntries': 2, 'futureVersion': 1});
    await dispatcher.load();
    expect(reports, hasLength(1), reason: 'success consumes the pending unreadable report');
  });
}
