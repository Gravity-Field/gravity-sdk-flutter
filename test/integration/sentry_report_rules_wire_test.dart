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
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talker/talker.dart' as talker_lib;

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
  // /choose answers 404 (campaign miss) unless set.
  int? chooseStatus;
  // /visit names one campaign, so the content path runs.
  var visitCampaigns = false;
  // A 2xx answer with this body and no JSON Content-Type, per endpoint.
  final plainBodies = <String, String>{};
  // Answers of the next /visit attempts, in order: a status, or 0 for a
  // connection dropped without an answer.
  final visitScript = <int>[];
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
      if (request.uri.path.startsWith('/pixel')) {
        request.response.statusCode = 500;
        await request.response.close();
        return;
      }
      if (request.uri.path.endsWith('/visit') && visitScript.isNotEmpty) {
        final step = visitScript.removeAt(0);
        if (step == 0) {
          final socket = await request.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        if (step != 200) {
          request.response.statusCode = step;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'error': 'server failure'}));
          await request.response.close();
          return;
        }
      }
      final plain = plainBodies[request.uri.path];
      if (plain != null) {
        request.response.headers.contentType = ContentType.text;
        request.response.write(plain);
        await request.response.close();
        return;
      }
      if (request.uri.path.endsWith('/choose') && chooseStatus != null) {
        request.response.statusCode = chooseStatus!;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'error': 'server failure'}));
        await request.response.close();
        return;
      }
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
                  'campaigns': [
                    if (visitCampaigns && request.uri.path.endsWith('/visit'))
                      {'campaignId': 'c', 'trigger': '', 'priority': 1, 'delayTime': 0},
                  ],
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
    chooseStatus = null;
    visitCampaigns = false;
    plainBodies.clear();
    visitScript.clear();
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

  for (final target in ['selector', 'campaignId', 'group']) {
    test('a 404 campaign miss for $target is logged at info and still throws', () async {
      sdk.setOptions(
        proxyUrl: 'http://127.0.0.1:${server.port}',
        offlineQueue: const OfflineQueueSettings(enabled: false),
      );
      LoggerManager.instance.configure(LogLevel.debug);
      addTearDown(() => LoggerManager.instance.configure(LogLevel.info));
      talker.cleanHistory();

      final request = switch (target) {
        'selector' => sdk.getContentBySelector(selector: 'missing', pageContext: ctx()),
        'campaignId' => sdk.getContentByCampaignId(campaignId: 'missing', pageContext: ctx()),
        _ => sdk.getContentByGroup(group: 'missing', pageContext: ctx()),
      };
      await expectLater(
        request,
        throwsA(isA<DioException>().having((e) => e.response?.statusCode, 'status', 404)),
      );

      expect(paths.where((p) => p.endsWith('/choose')), hasLength(1));
      expect(talker.history.where((line) => line.logLevel == talker_lib.LogLevel.error), isEmpty);
      final misses = talker.history.where((line) => line.message?.contains('No campaign') == true);
      expect(misses, hasLength(1));
      expect(misses.single.logLevel, talker_lib.LogLevel.info);
      expect(misses.single.message, 'No campaign for $target missing (HTTP 404)');
      expect(observed, isEmpty, reason: 'a campaign miss never reaches Sentry');
    });
  }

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
    // Neither the interceptor nor the facade (GravitySDK.triggerEventNoShow)
    // reports the failure GravityRepo.event already reported.
    expect(observed, hasLength(1), reason: '$observed');
    final fromRepo = reports.where((r) => (r['tags'] as Map)['section'] == 'GravityRepo.event').toList();
    expect(fromRepo, hasLength(1), reason: '$observed');
    expect((fromRepo.single['tags'] as Map)['outcome'], 'failed');
  });

  test('one failure, one report: a 500 on /visit is reported once, by GravityRepo.visit', () async {
    visitStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    await sdk.trackViewNoShow(pageContext: ctx());
    expect(paths.where((p) => p == '/visit'), hasLength(1));
    expect(observed, hasLength(1), reason: '$observed');
    expect(observed.single, startsWith('GravityRepo.visit: '));
    expect(observed.single, contains('POST'));
    expect(observed.single, endsWith('/visit -> 500'));
    // What the interceptor used to add is part of the one report.
    expect(reports.single['extra'], containsPair('httpStatus', 500));
    expect(reports.single['extra'], containsPair('httpMethod', 'POST'));
  });

  test('one failure, one report: a 500 on /choose from getContentByCampaignId', () async {
    chooseStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    await expectLater(
      sdk.getContentByCampaignId(campaignId: 'c', pageContext: ctx()),
      throwsA(isA<DioException>()),
    );
    expect(paths.where((p) => p == '/choose'), hasLength(1));
    expect(observed, hasLength(1), reason: '$observed');
    expect(observed.single, startsWith('GravityRepo._executeChooseBatch: '));
  });

  test('one failure, one report: a 500 on /choose inside trackViewNoShow', () async {
    visitCampaigns = true;
    chooseStatus = 500;
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(enabled: false),
    );
    expect(await sdk.trackViewNoShow(pageContext: ctx()), isNull);
    expect(paths.where((p) => p == '/choose'), hasLength(1));
    // Not again as GravitySDK._resolveHighestPriorityNoShow, nor as Api.
    expect(observed, hasLength(1), reason: '$observed');
    expect(observed.single, startsWith('GravityRepo.getContentByCampaignIdWithDetails: '));
  });

  test('one failure, one report: a tracking url answering 500', () async {
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    await sdk.triggerTrackingUrl('http://127.0.0.1:${server.port}/pixel?uid=x');
    expect(paths.where((p) => p == '/pixel'), hasLength(1));
    expect(observed, hasLength(1), reason: '$observed');
    expect(observed.single, startsWith('GravityRepo.triggerEventUrls: '));
  });

  group('a server error followed by a short retry', () {
    final originalSleep = Api.sleep;
    setUp(() {
      Api.retryDelays = const [Duration(seconds: 1)];
      Api.sleep = (_) async {};
      sdk.setOptions(
        proxyUrl: 'http://127.0.0.1:${server.port}',
        offlineQueue: const OfflineQueueSettings(enabled: false),
      );
    });
    tearDown(() {
      Api.retryDelays = const [];
      Api.sleep = originalSleep;
    });

    test('503, then a network failure: one warning about the 503', () async {
      visitScript.addAll([503, 0]);
      expect(await sdk.trackViewNoShow(pageContext: ctx()), isNull);
      expect(paths.where((p) => p == '/visit'), hasLength(2));
      expect(reports, hasLength(1), reason: '$observed');
      expect(reports.single['level'], 'warning');
      expect(reports.single['message'], endsWith('/visit -> 503'));
      expect((reports.single['tags'] as Map)['section'], 'Api./visit');
    });

    test('503, then 200: one warning about the 503 and a successful call', () async {
      visitScript.addAll([503, 200]);
      await sdk.trackViewNoShow(pageContext: ctx());
      expect(paths.where((p) => p == '/visit'), hasLength(2));
      expect(await sdk.getUserId(), 'rules-uid');
      expect(SessionManager.instance.sessionId, 'rules-session', reason: 'the retried call succeeded');
      expect(reports, hasLength(1), reason: '$observed');
      expect(reports.single['level'], 'warning');
      expect(reports.single['message'], endsWith('/visit -> 503'));
    });

    test('503, then 503: one report, from the repository', () async {
      visitScript.addAll([503, 503]);
      await sdk.trackViewNoShow(pageContext: ctx());
      expect(paths.where((p) => p == '/visit'), hasLength(2));
      expect(reports, hasLength(1), reason: '$observed');
      expect((reports.single['tags'] as Map)['section'], 'GravityRepo.visit');
    });
  });

  group('2xx without a JSON Content-Type', () {
    setUp(() {
      sdk.setOptions(
        proxyUrl: 'http://127.0.0.1:${server.port}',
        offlineQueue: const OfflineQueueSettings(enabled: false),
      );
    });

    final answer = jsonEncode({
      'user': {'uid': 'plain-uid', 'ses': 'plain-session'},
      'campaigns': [],
    });

    test('a readable /visit answer is used', () async {
      plainBodies['/visit'] = answer;
      expect(await sdk.trackViewNoShow(pageContext: ctx()), isNull);
      expect(observed, isEmpty);
      expect(await sdk.getUserId(), 'plain-uid');
    });

    test('a readable online /event answer is used', () async {
      plainBodies['/event'] = answer;
      await sdk.triggerEventNoShow(events: [CustomEvent(type: 'p', name: 'p')], pageContext: ctx());
      expect(observed, isEmpty);
      expect(await sdk.getUserId(), 'plain-uid');
    });

    test('an unreadable /visit answer is one parsing error per launch', () async {
      plainBodies['/visit'] = 'not json {"uid":"private-body-uid"}';
      expect(await sdk.trackViewNoShow(pageContext: ctx()), isNull);
      expect(await sdk.trackViewNoShow(pageContext: ctx()), isNull);
      expect(paths.where((p) => p == '/visit'), hasLength(2));
      expect(reports, hasLength(1), reason: '$observed');
      // A JSON decoder error quotes the source it choked on.
      expect(jsonEncode(reports), isNot(contains('private-body-uid')));
      expect((reports.single['tags'] as Map)['section'], 'GravityRepo.visit');
      expect(reports.single['level'], 'error');
      expect((reports.single['tags'] as Map)['category'], 'parsing');
    });

    test('an unreadable /choose answer is one parsing error', () async {
      plainBodies['/choose'] = '[1, 2]';
      await expectLater(
        sdk.getContentByCampaignId(campaignId: 'c', pageContext: ctx()),
        throwsA(isA<FormatException>()),
      );
      expect(reports, hasLength(1), reason: '$observed');
      expect((reports.single['tags'] as Map)['section'], 'GravityRepo._executeChooseBatch');
      expect((reports.single['tags'] as Map)['category'], 'parsing');
    });

    for (final queue in [true, false]) {
      test('an unreadable online /event answer is a delivery and one warning (queue ${queue ? 'on' : 'off'})', () async {
        sdk.setOptions(offlineQueue: OfflineQueueSettings(enabled: queue));
        plainBodies['/event'] = '<html>ok</html>';
        await expectLater(
          sdk.triggerEventNoShow(events: [CustomEvent(type: 'u', name: 'u')], pageContext: ctx()),
          completion(isNull),
        );
        await sdk.triggerEventNoShow(events: [CustomEvent(type: 'u', name: 'u')], pageContext: ctx());
        expect(paths.where((p) => p == '/event'), hasLength(2), reason: 'delivered, not retried');
        expect(await sdk.pendingDeliveries, 0, reason: 'nothing waits in the queue');
        expect(reports, hasLength(1), reason: '$observed');
        expect(reports.single['level'], 'warning');
        expect((reports.single['tags'] as Map)['section'], 'Api.event');
        // The user stays as it was.
        expect(await sdk.getUserId(), 'rules-uid');
      });
    }

    test('an empty online /event answer is a quiet delivery', () async {
      plainBodies['/event'] = '';
      await sdk.triggerEventNoShow(events: [CustomEvent(type: 'e', name: 'e')], pageContext: ctx());
      expect(paths.where((p) => p == '/event'), hasLength(1));
      expect(observed, isEmpty);
    });
  });
}
