import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../support/inert_timer.dart';
import '../support/outbox_disk.dart';

void main() {
  final sdk = GravitySDK.instance;
  late HttpServer server;
  late DateTime now;
  final requests = <String>[];
  final paths = <String>[];
  final reports = <Map<String, dynamic>>[];
  final refused = <String>{};
  final heldReplies = <String, Completer<void>>{};
  var refusalStatus = 403;
  final originalNow = Clock.now;
  final originalTimer = OutboxDispatcher.timerFactory;
  final originalPace = OutboxDispatcher.paceTimerFactory;
  final originalJitter = OutboxDispatcher.jitter;
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
  final originalRetry = Api.retryDelays;

  OutboxDispatcher outbox() => GravityRepo.instance.outbox;
  PageContext ctx({bool large = false}) => PageContext(
    type: ContextType.cart,
    data: [],
    location: large ? List.filled(70000, 'x').join() : '/cart',
  );

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('wire request or queue did not settle');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> event(String name, {bool large = false}) async {
    now = now.add(const Duration(milliseconds: 1));
    await sdk.triggerEventNoShow(
      events: [CustomEvent(type: name, name: name)],
      pageContext: ctx(large: large),
    );
    await waitFor(() => outbox().isIdle);
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'configuration-probe-test',
      packageName: 'ai.gravityfield.configurationprobetest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'probe-ua',
      id: 'probe-device',
    );
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    OutboxDispatcher.jitter = () => 0.5;
    Api.retryDelays = const [];
    now = DateTime.utc(2026, 11, 27, 12);
    Clock.now = () => now;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
      paths.add(request.uri.path);
      var status = 200;
      Completer<void>? held;
      if (request.uri.path == '/event') {
        final name = ((body['data'] as List).single as Map)['type'] as String;
        requests.add(name);
        status = refused.contains(name) ? refusalStatus : 200;
        held = heldReplies[name];
      }
      now = now.add(const Duration(seconds: 1));
      if (held != null) await held.future;
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'probe-uid', 'ses': 'probe-ses'},
          'campaigns': <Object>[],
          'data': <Object>[],
        }),
      );
      await request.response.close();
    });
    sdk.setOptions(
      proxyUrl: 'http://127.0.0.1:${server.port}',
      offlineQueue: const OfflineQueueSettings(),
    );
    await sdk.initialize(
      apiKey: 'probe-key',
      section: 'probe-section',
      logLevel: LogLevel.none,
    );
  });

  setUp(() async {
    // Release each previous test's reservation/history before clearing the
    // singleton, so transport tests do not depend on the reset implementation.
    for (final entry in outbox().snapshot) {
      await outbox().discard(entry.id);
    }
    await sdk.clearQueue();
    await outbox().clearAllForTests();
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    sdk.offlineQueue = const OfflineQueueSettings();
    requests.clear();
    paths.clear();
    reports.clear();
    refused.clear();
    heldReplies.clear();
    refusalStatus = 403;
    ErrorReporter.sendOverride = reports.add;
  });

  tearDown(() {
    for (final held in heldReplies.values) {
      if (!held.isCompleted) held.complete();
    }
  });

  tearDownAll(() async {
    ErrorReporter.sendOverride = null;
    await server.close(force: true);
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimer;
    OutboxDispatcher.paceTimerFactory = originalPace;
    OutboxDispatcher.jitter = originalJitter;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
    Api.retryDelays = originalRetry;
  });

  for (final mode in ['buffered', 'disabled', 'too_large', 'evicted']) {
    test('T22 wire_late_${mode}_success_keeps_the_configuration_pause_and_event', () async {
      await event('warm');
      requests.clear();
      if (mode == 'disabled') sdk.offlineQueue = const OfflineQueueSettings(enabled: false);
      if (mode == 'evicted') sdk.offlineQueue = const OfflineQueueSettings(maxEntries: 1);
      final reply = heldReplies['N'] = Completer<void>();
      final sentAt = now;
      final sending = sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'N', name: 'N')],
        pageContext: ctx(large: mode == 'too_large'),
      );
      await waitFor(() => requests.contains('N'));
      if (mode == 'disabled') sdk.offlineQueue = const OfflineQueueSettings();
      refused.add('A');
      await sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'A', name: 'A')],
        pageContext: ctx(),
      );
      expect(outbox().pause, OutboxPause.configuration);
      expect(outbox().snapshot, hasLength(mode == 'buffered' ? 2 : 1));
      final until = outbox().pauseUntil;
      reply.complete();
      await sending;
      await waitFor(() => outbox().isIdle);
      expect(requests, ['N', 'A']);
      expect(outbox().pause, OutboxPause.configuration);
      expect(outbox().pauseUntil, until);
      expect(outbox().lastEventDeliveredAt, sentAt);
      now = until!;
      await sdk.flushQueue();
      expect(requests, ['N', 'A', 'A']);
      expect(outbox().pause, OutboxPause.configuration);
      expect(outbox().pauseUntil!.difference(now), const Duration(minutes: 2));
      expect(await sdk.pendingDeliveries, 1);
      expect(((outbox().snapshot.single.body!['data'] as List).single as Map)['type'], 'A');
      expect(reports.where((r) => (r['extra'] as Map?)?['reason'] == 'HTTP 403'), isEmpty);
    });
  }

  test('D36 wire_out_of_order_successes_keep_the_latest_send_time', () async {
    await event('warm');
    final reply = heldReplies['N'] = Completer<void>();
    final sending = sdk.triggerEventNoShow(
      events: [CustomEvent(type: 'N', name: 'N')], pageContext: ctx(),
    );
    await waitFor(() => requests.contains('N'));
    final newerSentAt = now;
    await sdk.triggerEventNoShow(
      events: [CustomEvent(type: 'M', name: 'M')], pageContext: ctx(),
    );
    expect(outbox().lastEventDeliveredAt, newerSentAt);
    reply.complete();
    await sending;
    await waitFor(() => outbox().isIdle);
    expect(outbox().lastEventDeliveredAt, newerSentAt);
  });

  test('T6 online_refusal_queues_with_mark_and_keeps_running_pause', () async {
    refused.addAll(['A', 'N']);
    await event('A');
    final until = outbox().pauseUntil;
    await event('N');
    expect(requests, ['A', 'N']);
    expect(await sdk.pendingDeliveries, 2);
    expect(outbox().pause, OutboxPause.configuration);
    expect(outbox().pauseUntil, until);
    expect(
      reports.where((r) => (r['tags'] as Map)['outcome'] == 'configuration'),
      hasLength(1),
    );
    expect(
      reports.where((r) => (r['extra'] as Map?)?['reason'] == 'HTTP 403'),
      isEmpty,
    );
    // Both online refusals must be marked: queued C probes ahead of A and N.
    final stored = outbox().snapshot.first;
    await outbox().enqueue(
      OutboxEntry(
        id: 'C',
        kind: OutboxKind.event,
        createdAt: now,
        namespace: stored.namespace,
        body: {
          ...stored.body!,
          'data': [
            {'type': 'C', 'name': 'C'},
          ],
        },
      ),
    );
    now = now.add(const Duration(milliseconds: 1));
    await sdk.flushQueue();
    await waitFor(() => outbox().isIdle);
    expect(requests, ['A', 'N', 'C', 'A', 'N']);
    expect(outbox().pause, OutboxPause.none);
    expect(await readDiskOutbox(), isEmpty);
  });

  test(
    'T6 online_delivery_ends_configuration_pause_and_drain_convicts_A',
    () async {
      refused.add('A');
      await event('A');
      expect(outbox().pause, OutboxPause.configuration);
      await event('N');
      expect(requests, ['A', 'N', 'A']);
      expect(outbox().pause, OutboxPause.none);
      expect(await sdk.pendingDeliveries, 0);
      expect(await readDiskOutbox(), isEmpty);
      final drops = reports.where(
        (r) => (r['extra'] as Map?)?['reason'] == 'HTTP 403',
      );
      expect(drops.single['extra'], containsPair('count', 1));
    },
  );

  for (final mode in ['disabled', 'too_large']) {
    test('unqueued_${mode}_event_success_is_evidence', () async {
      refused.add('A');
      await event('A');
      if (mode == 'disabled') sdk.offlineQueue = const OfflineQueueSettings(enabled: false);
      await event('N', large: mode == 'too_large');
      expect(outbox().pause, OutboxPause.none);
      if (mode == 'disabled') {
        expect(await sdk.pendingDeliveries, 1);
        sdk.offlineQueue = const OfflineQueueSettings();
        await waitFor(() => outbox().isIdle);
      }
      expect(requests, ['A', 'N', 'A']);
      expect(await sdk.pendingDeliveries, 0);
      expect(await readDiskOutbox(), isEmpty);
    });
  }

  test(
    'unqueued_refusal_sets_no_pause_and_cannot_poison_the_next_event',
    () async {
      sdk.offlineQueue = const OfflineQueueSettings(enabled: false);
      refused.add('N');
      await event('N');
      expect(outbox().pause, OutboxPause.none);
      expect(await readDiskOutbox(), isEmpty);
      sdk.offlineQueue = const OfflineQueueSettings();
      refused.add('A');
      await event('A');
      expect(outbox().pause, OutboxPause.configuration);
      expect(await sdk.pendingDeliveries, 1);
    },
  );

  test('T4 actual_visit_and_choose_success_are_not_event_evidence', () async {
    refused.add('A');
    await event('A');
    await GravityRepo.instance.visit(
      pageContext: ctx(),
      options: const Options(),
    );
    await sdk.getContentBySelector(selector: 'probe', pageContext: ctx());
    await waitFor(() => outbox().isIdle);
    expect(paths, contains('/visit'));
    expect(paths, contains('/choose'));
    await sdk.flushQueue();
    expect(requests, ['A', 'A']);
    expect(outbox().pause, OutboxPause.configuration);
    expect(await sdk.pendingDeliveries, 1);
    expect(
      reports.where((r) => (r['extra'] as Map?)?['reason'] == 'HTTP 403'),
      isEmpty,
    );
  });

  test('T17 wire_online_delivery_ends_server_pause', () async {
    refusalStatus = 500;
    refused.add('A');
    await event('A');
    expect(outbox().pause, OutboxPause.server);
    await event('N');
    expect(requests, ['A', 'N', 'A']);
    expect(outbox().pause, OutboxPause.none);
    expect(outbox().snapshot.single.attempts, 2);
    expect(outbox().personalRetryTimes.keys, [outbox().snapshot.single.id]);
    expect(reports.where((r) => (r['tags'] as Map)['outcome'] == 'server_error'), hasLength(1));
  });

  for (final status in [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]) {
    test('wire_overload_${status}_survives_an_online_event_delivery', () async {
      refusalStatus = status;
      refused.add('A');
      await event('A');
      final until = outbox().pauseUntil;
      await event('N');
      expect(requests, ['A', 'N']);
      expect(outbox().pause, OutboxPause.server);
      expect(outbox().pauseUntil, until);
      expect(outbox().refusalMarkCount, 0);
      expect(outbox().personalRetryTimes, isEmpty);
      expect(outbox().snapshot.single.attempts, 1);
      refused.clear();
      await sdk.flushQueue();
      expect(requests, ['A', 'N', 'A']);
      expect(await sdk.pendingDeliveries, 0);
    });
  }

  test('T21 wire_overload_during_configuration_pause_is_not_lifted_by_an_event', () async {
    refused.add('A');
    await event('A');
    final until = outbox().pauseUntil;
    refusalStatus = 503;
    refused.add('N');
    await event('N');
    await event('M');
    expect(requests, ['A', 'N', 'M']);
    expect(outbox().pause, OutboxPause.configuration);
    expect(outbox().pauseUntil, until);
    expect(outbox().refusalMarkCount, 1);
    refused.clear();
    await sdk.flushQueue();
    expect(requests, ['A', 'N', 'M', 'N', 'A']);
    expect(outbox().pause, OutboxPause.none);
    expect(await sdk.pendingDeliveries, 0);
  });

  test('T20 wire_overload_flips_a_per_event_pause', () async {
    refusalStatus = 500;
    refused.add('A');
    await event('A');
    final until = outbox().pauseUntil;
    refusalStatus = 503;
    refused.add('N');
    await event('N');
    await event('good');
    expect(requests, ['A', 'N', 'good']);
    expect(outbox().pause, OutboxPause.server);
    expect(outbox().pauseUntil, until);
    expect(outbox().refusalMarkCount, 1);
    refused.clear();
    await sdk.flushQueue();
    expect(outbox().pause, OutboxPause.none);
    expect(await sdk.pendingDeliveries, 0);
  });
}
