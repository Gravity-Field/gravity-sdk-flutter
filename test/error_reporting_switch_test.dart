import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final sdk = GravitySDK.instance;
  final reporter = ErrorReporter.instance;
  final defaultEnabled = sdk.errorReportingEnabled;
  final originalDisableNetwork = ErrorReporter.disableNetworkForTests;
  final originalEndpoint = ErrorReporter.endpointForTests;
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
  final reports = <Map<String, dynamic>>[];
  final observed = <String>[];
  late HttpServer server;

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('reporting did not settle');
      await pumpEventQueue();
    }
  }

  Future<void> settled() => waitFor(() => reporter.inFlightForTests == 0);

  void report({Object? cause, void Function()? onDelivered, String message = 'Switch failure'}) => reporter.report(
    message: message,
    level: 'error',
    section: 'ErrorReportingSwitch',
    cause: cause,
    onDelivered: onDelivered,
  );

  Future<void> reportUnreadable() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('${Prefs.outboxEntryPrefix}:broken', '{broken');
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    store.reportUnreadable();
  }

  DioException tlsFailure() => DioException(
    requestOptions: RequestOptions(path: 'https://fixture.invalid/v2/event'),
    type: DioExceptionType.connectionError,
    error: const HandshakeException('certificate rejected'),
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LoggerManager.instance.configure(LogLevel.debug);
    await SessionManager.instance.restoreUserId('switch-user');
    sdk.errorReportingEnabled = true;
    reports.clear();
    observed.clear();
    ErrorReporter.sendOverride = null;
    ErrorReporter.readStoredUserIdForTests = null;
    ErrorReporter.observer = (section, _) => observed.add(section);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      reports.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
      request.response.write('{}');
      await request.response.close();
    });
    ErrorReporter.disableNetworkForTests = false;
    ErrorReporter.endpointForTests = 'http://127.0.0.1:${server.port}/error';
    OutboxDispatcher.lifecycleObserverEnabled = false;
  });

  tearDown(() async {
    await settled();
    await server.close(force: true);
    sdk.errorReportingEnabled = defaultEnabled;
    ErrorReporter.disableNetworkForTests = originalDisableNetwork;
    ErrorReporter.endpointForTests = originalEndpoint;
    ErrorReporter.sendOverride = null;
    ErrorReporter.observer = null;
    ErrorReporter.readStoredUserIdForTests = null;
    DeviceUtils.instance.deviceIdCache = null;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
  });

  test('reporting is enabled by default and reaches the recording server', () async {
    expect(defaultEnabled, isTrue);
    var delivered = 0;
    report(onDelivered: () => delivered++);
    await settled();
    expect(reports, hasLength(1));
    expect(delivered, 1);
  });

  for (final viaOptions in [false, true]) {
    for (final kind in ['generic', 'queue', 'TLS']) {
      test('${viaOptions ? 'setOptions' : 'property'} disables $kind reports before admission', () async {
        if (viaOptions) {
          sdk.setOptions(errorReportingEnabled: false);
        } else {
          sdk.errorReportingEnabled = false;
        }
        var delivered = 0;
        Future<void> emit() async {
          switch (kind) {
            case 'generic':
              report(cause: StateError('ordinary failure'), onDelivered: () => delivered++);
            case 'queue':
              await reportUnreadable();
            case 'TLS':
              report(cause: tlsFailure(), onDelivered: () => delivered++);
          }
        }

        await emit();
        await settled();
        expect(reports, isEmpty);
        expect(observed, isEmpty);
        expect(delivered, 0);

        sdk.errorReportingEnabled = true;
        await emit();
        await settled();
        expect(reports, hasLength(1), reason: 'disabling must not consume this type');
        expect(observed, hasLength(1));
        expect(delivered, kind == 'queue' ? 0 : 1);
      });
    }
  }

  test('disabled reports mark their cause without spending the limiter budget', () async {
    sdk.errorReportingEnabled = false;
    final cause = StateError('lowest layer failure');
    report(cause: cause);
    expect(ErrorReporter.wasReported(cause), isTrue);
    for (final letter in 'abcdefghijkl'.split('')) {
      report(message: 'Budget $letter');
    }
    await settled();
    expect(reports, isEmpty);

    sdk.errorReportingEnabled = true;
    for (final letter in 'abcdefghij'.split('')) {
      report(message: 'Budget $letter');
    }
    await settled();
    expect(reports, hasLength(10), reason: 'all ten slots and these fingerprints remain available');
  });

  test('disabled reports skip identity lookup and remain absent after re-enabling', () async {
    await SessionManager.instance.resetSession();
    var identityReads = 0;
    ErrorReporter.readStoredUserIdForTests = () async {
      identityReads++;
      return 'stored-switch-user';
    };
    sdk.errorReportingEnabled = false;
    report();
    await settled();
    sdk.errorReportingEnabled = true;
    await pumpEventQueue();
    expect(identityReads, 0);
    expect(reports, isEmpty);

    report();
    await settled();
    expect(reports, hasLength(1));
    expect(identityReads, 1);
  });

  for (final overrideTransport in [false, true]) {
    test(
      'disabling during identity lookup gates ${overrideTransport ? 'test transport' : 'HTTP'} and observer',
      () async {
        await SessionManager.instance.resetSession();
        final identity = Completer<String?>();
        final reading = Completer<void>();
        ErrorReporter.readStoredUserIdForTests = () {
          reading.complete();
          return identity.future;
        };
        var overridden = 0;
        var delivered = 0;
        if (overrideTransport) ErrorReporter.sendOverride = (_) => overridden++;
        report(onDelivered: () => delivered++);
        await reading.future;
        sdk.errorReportingEnabled = false;
        identity.complete('stored-switch-user');
        await settled();

        expect(observed, isEmpty);
        expect(overridden, 0);
        expect(delivered, 0);
        expect(reports, isEmpty);

        sdk.errorReportingEnabled = true;
        report(onDelivered: () => delivered++);
        await settled();
        expect(observed, hasLength(1), reason: 'the canceled send releases its type');
        expect(overridden, overrideTransport ? 1 : 0);
        expect(delivered, 1);
        expect(reports, hasLength(overrideTransport ? 0 : 1));
      },
    );
  }

  test('canceling an admitted report during identity lookup keeps its minute-budget slot', () async {
    await SessionManager.instance.resetSession();
    final identity = Completer<String?>();
    final reading = Completer<void>();
    ErrorReporter.readStoredUserIdForTests = () {
      if (!reading.isCompleted) reading.complete();
      return identity.future;
    };
    report();
    await reading.future;
    sdk.errorReportingEnabled = false;
    identity.complete('stored-switch-user');
    await settled();
    expect(reports, isEmpty);

    sdk.errorReportingEnabled = true;
    report();
    for (final letter in 'abcdefghi'.split('')) {
      report(message: 'Remaining budget $letter');
    }
    await settled();
    expect(reports, hasLength(9), reason: 'the canceled admission used one of ten slots');
    expect(
      reports.where((payload) => payload['message'] == 'Switch failure'),
      hasLength(1),
      reason: 'cancellation releases the type for another report',
    );
  });

  test('local queue logs stay available while reports are disabled', () async {
    sdk.errorReportingEnabled = false;
    final logs = <String>[];
    final subscription = talker.stream.listen((data) => logs.add(data.message ?? ''));
    addTearDown(subscription.cancel);
    final store = OutboxStore(prefs: Prefs.forTesting());
    final dispatcher = OutboxDispatcher(
      store: store,
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
    );
    await dispatcher.clear();
    await pumpEventQueue();
    expect(logs, contains(contains('[outbox] cleared')));
    expect(reports, isEmpty);
  });

  test('pre-initialize settings survive repeated initialize and unrelated setOptions calls', () async {
    final originalPrefs = Prefs.instance;
    Prefs.instance = Prefs.forTesting();
    addTearDown(() => Prefs.instance = originalPrefs);
    sdk.errorReportingEnabled = false;
    sdk.setOptions(isFetchContentOnTrack: false);
    addTearDown(() => sdk.isFetchContentOnTrack = true);
    await sdk.initialize(apiKey: 'switch-first', section: 'first', logLevel: LogLevel.none);
    expect(sdk.errorReportingEnabled, isFalse);
    await sdk.initialize(apiKey: 'switch-second', section: 'second', logLevel: LogLevel.none);
    expect(sdk.errorReportingEnabled, isFalse);
    report();
    await settled();
    expect(reports, isEmpty);

    sdk.setOptions(errorReportingEnabled: true);
    report();
    await settled();
    expect(reports, hasLength(1));
  });
}
