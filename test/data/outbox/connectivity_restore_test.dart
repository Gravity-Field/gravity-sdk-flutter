import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:gravity_sdk/gravity_sdk.dart' hide Options;
import 'package:gravity_sdk/src/models/external/options.dart' as sdk_options;
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../../support/loopback_http_overrides.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _PausedTimer implements Timer {
  _PausedTimer(this.callback);
  final void Function() callback;
  bool active = true;
  @override
  bool get isActive => active;
  @override
  int get tick => 0;
  @override
  void cancel() => active = false;
  void fire() {
    if (active) {
      active = false;
      callback();
    }
  }
}

void main() {
  late HttpServer server;
  late int deadPort;
  late OutboxStore store;
  late OutboxDispatcher dispatcher;
  late Dio dio;
  var online = false;
  var status = 200;
  var attempts = 0;
  var requests = 0;
  var settings = const OfflineQueueSettings();
  final timers = <_PausedTimer>[];
  final originalTimers = OutboxDispatcher.timerFactory;
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;

  Future<void> until(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready()) {
      if (watch.elapsed > const Duration(seconds: 3)) {
        fail('queue did not advance');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  OutboxEntry entry() => OutboxEntry(
    id: 'offline',
    kind: OutboxKind.event,
    createdAt: DateTime.now().toUtc(),
    body: const {'event': 'offline'},
  );

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, callback) {
      final timer = _PausedTimer(callback);
      timers.add(timer);
      return timer;
    };
    timers.clear();
    online = false;
    status = 200;
    attempts = 0;
    requests = 0;
    settings = const OfflineQueueSettings();
    final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    deadPort = closed.port;
    await closed.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests++;
      await utf8.decoder.bind(request).join();
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'owner', 'ses': 'session'},
          'campaigns': [],
        }),
      );
      await request.response.close();
    });
    dio = Dio();
    store = OutboxStore(prefs: Prefs.forTesting());
    dispatcher = OutboxDispatcher(
      store: store,
      settings: () => settings,
      sender: (entry) async {
        attempts++;
        await dio.post(
          'http://127.0.0.1:${online ? server.port : deadPort}/event',
          data: entry.body,
        );
      },
    );
    await dispatcher.start();
  });
  tearDown(() async {
    for (final timer in timers) {
      timer.cancel();
    }
    dio.close(force: true);
    await server.close(force: true);
    OutboxDispatcher.timerFactory = originalTimers;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
  });

  test(
    'restored connectivity drains offline event without another SDK action',
    () async {
      await dispatcher.enqueue(entry());
      await until(() => dispatcher.backoffLevel > 0);
      expect(attempts, 1);
      expect(requests, 0);
      expect(store.snapshot(), hasLength(1));
      online = true;
      // A application hook is the only action after network restore;
      // the backoff timer is inert, no successful request/flush/lifecycle poke.
      dispatcher.notifyNetworkAvailable();
      await until(() => store.snapshot().isEmpty);
      expect(requests, 1);
      expect(attempts, 2);
      expect(timers.first.isActive, isFalse);
    },
  );
  test(
    'without hook network restoration alone does not pierce backoff',
    () async {
      await dispatcher.enqueue(entry());
      await until(() => dispatcher.backoffLevel > 0);
      online = true;
      // No hook: merely changing network state preserves the existing timer.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(attempts, 1);
      expect(store.snapshot(), hasLength(1));
    },
  );
  test('repeated network hooks coalesce to one drain', () async {
    await dispatcher.enqueue(entry());
    await until(() => dispatcher.backoffLevel > 0);
    online = true;
    for (var i = 0; i < 100; i++) {
      dispatcher.notifyNetworkAvailable();
    }
    await until(() => store.snapshot().isEmpty);
    expect(requests, 1);
    expect(attempts, 2);
  });
  test('network restoration preserves a pause after HTTP 503', () async {
    online = true;
    status = 503;
    await dispatcher.enqueue(entry());
    await until(() => dispatcher.backoffLevel > 0);
    status = 200;
    dispatcher.notifyNetworkAvailable();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(attempts, 1);
    expect(timers.first.isActive, isTrue);
    timers.first.fire();
    await until(() => store.snapshot().isEmpty);
    expect(requests, 2);
  });
  test('without hook timer recovery remains available', () async {
    await dispatcher.enqueue(entry());
    await until(() => dispatcher.backoffLevel > 0);
    // Without a hook the existing timer still resumes delivery.
    online = true;
    timers.first.fire();
    await until(() => store.snapshot().isEmpty);
    expect(requests, 1);
  });
  test(
    'repeated start and connectivity keep a disabled ordinary queue paused',
    () async {
      await dispatcher.enqueue(entry());
      await until(() => dispatcher.backoffLevel > 0);
      settings = const OfflineQueueSettings(enabled: false);
      await dispatcher.start();
      online = true;
      dispatcher.notifyNetworkAvailable();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(attempts, 1);
      expect(store.snapshot(), hasLength(1));
    },
  );
  test(
    'connectivity wakes mandatory modal retry when ordinary buffering is disabled',
    () async {
      settings = const OfflineQueueSettings(enabled: false);
      online = true;
      await dispatcher.enqueue(
        OutboxEntry(
          id: 'modal',
          kind: OutboxKind.engagement,
          createdAt: DateTime.now().toUtc(),
          body: {
            'modalImpression': true,
            'retryAt': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
            'retryOnNetworkRestore': true,
          },
        ),
      );
      expect(attempts, 0);
      dispatcher.notifyNetworkAvailable();
      await until(() => store.snapshot().isEmpty);
      expect(requests, 1);
    },
  );
  test(
    'SDK notifyNetworkAvailable resumes a queued event without flush or another event',
    () async {
      PackageInfo.setMockInitialValues(
        appName: 'network-hook',
        packageName: 'test.network.hook',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      DeviceUtils.instance.debugDevice = const Device(
        userAgent: 'network-hook',
        id: 'network-hook',
      );
      final oldRetry = Api.retryDelays;
      Api.retryDelays = const [];
      final sdk = GravitySDK.instance;
      try {
        await sdk.initialize(
          apiKey: 'local',
          section: 'local',
          logLevel: LogLevel.none,
        );
        sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort');
        try {
          await GravityRepo.instance.event(
            customUser: const User(uid: 'owner', ses: 'session'),
            events: [CustomEvent(type: 'custom', name: 'offline')],
            pageContext: const PageContext(
              type: ContextType.other,
              data: [],
              location: '/network-hook',
            ),
            options: const sdk_options.Options(),
          );
        } on DioException catch (_) {}
        await until(() => timers.any((t) => t.isActive));
        expect(await sdk.pendingDeliveries, 1);
        sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
        for (var i = 0; i < 100; i++) {
          sdk.notifyNetworkAvailable();
        }
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (await sdk.pendingDeliveries != 0) {
          if (DateTime.now().isAfter(deadline)) {
            fail('public hook did not resume queue');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(requests, 1);
      } finally {
        Api.retryDelays = oldRetry;
      }
    },
  );
}
