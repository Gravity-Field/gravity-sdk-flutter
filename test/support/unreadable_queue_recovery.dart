import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FailFirstQueueReadPrefs extends Prefs {
  _FailFirstQueueReadPrefs() : super.forTesting();
  bool _first = true;

  @override
  Future<Map<String, String?>> readOutboxEntries() async {
    if (_first) {
      _first = false;
      throw StateError('preferences unavailable at start');
    }
    return super.readOutboxEntries();
  }
}

/// Each caller runs in its own test file: the public SDK owns one outbox for
/// the launch, so each recovery path needs a fresh SDK and a failed start.
void unreadableQueueRecoveryTest({required bool recoverWithFlush}) {
  final path = recoverWithFlush ? 'flushQueue' : 'pendingDeliveries';
  test('a failed start reports unreadable entries once after $path recovers the read', () async {
    final sdk = GravitySDK.instance;
    final reporter = ErrorReporter.instance;
    final originalPrefs = Prefs.instance;
    final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
    final originalDisableNetwork = ErrorReporter.disableNetworkForTests;
    final originalEndpoint = ErrorReporter.endpointForTests;
    final reports = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      reports.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
      request.response.statusCode = 503;
      request.response.write('{}');
      await request.response.close();
    });
    Future<void> settled() async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (reporter.inFlightForTests != 0) {
        if (DateTime.now().isAfter(deadline)) fail('report did not settle');
        await pumpEventQueue();
      }
    }

    addTearDown(() async {
      await settled();
      await server.close(force: true);
      Prefs.instance = originalPrefs;
      OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
      ErrorReporter.disableNetworkForTests = originalDisableNetwork;
      ErrorReporter.endpointForTests = originalEndpoint;
    });
    SharedPreferences.setMockInitialValues({'${Prefs.outboxEntryPrefix}:broken': '{broken'});
    Prefs.instance = _FailFirstQueueReadPrefs();
    OutboxDispatcher.lifecycleObserverEnabled = false;
    ErrorReporter.disableNetworkForTests = false;
    ErrorReporter.endpointForTests = 'http://127.0.0.1:${server.port}/error';
    await SessionManager.instance.restoreUserId('unreadable-recovery-user');
    await sdk.initialize(apiKey: 'recovery-test-key', section: 'recovery-section', logLevel: LogLevel.none);
    await settled();
    expect(reports, hasLength(1));
    expect(reports.single['message'], 'Event queue storage unavailable: load StateError');

    if (recoverWithFlush) {
      await sdk.flushQueue();
    } else {
      expect(await sdk.pendingDeliveries, 0);
    }
    await settled();
    expect(reports, hasLength(2));
    expect(reports.last['message'], 'Event queue entries unreadable');
    expect(reports.last['level'], 'error');
    expect(reports.last['extra'], {'lost': 1, 'futureVersion': 0});

    // A 503 releases the reporter's type; only the queue's handoff flag
    // prevents a repeat through other callers or a second initialize.
    reporter.resetLaunchFingerprintsForTests();
    await sdk.flushQueue();
    expect(await sdk.pendingDeliveries, 0);
    await sdk.initialize(apiKey: 'recovery-test-key', section: 'recovery-section', logLevel: LogLevel.none);
    await settled();
    expect(reports, hasLength(2));
  });
}
