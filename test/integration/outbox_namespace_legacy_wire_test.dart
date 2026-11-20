import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/outbox_disk.dart';
import '../support/recording_server.dart';

/// Row 15: a queue 0.26.x stored never carried an address; once migrated it
/// goes to the address current when it is sent.
void main() {
  late RecordingServer server;
  late int deadPort;
  final sdk = GravitySDK.instance;
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;

  final legacyBody = <String, dynamic>{
    'sec': 's',
    'device': {'ua': 'ua', 'id': 'd'},
    'data': [
      {'type': 'legacy', 'eventTime': '2026-11-19T10:00:00.000Z'},
    ],
    'user': {'uid': 'u1', 'ses': 's1'},
    'ctx': {'type': 'CART', 'data': <Object>[], 'location': '/c', 'lng': null},
    'options': {'isReturnCounter': false},
  };

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([
      {
        'v': 1,
        'id': 'legacy-1',
        'kind': 'event',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'attempts': 1,
        'body': legacyBody,
      },
    ]));
    PackageInfo.setMockInitialValues(
      appName: 'legacy-route-test',
      packageName: 'ai.gravityfield.legacyroutetest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'legacy-ua', id: 'legacy-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();
    deadPort = await deadLoopbackPort();
    server = await RecordingServer.bind();
  });

  tearDownAll(() async {
    await server.close();
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
  });

  test('row 15: a migrated 0.26.x entry goes to the current address', () async {
    // The drain start() wakes finds no network: the entry stays queued.
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort');
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    expect(await sdk.pendingDeliveries, 1);

    sdk.setOptions(proxyUrl: server.url);
    await sdk.flushQueue();

    expect(server.events, hasLength(1));
    expect(jsonEncode(server.events.single.body), jsonEncode(legacyBody));
    expect(server.events.single.authorization, 'Bearer key-1');
    expect(await readDiskOutbox(), isEmpty);
  });
}
