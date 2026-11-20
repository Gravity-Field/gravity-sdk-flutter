import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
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

/// A timer that never fires: pauses stay in place until the test lifts them.
class _InertTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

/// Row 8: a queued `/event` answered 2xx with a body that cannot be read is
/// delivered. Row 17: a failure before an anonymous queued event goes out
/// (its session snapshot) is not an attempt of that event.
void main() {
  final sdk = GravitySDK.instance;
  final observed = <String>[];
  final notified = <String?>[];
  late HttpServer server;
  late int deadPort;
  var events = 0;
  var status = 200;
  ContentType? contentType = ContentType.json;
  var responseBody = '';
  final originalRetryDelays = Api.retryDelays;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  const unreadable = 'OutboxDispatcher.response: Deferred /event response unreadable';

  OutboxDispatcher outbox() => GravityRepo.instance.outbox;
  const page = PageContext(type: ContextType.other, data: [], location: '/deferred');

  Future<void> waitFor(bool Function() condition, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Queues one anonymous event while the network is down.
  Future<void> queueOffline(String name) async {
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort');
    final queued = (await readDiskOutbox()).length;
    await sdk.triggerEventNoShow(events: [CustomEvent(type: 'custom-v1', name: name)], pageContext: page);
    await waitFor(() => outbox().isIdle, 'the queue must settle');
    expect(await readDiskOutbox(), hasLength(queued + 1), reason: 'the offline event is queued');
  }

  /// Sends the queue to the server, which answers [code] with [body].
  Future<void> deliver(String body, {int code = 200, ContentType? type}) async {
    status = code;
    responseBody = body;
    contentType = type;
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    await sdk.flushQueue();
    await waitFor(() => outbox().isIdle, 'the queue must settle');
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'deferred-response',
      packageName: 'ai.gravityfield.deferredresponse',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'deferred-ua', id: 'deferred-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, _) => _InertTimer();
    Api.retryDelays = const [];
    deadPort = await deadLoopbackPort();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      if (request.uri.path == '/event') events++;
      request.response.statusCode = status;
      if (contentType != null) request.response.headers.contentType = contentType;
      if (responseBody.isNotEmpty) request.response.write(responseBody);
      await request.response.close();
    });
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort', offlineQueue: const OfflineQueueSettings());
    await sdk.initialize(apiKey: 'key', section: 'section', logLevel: LogLevel.none);
  });

  tearDownAll(() async {
    sdk.setUserIdListener(null);
    ErrorReporter.observer = null;
    GravityRepo.storedUserIdReadOverride = null;
    await server.close(force: true);
    Api.retryDelays = originalRetryDelays;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.lifecycleObserverEnabled = true;
  });

  setUp(() async {
    GravityRepo.storedUserIdReadOverride = null;
    sdk.setUserIdListener(null);
    await sdk.clearQueue();
    SessionManager.instance.resetIdentityQueueForTests();
    await sdk.resetUser();
    events = 0;
    observed.clear();
    notified.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.instance.resetRateLimitForTests();
    ErrorReporter.observer = (section, payload) => observed.add('$section: ${payload['message']}');
  });

  tearDown(() {
    ErrorReporter.observer = null;
  });

  group('row 8: a deferred 2xx with a body that cannot be read counts as delivered', () {
    test('an HTML body labelled application/json', () async {
      await queueOffline('html');
      observed.clear();
      await deliver('<html>gateway</html>', type: ContentType.json);

      expect(events, 1);
      expect(await sdk.pendingDeliveries, 0);
      expect(await readDiskOutbox(), isEmpty);
      expect(outbox().pause, OutboxPause.none);
      expect(observed, [unreadable]);

      await sdk.flushQueue();
      expect(events, 1, reason: 'a delivered event is not sent again');
    });

    test('a body without a JSON Content-Type', () async {
      await queueOffline('plain');
      observed.clear();
      await deliver('not json', type: ContentType.text);

      expect(events, 1);
      expect(await sdk.pendingDeliveries, 0);
      expect(await readDiskOutbox(), isEmpty);
      expect(outbox().pause, OutboxPause.none);
      expect(observed, [unreadable]);

      await sdk.flushQueue();
      expect(events, 1, reason: 'a delivered event is not sent again');
    });

    test('readable JSON without a JSON Content-Type is used as such', () async {
      await queueOffline('untyped');
      observed.clear();
      await deliver(jsonEncode({'user': {'uid': 'untyped-uid', 'ses': 'untyped-ses'}, 'campaigns': <Object>[]}));

      expect(events, 1);
      expect(await sdk.pendingDeliveries, 0);
      expect(observed, isEmpty);
      expect(await sdk.getUserId(), 'untyped-uid');
    });
  });

  test('row 8: an empty 2xx (204) is delivered without a warning', () async {
    await queueOffline('empty');
    observed.clear();
    await deliver('', code: 204);

    expect(events, 1);
    expect(await sdk.pendingDeliveries, 0);
    expect(await readDiskOutbox(), isEmpty);
    expect(outbox().pause, OutboxPause.none);
    expect(observed, isEmpty);
  });

  test('row 8: one warning per launch for unreadable deferred responses', () async {
    await queueOffline('first');
    await deliver('not json', type: ContentType.text);
    await queueOffline('second');
    await deliver('<html></html>', type: ContentType.json);

    expect(events, 2);
    expect(await sdk.pendingDeliveries, 0);
    expect(observed.where((r) => r == unreadable), hasLength(1), reason: '$observed');
  });

  test('row 8: an unreadable deferred response leaves the current user unchanged', () async {
    sdk.setUserIdListener(notified.add);
    await queueOffline('owner');
    expect(await sdk.getUserId(), isNull);

    await deliver('{"user": 5}', type: ContentType.json);

    expect(events, 1);
    expect(await sdk.pendingDeliveries, 0);
    expect(await sdk.getUserId(), isNull);
    expect(SessionManager.instance.sessionId, isNull);
    expect(notified, isEmpty);
    expect(observed, contains(unreadable));

    // The session is still free to be set up by the next response.
    await deliver(jsonEncode({'user': {'uid': 'next-uid', 'ses': 'next-ses'}, 'campaigns': <Object>[], 'data': <Object>[]}), type: ContentType.json);
    await sdk.getContentBySelector(selector: 'next', pageContext: page);
    expect(await sdk.getUserId(), 'next-uid');
  });

  group('row 17', () {
    test('a failure before the anonymous event is sent is not counted', () async {
      await queueOffline('before-send');
      observed.clear();
      GravityRepo.storedUserIdReadOverride = () async => throw StateError('disk');

      await deliver(jsonEncode({'user': {'uid': 'u', 'ses': 's'}, 'campaigns': <Object>[]}));

      expect(events, 0);
      final disk = await readDiskOutbox();
      expect(disk.single['attempts'], 0);
      expect(outbox().pause, OutboxPause.network);
      expect(observed.where((r) => r.startsWith('OutboxDispatcher')), isEmpty, reason: '$observed');
      // An anonymous report resolves its uid before it goes out.
      await waitFor(() => observed.any((r) => r.startsWith('GravityRepo.visit: ')), 'the session failure is reported');
      expect(observed.where((r) => r.startsWith('GravityRepo.visit: ')), [
        'GravityRepo.visit: Bad state: disk',
      ], reason: '$observed');

      // Once per launch: the next pass fails the same way without another report.
      await sdk.flushQueue();
      await waitFor(() => outbox().isIdle, 'the queue must settle');
      expect((await readDiskOutbox()).single['attempts'], 0);
      expect(observed.where((r) => r.startsWith('GravityRepo.visit: ')), hasLength(1), reason: '$observed');
      expect(observed.where((r) => r.startsWith('OutboxDispatcher')), isEmpty, reason: '$observed');
    });

    test('a network failure before the anonymous event is sent is not reported', () async {
      await queueOffline('before-send-network');
      observed.clear();
      GravityRepo.storedUserIdReadOverride = () async =>
          throw DioException(requestOptions: RequestOptions(path: '/visit'), type: DioExceptionType.connectionError);

      await deliver(jsonEncode({'user': {'uid': 'u', 'ses': 's'}, 'campaigns': <Object>[]}));

      expect(events, 0);
      expect((await readDiskOutbox()).single['attempts'], 0);
      expect(outbox().pause, OutboxPause.network);
      expect(observed, isEmpty);
    });

    test('the event goes out once the session is available', () async {
      await queueOffline('later');
      GravityRepo.storedUserIdReadOverride = () async => throw StateError('disk');
      await deliver(jsonEncode({'user': {'uid': 'u', 'ses': 's'}, 'campaigns': <Object>[]}));
      expect(events, 0);

      GravityRepo.storedUserIdReadOverride = null;
      await sdk.flushQueue();
      await waitFor(() => outbox().isIdle, 'the queue must settle');

      expect(events, 1);
      expect(await sdk.pendingDeliveries, 0);
      expect(await sdk.getUserId(), 'u');
      expect(observed.where((r) => r.startsWith('OutboxDispatcher')), isEmpty, reason: '$observed');
    });
  });
}
