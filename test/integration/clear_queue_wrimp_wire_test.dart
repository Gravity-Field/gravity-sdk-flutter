import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/outbox_disk.dart';

/// clearQueue() drops queued events of every namespace, but a modal WRIMP is
/// not a queued event: it keeps the campaign from being shown again until
/// the server confirms it, so the clear leaves it, its retry and its 24 h
/// protection alone. A disabled queue neither stores nor sends events.
void main() {
  late HttpServer server;
  late int deadPort;
  final recorded = <String>[];
  final timers = <InertTimer>[];
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final originalNow = Clock.now;

  Completer<void>? holdEvent;
  Completer<void>? holdEngagement;
  var eventStatus = 200;
  var engagementStatus = 200;

  PageContext ctx() => const PageContext(type: ContextType.cart, data: [], location: '/cart');
  String live() => 'http://127.0.0.1:${server.port}';
  String dead() => 'http://127.0.0.1:$deadPort';
  int count(String path) => recorded.where((p) => p == path).length;

  GravitySDK sdk() => GravitySDK.instance;
  GravityRepo repo() => GravityRepo.instance;
  String scope() => GravityRepo.impressionScope(sdk().section, sdk().user);

  Future<void> waitFor(FutureOr<bool> Function() condition, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<List<Map<String, dynamic>>> diskEvents() async =>
      (await readDiskOutbox()).where((e) => e['kind'] == 'event').toList();

  Future<List<Map<String, dynamic>>> diskWrimp() async =>
      (await readDiskOutbox()).where((e) => e['kind'] == 'engagement').toList();

  Future<bool> queueWrimp(String base, {String campaign = 'campaign'}) => repo().queueModalImpression(
    urls: ['$base/engagement?type=WRIMP&campaign=$campaign'],
    scope: scope(),
    campaignId: campaign,
    user: sdk().user,
    section: sdk().section,
    apiKey: sdk().apiKey,
  );

  Future<void> queueEventOffline(String name) async {
    sdk().setOptions(proxyUrl: dead());
    await sdk().triggerEventNoShow(events: [CustomEvent(type: '$name-v1', name: name)], pageContext: ctx());
    await waitFor(() => !repo().outbox.isDraining, 'the offline attempt must finish');
    sdk().setOptions(proxyUrl: live());
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'clear-wrimp-test',
      packageName: 'ai.gravityfield.clearwrimptest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'clear-wrimp-ua', id: 'clear-wrimp-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    OutboxDispatcher.timerFactory = (_, _) {
      final timer = InertTimer();
      timers.add(timer);
      return timer;
    };

    final placeholder = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    deadPort = placeholder.port;
    await placeholder.close(force: true);

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      final path = request.uri.path;
      recorded.add(path);
      if (path == '/engagement') {
        await holdEngagement?.future;
        request.response.statusCode = engagementStatus;
        await request.response.close();
        return;
      }
      if (path == '/event') await holdEvent?.future;
      if (path == '/event' && eventStatus != 200) {
        request.response.statusCode = eventStatus;
        request.response.write('{"msg":"unavailable"}');
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'user': {'uid': 'uid-clear', 'ses': 'ses-clear'},
        'campaigns': <Object>[],
        'data': <Object>[],
      }));
      await request.response.close();
    });

    await sdk().initialize(apiKey: 'clear-wrimp-key', section: 'clear-wrimp-section');
  });

  tearDownAll(() async {
    await server.close(force: true);
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
  });

  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    holdEvent = null;
    holdEngagement = null;
    eventStatus = 200;
    engagementStatus = 200;
    sdk().setOptions(proxyUrl: live(), offlineQueue: const OfflineQueueSettings());
    await SessionManager.instance.resetSession();
    await repo().outbox.clearAllForTests();
    // A drain the previous test's teardown woke must not land in this one.
    await waitFor(() => !repo().outbox.isDraining, 'the previous queue must settle');
    recorded.clear();
    timers.clear();
  });

  tearDown(() async {
    Clock.now = originalNow;
    holdEvent?.complete();
    holdEngagement?.complete();
    sdk().setOptions(proxyUrl: live(), offlineQueue: const OfflineQueueSettings());
  });

  test('row 13: clearQueue keeps WRIMP and its 24 h protection', () async {
    final t0 = DateTime.now().toUtc();
    Clock.now = () => t0;
    expect(await queueWrimp(dead()), isTrue);
    await queueEventOffline('cleared');
    expect(await diskEvents(), hasLength(1));

    await sdk().clearQueue();

    expect(await sdk().pendingDeliveries, 0);
    expect(await diskEvents(), isEmpty);
    expect(await diskWrimp(), hasLength(1), reason: 'the WRIMP stays on disk for its own retry');
    expect(repo().hasPendingImpression(scope(), 'campaign'), isTrue);
    Clock.now = () => t0.add(const Duration(hours: 23, minutes: 59));
    expect(repo().hasPendingImpression(scope(), 'campaign'), isTrue);
    Clock.now = () => t0.add(const Duration(hours: 24, seconds: 1));
    expect(repo().hasPendingImpression(scope(), 'campaign'), isFalse);
  });

  test('a WRIMP stamped before the device clock was set keeps its protection once the clock is synced', () async {
    // A device without a clock battery boots at 1970 until the network sets it.
    Clock.now = () => DateTime.utc(1970, 1, 1, 0, 5);
    expect(await queueWrimp(dead()), isTrue);
    expect(repo().hasPendingImpression(scope(), 'campaign'), isTrue);

    Clock.now = () => DateTime.utc(2026, 11, 21, 12);

    expect(
      repo().hasPendingImpression(scope(), 'campaign'),
      isTrue,
      reason: 'its 1970 stamp says nothing about its age',
    );
  });

  test('row 13: clearQueue keeps the WRIMP retry going', () async {
    engagementStatus = 503;
    expect(await queueWrimp(live()), isTrue);
    expect(count('/engagement'), 1);
    expect(await diskWrimp(), hasLength(1), reason: 'a failed WRIMP waits for its own retry');

    await sdk().clearQueue();
    engagementStatus = 200;
    await sdk().flushQueue();

    expect(count('/engagement'), 2, reason: 'the retry survives the clear');
    expect(await diskWrimp(), isEmpty);
    expect(repo().hasPendingImpression(scope(), 'campaign'), isFalse);
  });

  test('pendingDeliveries does not count WRIMP', () async {
    expect(await queueWrimp(dead()), isTrue);
    await queueEventOffline('first');
    await queueEventOffline('second');
    expect(await diskEvents(), hasLength(2));
    expect(await diskWrimp(), hasLength(1));

    expect(await sdk().pendingDeliveries, 2);
  });

  test('clearQueue during a WRIMP send still acknowledges it', () async {
    final gate = InAppPresentationGate.instance;
    final request = gate.beginRequest('/clear-wrimp', 1);
    holdEngagement = Completer<void>();
    final delivery = queueWrimp(live());
    await waitFor(() => count('/engagement') == 1, 'the WRIMP must reach the server');

    await sdk().clearQueue();
    expect(await diskWrimp(), hasLength(1), reason: 'the clear does not touch the WRIMP on the wire');
    holdEngagement!.complete();
    holdEngagement = null;

    expect(await delivery, isTrue);
    await waitFor(() async => (await diskWrimp()).isEmpty, 'the delivered WRIMP must leave the disk');
    expect(repo().hasPendingImpression(scope(), 'campaign'), isFalse);
    expect(
      gate.reserve(scope(), 'campaign', request),
      isNull,
      reason: 'the acknowledgement covers a request begun before it',
    );
  });

  test('row 13: clearQueue during an /event send ignores its response and does not re-queue', () async {
    holdEvent = Completer<void>();
    eventStatus = 503;
    final event = sdk().triggerEventNoShow(
      events: [CustomEvent(type: 'held-v1', name: 'held')],
      pageContext: ctx(),
    );
    await waitFor(() => count('/event') == 1, 'the event must reach the server');
    expect(await diskEvents(), hasLength(1), reason: 'the online path reserved it');

    await sdk().clearQueue();
    holdEvent!.complete();
    holdEvent = null;
    await event;
    await waitFor(() => !repo().outbox.isDraining, 'the queue must settle');

    expect(await diskEvents(), isEmpty);
    expect(await sdk().pendingDeliveries, 0);
    expect(timers.where((t) => t.isActive), isEmpty, reason: 'no pause for a queue that is gone');
    expect(repo().outbox.backoffLevel, 0);
  });

  test('row 14: disabled queue keeps stored entries without sending them', () async {
    await queueEventOffline('stored');
    expect(await diskEvents(), hasLength(1));
    recorded.clear();

    sdk().setOptions(offlineQueue: const OfflineQueueSettings(enabled: false));
    await sdk().flushQueue();

    expect(count('/event'), 0);
    expect(await diskEvents(), hasLength(1));
  });

  test('row 14: disabled queue makes exactly one online attempt and stores nothing', () async {
    sdk().setOptions(offlineQueue: const OfflineQueueSettings(enabled: false));
    eventStatus = 503;

    await sdk().triggerEventNoShow(events: [CustomEvent(type: 'once-v1', name: 'once')], pageContext: ctx());
    await waitFor(() => !repo().outbox.isDraining, 'the queue must settle');

    expect(count('/event'), 1);
    expect(await diskEvents(), isEmpty);
  });
}
