import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/version.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wire-level: the /event body keeps the 0.26.2 format. The only allowed
/// difference is that `ctx` no longer carries top-level keys whose value is
/// null.
void main() {
  late HttpServer server;
  final recorded = <({String path, Map<String, dynamic> body})>[];
  final originalRetryDelays = Api.retryDelays;
  final originalNow = Clock.now;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'compat-test',
      packageName: 'ai.gravityfield.compattest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'compat-ua', id: 'compat-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
      recorded.add((path: request.uri.path, body: body));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'user': {'uid': 'compat-uid', 'ses': 'compat-ses'},
        'campaigns': <Object>[],
        'data': <Object>[],
      }));
      await request.response.close();
    });

    await GravitySDK.instance.initialize(apiKey: 'compat-key', section: 'compat-section');
  });

  tearDownAll(() async {
    await server.close(force: true);
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
  });

  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    recorded.clear();
    Clock.now = () => DateTime.utc(2026, 11, 20, 9, 30);
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    await SessionManager.instance.resetSession();
  });

  tearDown(() {
    Clock.now = originalNow;
  });

  test('event body matches the 0.26.2 wire format except null ctx keys', () async {
    await GravitySDK.instance.restoreUserId('compat-uid');
    await GravitySDK.instance.triggerEventNoShow(
      events: [CustomEvent(type: 'compat-v1', name: 'compat')],
      pageContext: const PageContext(type: ContextType.cart, data: ['sku-1'], location: '/cart'),
    );

    final body = recorded.singleWhere((r) => r.path == '/event').body;
    expect(body.keys.toList(), ['sec', 'device', 'data', 'user', 'ctx', 'options']);
    expect(body['sec'], 'compat-section');
    expect(body['device'], {'ua': 'compat-ua', 'id': 'compat-device'});
    expect(body['user'], {'uid': 'compat-uid'});
    expect(body['options'], {
      'isReturnCounter': false,
      'isReturnUserInfo': false,
      'isReturnAnalyticsMetadata': false,
      'isImplicitPageview': false,
      'isImplicitImpression': true,
      'isBuildEngagementUrl': true,
    });
    expect(body['data'], [
      {'type': 'compat-v1', 'name': 'compat', 'eventTime': '2026-11-20T09:30:00.000Z'},
    ]);
    expect(body['ctx'], {
      'type': 'CART',
      'data': ['sku-1'],
      'location': '/cart',
      'attributes': {
        'app_version': '1.0.0+1',
        'sdk_version': packageVersion,
        'app_platform': Platform.isIOS ? 'iOS' : Platform.operatingSystem,
      },
    });
  });

  test('ctx keeps non-null optional fields', () async {
    await GravitySDK.instance.restoreUserId('compat-uid');
    await GravitySDK.instance.triggerEventNoShow(
      events: [CustomEvent(type: 'compat-v1', name: 'compat')],
      pageContext: const PageContext(
        type: ContextType.cart,
        data: ['sku-1'],
        location: '/cart',
        lng: 'ru',
        pageNumber: 2,
        referrer: '/home',
        utm: {'source': 'push'},
      ),
    );

    final ctx = recorded.singleWhere((r) => r.path == '/event').body['ctx'] as Map<String, dynamic>;
    expect(ctx, containsPair('lng', 'ru'));
    expect(ctx, containsPair('pageNumber', 2));
    expect(ctx, containsPair('referrer', '/home'));
    expect(ctx, containsPair('utm', {'source': 'push'}));
  });
}
