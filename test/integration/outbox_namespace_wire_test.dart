import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_namespace.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/loopback_http_overrides.dart';
import '../support/outbox_disk.dart';
import '../support/recording_server.dart';

/// Row 15: the queue belongs to a namespace of api key and section; the
/// address is the route, taken when the entry is sent.
void main() {
  late RecordingServer a;
  late RecordingServer b;
  late int deadPort;
  final sdk = GravitySDK.instance;
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final originalNow = Clock.now;

  PageContext ctx() => const PageContext(type: ContextType.cart, data: [], location: '/cart');
  String dead() => 'http://127.0.0.1:$deadPort';

  Future<void> queueOffline(String type) async {
    sdk.setOptions(proxyUrl: dead());
    await sdk.triggerEventNoShow(events: [CustomEvent(type: type, name: type)], pageContext: ctx());
    expect(await sdk.pendingDeliveries, 1, reason: 'the offline event is queued');
  }

  Completer<void> holdDeviceRead(Completer<void> reached) {
    final deviceUtils = DeviceUtils.instance;
    final originalDevice = deviceUtils.debugDevice;
    final originalUserAgent = deviceUtils.userAgentCache;
    deviceUtils.debugDevice = null;
    deviceUtils.userAgentCache = null;
    final hold = Completer<void>();
    const channel = MethodChannel('ua_client_hints');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getInfo');
      if (!reached.isCompleted) reached.complete();
      await hold.future;
      return {
        'appName': 'namespace-test',
        'version': '1.0.0',
        'platform': 'Android',
        'platformVersion': '16',
        'model': 'fixture',
        'brand': 'fixture',
        'device': 'fixture',
        'architecture': 'arm64',
        'appVersion': '1.0.0',
        'packageName': 'ai.gravityfield.namespacetest',
        'buildNumber': '1',
        'mobile': true,
      };
    });
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
      messenger.setMockMethodCallHandler(channel, null);
      deviceUtils.debugDevice = originalDevice;
      deviceUtils.userAgentCache = originalUserAgent;
    });
    return hold;
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'namespace-test',
      packageName: 'ai.gravityfield.namespacetest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'namespace-ua', id: 'namespace-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();

    deadPort = await deadLoopbackPort();
    a = await RecordingServer.bind();
    b = await RecordingServer.bind();

    sdk.setOptions(proxyUrl: dead(), offlineQueue: const OfflineQueueSettings());
    await sdk.initialize(apiKey: 'key-0', section: 's', logLevel: LogLevel.none);
  });

  tearDownAll(() async {
    await a.close();
    await b.close();
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
  });

  setUp(() async {
    Clock.now = originalNow;
    // Empties every namespace, whichever key the previous test ended with.
    await sdk.clearQueue();
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    a.recorded.clear();
    b.recorded.clear();
    a.status = 200;
    b.status = 200;
  });

  tearDown(() => Clock.now = originalNow);

  test('row 15: entries of another key are not sent with the new key', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('k1');

    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);
    await sdk.flushQueue();

    expect(a.events, isEmpty);
    expect(await sdk.pendingDeliveries, 0, reason: 'counts the current namespace only');
    expect(await readDiskOutbox(), hasLength(1), reason: 'kept on disk');
  });

  test('row 15: a section change isolates the queue the same way', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's1', logLevel: LogLevel.none);
    await queueOffline('s1');

    await sdk.initialize(apiKey: 'key-1', section: 's2', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);
    await sdk.flushQueue();

    expect(a.events, isEmpty);
    expect(await sdk.pendingDeliveries, 0);
    expect(await readDiskOutbox(), hasLength(1));
  });

  test('row 15: returning to the original key sends its entries', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('k1');
    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);
    await sdk.flushQueue();
    expect(a.events, isEmpty);

    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    expect(await sdk.pendingDeliveries, 1);
    await sdk.flushQueue();

    expect(a.events, hasLength(1));
    expect(a.events.single.authorization, 'Bearer key-1');
    expect(((a.events.single.body['data'] as List).single as Map)['type'], 'k1');
    expect(await sdk.pendingDeliveries, 0);
    expect(await readDiskOutbox(), isEmpty);
  });

  test('row 15: foreign entries expire by TTL', () async {
    final start = DateTime.utc(2026, 11, 20, 12);
    Clock.now = () => start;
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('k1');
    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);

    Clock.now = () => start.add(const Duration(days: 7, seconds: 1));
    await sdk.flushQueue();

    expect(await readDiskOutbox(), isEmpty);
    expect(a.events, isEmpty);
  });

  test('row 15: a queued entry goes to the proxyUrl current at send time', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);
    // An identified session, so the stored body is sent as it is.
    await sdk.trackViewNoShow(pageContext: ctx());
    a.status = 503;
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'route', name: 'route')], pageContext: ctx());
    expect(a.events, hasLength(1));
    expect(await sdk.pendingDeliveries, 1, reason: 'the 503 left it queued');
    final stored = (await readDiskOutbox()).single['body'];

    sdk.setOptions(proxyUrl: b.url);
    await sdk.flushQueue();

    expect(a.events, hasLength(1), reason: 'the retry does not go to the address it was written under');
    expect(b.events, hasLength(1));
    expect(jsonEncode(b.events.single.body), jsonEncode(stored));
    expect(b.events.single.authorization, 'Bearer key-1');
    expect(await sdk.pendingDeliveries, 0);
  });

  test('row 15: an online event waiting for its session keeps its original API key and section', () async {
    await sdk.initialize(apiKey: 'k1', section: 's1', logLevel: LogLevel.none);
    sdk.setOptions(proxyUrl: a.url);
    final gate = Completer<void>();
    a.holdVisit = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
      a.holdVisit = null;
    });

    final view = sdk.trackViewNoShow(pageContext: ctx());
    while (!a.recorded.any((r) => r.path == '/visit')) {
      await pumpEventQueue();
    }
    final event = sdk.triggerEventNoShow(
      events: [CustomEvent(type: 'waiting', name: 'waiting')],
      pageContext: ctx(),
    );
    await pumpEventQueue();
    expect(await sdk.pendingDeliveries, 1, reason: 'the online event is reserved while waiting for the session');
    expect((await readDiskOutbox()).single['body'], containsPair('sec', 's1'));
    expect(a.events, isEmpty, reason: 'the session gate holds the event before HTTP');

    await sdk.initialize(apiKey: 'k2', section: 's2', logLevel: LogLevel.none);
    gate.complete();
    await Future.wait([view, event]);

    expect(sdk.apiKey, 'k2');
    expect(sdk.section, 's2');
    expect(a.events, hasLength(1));
    expect(a.events.single.authorization, 'Bearer k1');
    expect(a.events.single.body['sec'], 's1');
    expect(((a.events.single.body['data'] as List).single as Map)['type'], 'waiting');
    expect(await readDiskOutbox(), isEmpty, reason: 'the online delivery completes its original reservation');
  });

  for (final status in [200, 503]) {
    test('an event keeps its key, section and namespace when initialize runs during device lookup (HTTP $status)',
        () async {
      await sdk.initialize(apiKey: 'k1', section: 's1', logLevel: LogLevel.none);
      await sdk.restoreUserId('original-user');
      sdk.setOptions(proxyUrl: a.url);
      a.status = status;
      final reached = Completer<void>();
      final deviceRead = holdDeviceRead(reached);
      final event = sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'device-wait', name: 'device-wait')],
        pageContext: ctx(),
      );
      await reached.future.timeout(const Duration(seconds: 5));
      expect(a.events, isEmpty);
      expect(await readDiskOutbox(), isEmpty, reason: 'the body is still waiting for the device');

      await sdk.initialize(apiKey: 'k2', section: 's2', logLevel: LogLevel.none);
      deviceRead.complete();
      await event;

      expect(a.events.map((r) => (r.authorization, r.body['sec'])), [('Bearer k1', 's1')]);
      if (status == 200) {
        expect(await readDiskOutbox(), isEmpty);
        return;
      }
      final disk = await readDiskOutbox();
      expect(disk, hasLength(1));
      expect(disk.single['ns'], outboxNamespace('k1', 's1'));
      expect(disk.single['body'], containsPair('sec', 's1'));
      expect(await sdk.pendingDeliveries, 0, reason: 'the failed event belongs to the original namespace');

      a.status = 200;
      await sdk.flushQueue();
      expect(a.events, hasLength(1), reason: 'the new key must never replay the old body');
      expect(await readDiskOutbox(), hasLength(1));
      await sdk.initialize(apiKey: 'k1', section: 's1', logLevel: LogLevel.none);
      await sdk.flushQueue();
      expect(a.events.map((r) => (r.authorization, r.body['sec'])), [
        ('Bearer k1', 's1'),
        ('Bearer k1', 's1'),
      ]);
      expect(await readDiskOutbox(), isEmpty);
    });
  }

  test('row 15: an initialize() while a queued event waits for its session does not send it with the new key',
      () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('anon');
    expect(((await readDiskOutbox()).single['body'] as Map)['user'], isEmpty, reason: 'anonymous');

    // A page view starts the session; its /visit hangs.
    a.holdVisit = Completer<void>();
    sdk.setOptions(proxyUrl: a.url);
    final view = sdk.trackViewNoShow(pageContext: ctx());
    while (!a.recorded.any((r) => r.path == '/visit')) {
      await pumpEventQueue();
    }
    // The queued event waits for that session.
    final flush = sdk.flushQueue();
    await pumpEventQueue();
    expect(a.events, isEmpty);

    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    a.holdVisit!.complete();
    await view;
    await flush;

    expect(a.events.where((r) => r.authorization == 'Bearer key-2'), isEmpty);
    expect(a.events, isEmpty, reason: 'the drain stopped');
    final disk = await readDiskOutbox();
    expect(disk, hasLength(1), reason: 'kept for its key');
    expect(disk.single['attempts'], 0, reason: 'not an attempt');
    expect(((disk.single['body'] as Map)['user'] as Map)['uid'], isNull, reason: 'no identity of the key-2 session');

    // Its own key sends it.
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await sdk.flushQueue();
    expect(a.events.single.authorization, 'Bearer key-1');
    expect(await readDiskOutbox(), isEmpty);
  });
}
