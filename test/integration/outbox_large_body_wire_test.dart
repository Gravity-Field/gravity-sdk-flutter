import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/outbox_disk.dart';

/// A timer that never fires: a server pause stays where it is.
class _InertTimer implements Timer {
  @override
  bool get isActive => true;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

/// Storage that counts queue writes and can refuse them.
class _CountingPrefs extends Prefs {
  _CountingPrefs() : super.forTesting();

  bool refuseWrites = false;
  int writes = 0;

  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    writes++;
    if (refuseWrites) throw StateError('disk full');
    return super.writeOutboxEntry(key, json);
  }
}

/// A loopback server counting requests by path; `/event` gets [eventStatus].
class _Server {
  _Server._(this._server) {
    _server.listen((request) async {
      await utf8.decoder.bind(request).join();
      final path = request.uri.path;
      counts[path] = (counts[path] ?? 0) + 1;
      request.response.statusCode = path == '/event' ? eventStatus : 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'server-uid', 'ses': 'server-ses'},
          'campaigns': <Object>[],
          'data': <Object>[],
        }),
      );
      await request.response.close();
    });
  }

  static Future<_Server> bind() async => _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final Map<String, int> counts = {};
  int eventStatus = 200;

  String get url => 'http://127.0.0.1:${_server.port}';

  int count(String path) => counts[path] ?? 0;

  Future<void> close() => _server.close(force: true);
}

/// Row 12: an event too large for the disk gets one online attempt and is
/// not queued. Row 20: a write the disk refuses gets one online attempt,
/// one more write, and one error per launch.
void main() {
  late _Server server;
  late _CountingPrefs prefs;
  final sdk = GravitySDK.instance;
  final observed = <({String section, Map<String, dynamic> payload})>[];
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final originalJitter = OutboxDispatcher.jitter;
  final originalPrefs = Prefs.instance;
  final originalLifecycleObserver = OutboxDispatcher.lifecycleObserverEnabled;

  OutboxDispatcher outbox() => GravityRepo.instance.outbox;
  PageContext ctx() => const PageContext(type: ContextType.cart, data: [], location: '/cart');

  Future<void> settled() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!outbox().isIdle) {
      if (DateTime.now().isAfter(deadline)) fail('the queue must settle');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> event(String name) async {
    await sdk.triggerEventNoShow(
      events: [CustomEvent(type: 'big', name: name)],
      pageContext: ctx(),
    );
    await settled();
  }

  Iterable<({String section, Map<String, dynamic> payload})> persistReports() =>
      observed.where((r) => r.section == 'OutboxDispatcher.persist');

  Iterable<({String section, Map<String, dynamic> payload})> eventReports() =>
      observed.where((r) => r.section == 'GravityRepo.event');

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = _CountingPrefs();
    Prefs.instance = prefs;
    PackageInfo.setMockInitialValues(
      appName: 'large-body-test',
      packageName: 'ai.gravityfield.largebodytest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'large-ua', id: 'large-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.timerFactory = (_, _) => _InertTimer();
    Api.retryDelays = const [];

    server = await _Server.bind();
    sdk.setOptions(proxyUrl: server.url, offlineQueue: const OfflineQueueSettings());
    await sdk.initialize(apiKey: 'large-key', section: 's', logLevel: LogLevel.none);
  });

  tearDownAll(() async {
    await server.close();
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycleObserver;
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.jitter = originalJitter;
    ErrorReporter.observer = null;
    Prefs.instance = originalPrefs;
  });

  setUp(() async {
    prefs.refuseWrites = false;
    await sdk.clearQueue();
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    await sdk.restoreUserId('large-uid');
    server.counts.clear();
    server.eventStatus = 200;
    prefs.writes = 0;
    observed.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.instance.resetRateLimitForTests();
    ErrorReporter.observer = (section, payload) => observed.add((section: section, payload: payload));
  });

  tearDown(() {
    ErrorReporter.observer = null;
  });

  test('row 12: an oversized event gets exactly one online attempt', () async {
    server.eventStatus = 503;
    await event('x' * 70000);

    expect(server.count('/event'), 1);
    expect(await sdk.pendingDeliveries, 0);
    expect(await readDiskOutbox(), isEmpty);
    expect(prefs.writes, 0, reason: 'an oversized body never reaches the disk');
    final report = persistReports().single.payload;
    expect(report['message'], 'Outbox entry too large to persist');
    expect(report['level'], 'warning');
    expect(eventReports(), hasLength(1), reason: '$observed');
  });

  test('row 12: an oversized event the server takes is delivered', () async {
    await event('x' * 70000);

    expect(server.count('/event'), 1);
    expect(await sdk.pendingDeliveries, 0);
    expect(persistReports(), hasLength(1));
  });

  test('row 20: a refused write gives one online attempt, one more write and one error per launch', () async {
    prefs.refuseWrites = true;
    server.eventStatus = 503;

    await event('first');
    await event('second');

    expect(server.count('/event'), 2, reason: 'one online attempt per event');
    expect(prefs.writes, 4, reason: 'the reservation and one more write per event');
    expect(await readDiskOutbox(), isEmpty);
    final report = observed.where((r) => r.section == 'OutboxStore.write').single.payload;
    expect(report['level'], 'error');
    expect(report['extra'], {'phase': 'reserve', 'description': 'Bad state: disk full'});
    expect(observed.where((r) => r.section == 'OutboxStore.write'), hasLength(1));
    expect(eventReports(), hasLength(1), reason: '$observed');
  });
}
