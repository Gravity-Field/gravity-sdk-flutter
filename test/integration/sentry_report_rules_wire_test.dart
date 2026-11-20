import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/loopback_http_overrides.dart';

class _InertTimer implements Timer {
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;
}

void main() {
  final sdk = GravitySDK.instance;
  late HttpServer server;
  late int deadPort;
  final observed = <String>[];
  final reports = <Map<String, dynamic>>[];
  final paths = <String>[];
  var eventStatus = 200;
  var visitStatus = 200;
  final originalRetryDelays = Api.retryDelays;
  final originalChooseBatchDelay = GravityRepo.chooseBatchDelay;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  late String? originalProxyUrl;
  late HttpOverrides? originalOverrides;

  PageContext ctx() => const PageContext(type: ContextType.other, data: [], location: '/rules');

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    originalOverrides = HttpOverrides.current;
    originalProxyUrl = sdk.proxyUrl;
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'rules',
      packageName: 'rules',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'rules', id: 'device');
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    // Queue retries happen only on explicit flushQueue() calls.
    OutboxDispatcher.timerFactory = (_, _) => _InertTimer();

    final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    deadPort = closed.port;
    await closed.close(force: true);

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      paths.add(request.uri.path);
      final miss = request.uri.path.endsWith('/choose');
      final failedEvent = request.uri.path.endsWith('/event') && eventStatus != 200;
      final failedVisit = request.uri.path.endsWith('/visit') && visitStatus != 200;
      final failedStatus = failedEvent ? eventStatus : (failedVisit ? visitStatus : 200);
      request.response.statusCode = miss ? 404 : failedStatus;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          miss || failedStatus != 200
              ? {'error': miss ? 'campaign not found' : 'server failure'}
              : {
                  'user': {'uid': 'rules-uid', 'ses': 'rules-session'},
                  'campaigns': [],
                },
        ),
      );
      await request.response.close();
    });
    await sdk.initialize(apiKey: 'test-key', section: 'test-section');
  });

  setUp(() async {
    await sdk.restoreUserId('rules-uid');
    observed.clear();
    reports.clear();
    paths.clear();
    eventStatus = 200;
    visitStatus = 200;
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.observer = (section, payload) {
      observed.add('$section: ${payload['message']}');
      reports.add(payload);
    };
  });

  tearDown(() async {
    ErrorReporter.observer = null;
    await sdk.clearQueue();
  });

  tearDownAll(() async {
    await server.close(force: true);
    OutboxDispatcher.lifecycleObserverEnabled = true;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    Api.retryDelays = originalRetryDelays;
    GravityRepo.chooseBatchDelay = originalChooseBatchDelay;
    sdk.proxyUrl = originalProxyUrl;
    HttpOverrides.global = originalOverrides;
  });

  test('sentry rule 1: offline trackView, triggerEvent and getContent send no reports', () async {
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:$deadPort',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    for (var i = 0; i < 3; i++) {
      await sdk.trackViewNoShow(pageContext: ctx());
      await sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'x', name: 'x')],
        pageContext: ctx(),
      );
      await expectLater(
        sdk.getContentByCampaignId(campaignId: 'c', pageContext: ctx()),
        throwsA(isA<DioException>()),
      );
    }
    expect(observed, isEmpty);
  });

  test('sentry rule 2: a 404 campaign miss on /choose sends nothing', () async {
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    await expectLater(
      sdk.getContentByCampaignId(campaignId: 'missing', pageContext: ctx()),
      throwsA(isA<DioException>()),
    );
    expect(paths, contains(endsWith('/choose')), reason: 'the request reached the server');
    expect(observed, isEmpty);
  });

  String dead() => 'http://127.0.0.1:$deadPort';

  Iterable<Map<String, dynamic>> queuedReports() =>
      reports.where((r) => (r['tags'] as Map)['outcome'] == 'queued');

  test('sentry rule 5: an event that went to the queue sends no "queued" report', () async {
    sdk.setOptions(proxyUrl: dead(), offlineQueue: const OfflineQueueSettings());
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'q', name: 'q')], pageContext: ctx());
    expect(await sdk.pendingDeliveries, 1);
    expect(queuedReports(), isEmpty);
  });

  test('sentry rule 5: an event queued after a server error sends no "queued" report', () async {
    eventStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(),
    );
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'q', name: 'q')], pageContext: ctx());
    expect(paths, contains('/event'), reason: 'the request reached the server');
    expect(await sdk.pendingDeliveries, 1);
    expect(queuedReports(), isEmpty);
    expect(observed.where((r) => r.startsWith('Api.')), isEmpty);
  });

  test('sentry rule 3/queue: failed queue retries of /event with 500 send at most one report', () async {
    final originalNow = Clock.now;
    addTearDown(() => Clock.now = originalNow);
    var now = DateTime.now().toUtc();
    Clock.now = () => now;
    sdk.setOptions(proxyUrl: dead(), offlineQueue: const OfflineQueueSettings());
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'q', name: 'q')], pageContext: ctx());
    expect(await sdk.pendingDeliveries, 1);

    eventStatus = 500;
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    const budget = OutboxDispatcher.retryBudgetAttempts;
    for (var i = 1; i <= budget; i++) {
      // The last attempt comes a day after the first server failure.
      if (i == budget) now = now.add(OutboxDispatcher.retryBudgetAge);
      // Without the per-launch limit every retry could be reported again.
      ErrorReporter.instance.resetLaunchFingerprintsForTests();
      await sdk.flushQueue();
      expect(paths.where((p) => p == '/event'), hasLength(i), reason: 'flush $i reached the server');
      if (i < budget) expect(observed, isEmpty, reason: 'after retry $i');
    }
    // Ten failures over 24 hours spend the retry budget: the dispatcher drops
    // the entry and reports that once.
    expect(observed, hasLength(1), reason: '$observed');
    expect(observed.single, 'OutboxDispatcher: Outbox dropped 1 entries: retry budget');
    expect(
      (reports.single['extra'] as Map)['error'],
      matches(RegExp(r'^DioException \[badResponse\] POST \S+/event -> 500$')),
    );
    expect(await sdk.pendingDeliveries, 0);
  });

  test('sentry rule 5: a failed online /event with the queue off sends one "failed" report and none from Api', () async {
    eventStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'f', name: 'f')], pageContext: ctx());
    expect(paths.where((p) => p == '/event'), hasLength(1));
    expect(await sdk.pendingDeliveries, 0);
    expect(observed.where((r) => r.startsWith('Api.')), isEmpty);
    final fromRepo = reports.where((r) => (r['tags'] as Map)['section'] == 'GravityRepo.event').toList();
    expect(fromRepo, hasLength(1), reason: '$observed');
    expect((fromRepo.single['tags'] as Map)['outcome'], 'failed');
  });

  test('the queue flag leaves other requests alone: a 500 on /visit is reported once by the interceptor', () async {
    visitStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    await sdk.trackViewNoShow(pageContext: ctx());
    expect(paths.where((p) => p == '/visit'), hasLength(1));
    final fromApi = observed.where((r) => r.startsWith('Api.')).toList();
    expect(fromApi, hasLength(1), reason: '$observed');
    expect(fromApi.single, contains('POST'));
    expect(fromApi.single, endsWith('/visit -> 500'));
  });
}
