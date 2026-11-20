import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_namespace.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/outbox_disk.dart';
import '../support/recording_server.dart';

Map<String, dynamic> _body(String type) => {
  'sec': 's',
  'data': [
    {'type': type, 'name': type},
  ],
  'user': {'uid': 'u-1', 'ses': 'ses-1'},
  'ctx': {'type': 'cart', 'data': <Object>[], 'location': '/cart'},
};

/// Row 15, entries without a namespace: an event saved before initialize()
/// (stored with namespace `''`, or by a build that wrote none) joins the
/// namespace of the first initialize() and is delivered under that key only.
void main() {
  late RecordingServer server;
  late int deadPort;
  final sdk = GravitySDK.instance;
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final createdAt = DateTime.now().toUtc();

  final beforeInitialize = OutboxEntry(
    id: 'before-init',
    kind: OutboxKind.event,
    createdAt: createdAt,
    body: _body('before-init'),
    namespace: '',
    sequence: 1,
  );
  final noNamespace = OutboxEntry(
    id: 'no-ns',
    kind: OutboxKind.event,
    createdAt: createdAt,
    body: _body('no-ns'),
    sequence: 2,
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      beforeInitialize.storageKey: jsonEncode(beforeInitialize.toJson()),
      noNamespace.storageKey: jsonEncode(noNamespace.toJson()),
    });
    PackageInfo.setMockInitialValues(
      appName: 'orphan-test',
      packageName: 'ai.gravityfield.orphantest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'orphan-ua', id: 'orphan-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    deadPort = await deadLoopbackPort();
    server = await RecordingServer.bind();
  });

  tearDownAll(() async {
    await server.close();
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.paceTimerFactory = null;
  });

  test('row 15: events saved before initialize, offline → initialize → network → delivered', () async {
    expect(beforeInitialize.storageKey, '${Prefs.outboxEntryPrefix}:before-init');

    sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort');
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await sdk.flushQueue();
    expect(await sdk.pendingDeliveries, 2, reason: 'offline: both still queued, now in the current namespace');
    final first = outboxNamespace('key-1', 's');
    expect((await readDiskOutbox()).map((e) => (e['id'], e['ns'])), [('before-init', first), ('no-ns', first)]);

    // They belong to the first initialize, not to whichever key comes next.
    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: server.url);
    await sdk.flushQueue();
    expect(server.events, isEmpty);
    expect(await sdk.pendingDeliveries, 0);

    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await sdk.flushQueue();

    expect(server.events.map((r) => ((r.body['data'] as List).single as Map)['type']), ['before-init', 'no-ns']);
    expect(server.events.map((r) => r.authorization), everyElement('Bearer key-1'));
    expect(await sdk.pendingDeliveries, 0);
    expect(await readDiskOutbox(), isEmpty);
  });
}
