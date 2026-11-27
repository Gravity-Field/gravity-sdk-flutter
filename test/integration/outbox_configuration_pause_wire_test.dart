import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/outbox_disk.dart';
import '../support/recording_server.dart';

/// A timer the test fires by hand.
class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback);

  final Duration delay;
  final void Function() callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }
}

/// Row 6: 401/403/404/407/3xx on a queued `/event` pause the whole queue;
/// a new initialize(), a proxyUrl change, flushQueue() and the timer lift it.
void main() {
  late RecordingServer a;
  late RecordingServer b;
  late int deadPort;
  final sdk = GravitySDK.instance;
  final timers = <_ManualTimer>[];
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final originalJitter = OutboxDispatcher.jitter;

  OutboxDispatcher outbox() => GravityRepo.instance.outbox;
  PageContext ctx() => const PageContext(type: ContextType.cart, data: [], location: '/cart');
  String dead() => 'http://127.0.0.1:$deadPort';

  Future<void> waitFor(bool Function() condition, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> settled() => waitFor(() => outbox().isIdle, 'the queue must settle');

  /// Queues one event of the current key while the network is down.
  Future<void> queueOffline(String type) async {
    sdk.setOptions(proxyUrl: dead());
    await sdk.triggerEventNoShow(events: [CustomEvent(type: type, name: type)], pageContext: ctx());
    await settled();
    expect(await sdk.pendingDeliveries, 1, reason: 'the offline event is queued');
  }

  /// The queued event of the current key reaches [server], which answers
  /// [status]: the queue stops for its configuration.
  Future<void> pauseOn(RecordingServer server, int status) async {
    final queued = (await readDiskOutbox()).length;
    server.status = status;
    sdk.setOptions(proxyUrl: server.url);
    await sdk.flushQueue();
    await settled();
    expect(server.events, hasLength(1));
    expect(outbox().pause, OutboxPause.configuration);
    final disk = await readDiskOutbox();
    expect(disk, hasLength(queued), reason: 'kept');
    expect(disk.map((e) => e['attempts']), everyElement(0), reason: 'not counted');
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'configuration-pause-test',
      packageName: 'ai.gravityfield.configurationpausetest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'configuration-ua', id: 'configuration-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.timerFactory = (delay, callback) {
      final timer = _ManualTimer(delay, callback);
      timers.add(timer);
      return timer;
    };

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
    OutboxDispatcher.jitter = originalJitter;
  });

  setUp(() async {
    // Empties every namespace and ends any pause the previous test left.
    await sdk.clearQueue();
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    timers.clear();
    a.recorded.clear();
    b.recorded.clear();
    a.status = 200;
    b.status = 200;
  });

  test('row 6: after a proxyUrl change the retry goes to the new address', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('route');
    await pauseOn(a, 404);

    sdk.setOptions(proxyUrl: b.url);
    await waitFor(() => b.events.length == 1, 'the entry must go to the new address at once');
    await settled();

    expect(a.events, hasLength(1));
    expect(b.events.single.authorization, 'Bearer key-1');
    expect(outbox().pause, OutboxPause.none);
    expect(await sdk.pendingDeliveries, 0);
  });

  test('assigning another proxyUrl lifts the configuration pause and sends to the new address', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('assigned-route');
    await pauseOn(a, 404);

    sdk.proxyUrl = b.url;
    expect(outbox().pause, OutboxPause.none);
    await waitFor(() => b.events.length == 1, 'assignment must wake the queue without flushQueue');
    await settled();

    expect(a.events, hasLength(1));
    expect(b.events.single.authorization, 'Bearer key-1');
    expect(await sdk.pendingDeliveries, 0);
  });

  test('assigning the same proxyUrl keeps the configuration pause and its timer', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('same-assigned-route');
    await pauseOn(a, 401);
    a.status = 200;
    final pauseTimer = timers.lastWhere((t) => t.isActive);
    final until = outbox().pauseUntil;

    sdk.proxyUrl = a.url;
    await pumpEventQueue();

    expect(outbox().pause, OutboxPause.configuration);
    expect(outbox().pauseUntil, until);
    expect(pauseTimer.isActive, isTrue);
    expect(a.events, hasLength(1));
    await sdk.flushQueue();
  });

  test('assigning null removes the proxy and lifts the configuration pause', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('remove-proxy');
    await pauseOn(a, 401);
    final pauseTimer = timers.lastWhere((t) => t.isActive);
    // Keep delivery disabled while the default production route is selected.
    sdk.offlineQueue = const OfflineQueueSettings(enabled: false);
    addTearDown(() => sdk.offlineQueue = const OfflineQueueSettings());

    sdk.proxyUrl = null;

    expect(sdk.proxyUrl, isNull);
    expect(outbox().pause, OutboxPause.none);
    expect(pauseTimer.isActive, isFalse);
    expect(await sdk.pendingDeliveries, 1);
    sdk.setOptions(proxyUrl: b.url);
    sdk.offlineQueue = const OfflineQueueSettings();
    await waitFor(() => b.events.length == 1, 're-enabled delivery must use the new proxy');
    await settled();
    expect(await sdk.pendingDeliveries, 0);
  });

  group('row 6: initialize, proxyUrl change, flushQueue and the timer lift the pause', () {
    setUp(() async {
      await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
      await queueOffline('lift');
      await pauseOn(a, 401);
      a.status = 200;
    });

    tearDown(() async {
      expect(outbox().pause, OutboxPause.none);
      expect(await sdk.pendingDeliveries, 0);
    });

    test('initialize with another key and back', () async {
      await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
      expect(outbox().pause, OutboxPause.none, reason: 'another key ends the pause');
      await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
      await waitFor(() => a.events.length == 2, 'initialize must send the entry at once');
      await settled();
    });

    test('proxyUrl change', () async {
      sdk.setOptions(proxyUrl: b.url);
      await waitFor(() => b.events.length == 1, 'the proxyUrl change must send the entry at once');
      await settled();
      expect(a.events, hasLength(1));
    });

    test('the same proxyUrl again is not a change', () async {
      sdk.setOptions(proxyUrl: a.url);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.events, hasLength(1));
      expect(outbox().pause, OutboxPause.configuration);
      await sdk.flushQueue();
    });

    test('flushQueue', () async {
      await sdk.flushQueue();
      expect(a.events, hasLength(2));
    });

    test('the timer', () async {
      timers.lastWhere((t) => t.isActive).fire();
      await waitFor(() => a.events.length == 2, 'the timer must send the entry');
      await settled();
    });
  });

  test('initialize again with the same key and section keeps the pause and its step', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('same');
    await pauseOn(a, 401);
    final pauseTimer = timers.lastWhere((t) => t.isActive);
    expect(pauseTimer.delay, const Duration(minutes: 1));
    final until = outbox().pauseUntil;

    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await settled();

    expect(a.events, hasLength(1), reason: 'nothing sent');
    expect(outbox().pause, OutboxPause.configuration);
    expect(outbox().pauseUntil, until);
    expect(pauseTimer.isActive, isTrue);

    // The step was kept: the next refusal waits 2 min.
    await sdk.flushQueue();
    expect(a.events, hasLength(2));
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(minutes: 2));
  });

  test('initialize with another key ends the pause, and the ladder continues', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('ladder');
    await pauseOn(a, 401);
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(minutes: 1));

    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    expect(outbox().pause, OutboxPause.none);
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await waitFor(() => a.events.length == 2, 'the key-1 entry must be retried at once');
    await settled();

    expect(outbox().pause, OutboxPause.configuration);
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(minutes: 2));
  });

  test('a proxyUrl change after a network failure sends to the new address at once', () async {
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('network');
    expect(outbox().pause, OutboxPause.network);

    sdk.setOptions(proxyUrl: b.url);
    await waitFor(() => b.events.length == 1, 'the entry must go to the new address without flushQueue');
    await settled();

    expect(outbox().pause, OutboxPause.none);
    expect(await sdk.pendingDeliveries, 0);
  });

  test('initialize with another key during a configuration pause drains the new namespace at once', () async {
    // key-2 has an event waiting on disk.
    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    await queueOffline('k2');
    // key-1 is refused by the server: the whole queue stops.
    await sdk.initialize(apiKey: 'key-1', section: 's', logLevel: LogLevel.none);
    await queueOffline('k1');
    await pauseOn(a, 401);
    a.status = 200;

    await sdk.initialize(apiKey: 'key-2', section: 's', logLevel: LogLevel.none);
    await waitFor(() => a.events.length == 2, 'the key-2 entry must be sent at once');
    await settled();

    expect(a.events.map((r) => r.authorization), ['Bearer key-1', 'Bearer key-2']);
    expect(((a.events.last.body['data'] as List).single as Map)['type'], 'k2');
    expect(outbox().pause, OutboxPause.none);
    expect(await sdk.pendingDeliveries, 0);
    final disk = await readDiskOutbox();
    expect(disk, hasLength(1), reason: 'the key-1 entry stays for its key');
    expect(((disk.single['body'] as Map)['data'] as List).single, containsPair('type', 'k1'));
  });
}
