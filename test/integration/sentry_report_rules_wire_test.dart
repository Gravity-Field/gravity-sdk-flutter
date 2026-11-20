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
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/loopback_http_overrides.dart';

void main() {
  final sdk = GravitySDK.instance;
  late HttpServer server;
  late int deadPort;
  final observed = <String>[];
  final paths = <String>[];
  final originalRetryDelays = Api.retryDelays;
  final originalChooseBatchDelay = GravityRepo.chooseBatchDelay;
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

    final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    deadPort = closed.port;
    await closed.close(force: true);

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      paths.add(request.uri.path);
      final miss = request.uri.path.endsWith('/choose');
      request.response.statusCode = miss ? 404 : 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          miss
              ? {'error': 'campaign not found'}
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
    paths.clear();
    ErrorReporter.observer = (section, payload) => observed.add('$section: ${payload['message']}');
  });

  tearDown(() => ErrorReporter.observer = null);

  tearDownAll(() async {
    await server.close(force: true);
    OutboxDispatcher.lifecycleObserverEnabled = true;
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
}
