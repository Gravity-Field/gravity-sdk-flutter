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
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../support/outbox_disk.dart';
import '../support/recording_server.dart' show deadLoopbackPort;

class _ThrowingOutboxDisk extends InMemorySharedPreferencesStore {
  _ThrowingOutboxDisk() : super.empty();

  bool failNextWrite = false;
  int entryWrites = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (isOutboxEntryKey(key)) {
      entryWrites++;
      if (failNextWrite) {
        failNextWrite = false;
        throw StateError('SharedPreferences entry write failed');
      }
    }
    return super.setValue(valueType, key, value);
  }
}

class _ClearThenFailEvent extends CustomEvent {
  _ClearThenFailEvent(this.onSerialize) : super(type: 'local-failure', name: 'local-failure');

  final void Function() onSerialize;

  @override
  Map<String, dynamic> toJson() {
    onSerialize();
    throw StateError('local event serialization failed');
  }
}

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

/// A loopback server counting requests by path. `/event` gets [eventStatus]
/// and [eventHeaders]; everything else gets 200.
class _Server {
  _Server._(this._server) {
    _server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      final path = request.uri.path;
      counts[path] = (counts[path] ?? 0) + 1;
      if (path == '/event') eventBodies.add(raw);
      if (path == '/event' && disconnectEvent) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      final status = path == '/event' ? eventStatus : 200;
      if (path == '/event') await holdEvent?.future;
      final delay = eventDelay;
      if (path == '/event' && delay != null) await Future<void>.delayed(delay);
      request.response.statusCode = status;
      if (path == '/event') eventHeaders.forEach(request.response.headers.set);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'user': {'uid': 'server-uid', 'ses': 'server-ses'},
        'campaigns': <Object>[],
        'data': <Object>[],
      }));
      await request.response.close();
    });
  }

  static Future<_Server> bind() async => _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final Map<String, int> counts = {};
  final List<String> eventBodies = [];
  int eventStatus = 200;
  Map<String, String> eventHeaders = {};
  Completer<void>? holdEvent;
  Duration? eventDelay;
  bool disconnectEvent = false;

  String get url => 'http://127.0.0.1:${_server.port}';

  int count(String path) => counts[path] ?? 0;

  void reset() {
    counts.clear();
    eventBodies.clear();
    eventStatus = 200;
    eventHeaders = {};
    holdEvent = null;
    eventDelay = null;
    disconnectEvent = false;
  }

  Future<void> close() => _server.close(force: true);
}

/// Row 2: an online `/event` answered 5xx/408 is sent once, then waits in the
/// queue behind a server pause. Rows 4, 6 and 7 on the online path.
void main() {
  late _Server a;
  late _Server b;
  late int deadPort;
  late _ThrowingOutboxDisk disk;
  late SharedPreferencesStorePlatform originalPlatform;
  final sdk = GravitySDK.instance;
  final timers = <_ManualTimer>[];
  final sleeps = <Duration>[];
  final observed = <({String section, Map<String, dynamic> payload})>[];
  final originalRetryDelays = Api.retryDelays;
  final originalSleep = Api.sleep;
  final originalTimerFactory = OutboxDispatcher.timerFactory;
  final originalJitter = OutboxDispatcher.jitter;

  OutboxDispatcher outbox() => GravityRepo.instance.outbox;
  PageContext ctx() => const PageContext(type: ContextType.cart, data: [], location: '/cart');

  Future<void> waitFor(bool Function() condition, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> settled() => waitFor(() => outbox().isIdle, 'the queue must settle');

  Future<void> event(String type) async {
    await sdk.triggerEventNoShow(events: [CustomEvent(type: type, name: type)], pageContext: ctx());
    await settled();
  }

  Iterable<({String section, Map<String, dynamic> payload})> fromOutbox() =>
      observed.where((r) => r.section.startsWith('OutboxDispatcher'));

  void newLaunchForReports() {
    ErrorReporter.instance.resetLaunchFingerprintsForTests();
    ErrorReporter.instance.resetRateLimitForTests();
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    originalPlatform = SharedPreferencesStorePlatform.instance;
    disk = _ThrowingOutboxDisk();
    SharedPreferencesStorePlatform.instance = disk;
    PackageInfo.setMockInitialValues(
      appName: 'online-event-test',
      packageName: 'ai.gravityfield.onlineeventtest',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'online-ua', id: 'online-device');
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.jitter = () => 0.5;
    OutboxDispatcher.timerFactory = (delay, callback) {
      final timer = _ManualTimer(delay, callback);
      timers.add(timer);
      return timer;
    };

    deadPort = await deadLoopbackPort();
    a = await _Server.bind();
    b = await _Server.bind();

    sdk.setOptions(proxyUrl: a.url, offlineQueue: const OfflineQueueSettings());
    await sdk.initialize(apiKey: 'online-key', section: 's', logLevel: LogLevel.none);
  });

  tearDownAll(() async {
    await a.close();
    await b.close();
    OutboxDispatcher.lifecycleObserverEnabled = true;
    Api.retryDelays = originalRetryDelays;
    Api.sleep = originalSleep;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.jitter = originalJitter;
    ErrorReporter.observer = null;
    SharedPreferencesStorePlatform.instance = originalPlatform;
  });

  setUp(() async {
    disk.failNextWrite = false;
    // Empties the queue and ends any pause the previous test left; a clear
    // keeps a server pause, so the test's clean slate is used.
    await outbox().clearAllForTests();
    sdk.setOptions(proxyUrl: a.url);
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    await sdk.restoreUserId('online-uid');
    // The short retry stays at its default; only its pauses are instant.
    Api.retryDelays = const [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4)];
    sleeps.clear();
    Api.sleep = (delay) async => sleeps.add(delay);
    timers.clear();
    a.reset();
    b.reset();
    observed.clear();
    disk.entryWrites = 0;
    newLaunchForReports();
    ErrorReporter.observer = (section, payload) => observed.add((section: section, payload: payload));
  });

  tearDown(() {
    ErrorReporter.observer = null;
  });

  test(
    'accepted slow event makes one online attempt then waits for network pause',
    () async {
      Api.sleep = originalSleep;
      OutboxDispatcher.timerFactory = originalTimerFactory;
      a.eventDelay = const Duration(milliseconds: 6500);
      final watch = Stopwatch()..start();
      try {
        await sdk.triggerEventNoShow(
          events: [CustomEvent(type: 'slow', name: 'slow')],
          pageContext: ctx(),
        );
        expect(watch.elapsedMilliseconds, inInclusiveRange(4500, 6100));
        expect(a.count('/event'), 1);
        expect(await sdk.pendingDeliveries, 1);
        expect(outbox().pause, OutboxPause.network);
        expect(
          outbox().pauseUntil!.difference(DateTime.now()).inMilliseconds,
          inInclusiveRange(4300, 5100),
        );
        final originalBody = a.eventBodies.single;
        a.eventDelay = null;
        await Future<void>.delayed(const Duration(milliseconds: 1800));
        expect(
          a.count('/event'),
          1,
          reason: 'late server answer must not bypass the pause',
        );
        expect(await sdk.pendingDeliveries, 1);
        await waitFor(
          () => a.count('/event') == 2,
          'event must replay after network pause',
        );
        expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(9500));
        await settled();
        expect(a.eventBodies.last, originalBody);
        expect(await sdk.pendingDeliveries, 0);
      } finally {
        OutboxDispatcher.timerFactory = (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        };
      }
    },
  );

  test(
    'connection lost after accepting event waits without an in-place retry',
    () async {
      a.disconnectEvent = true;
      await sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'lost', name: 'lost')],
        pageContext: ctx(),
      );
      expect(a.count('/event'), 1);
      expect(sleeps, isEmpty);
      expect(await sdk.pendingDeliveries, 1);
      expect(outbox().pause, OutboxPause.network);
      expect(
        timers.lastWhere((t) => t.isActive).delay,
        const Duration(seconds: 5),
      );
  });

  for (final status in [503, 429]) {
    test('lost online event preserves HTTP $status pause across a successful visit', () async {
      final originalClock = Clock.now;
      var now = DateTime.utc(2026, 12, 16);
      Clock.now = () => now;
      addTearDown(() => Clock.now = originalClock);
      a.eventStatus = status;
      a.eventHeaders = status == 429 ? {'Retry-After': '3'} : {};
      await event('server-first');
      final pause = outbox().pause;
      final until = outbox().pauseUntil;
      final timer = timers.lastWhere((t) => t.isActive);
      expect(pause, status == 429 ? OutboxPause.retryAfter : OutboxPause.server);
      now = now.add(const Duration(seconds: 1));
      a.eventStatus = 200;
      a.eventHeaders = {};
      a.disconnectEvent = true;
      await event('lost-second');
      expect(outbox().pause, pause);
      expect(outbox().pauseUntil, until);
      expect(timer.isActive, isTrue);
      expect(a.count('/event'), 2);
      a.disconnectEvent = false;
      await sdk.trackViewNoShow(pageContext: ctx());
      await pumpEventQueue(times: 20);
      await settled();
      expect(a.count('/event'), 2, reason: 'successful visit must not end a server pause');
      expect(await sdk.pendingDeliveries, 2);
      expect(outbox().pause, pause);
      expect(outbox().pauseUntil, until);
      expect(timer.isActive, isTrue);
    });
  }

  test('row 2: an online /event 503 is sent once and queued', () async {
    a.eventStatus = 503;
    await event('o');

    expect(a.count('/event'), 1);
    expect(sleeps, isEmpty, reason: 'no short retry for a server error');
    expect(await sdk.pendingDeliveries, 1);
    expect(outbox().pause, OutboxPause.server);
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(seconds: 5));
  });

  test('row 2: 408 and 500 are sent once and queued too', () async {
    for (final status in [408, 500]) {
      await outbox().clearAllForTests();
      a.reset();
      a.eventStatus = status;
      await event('s$status');
      expect(a.count('/event'), 1, reason: '$status');
      expect(await sdk.pendingDeliveries, 1, reason: '$status');
      expect(outbox().pause, OutboxPause.server, reason: '$status');
    }
  });

  test('row 2: no immediate drain after the online failure', () async {
    a.eventStatus = 503;
    await event('o');
    a.eventStatus = 200;
    await pumpEventQueue(times: 20);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await settled();

    expect(a.count('/event'), 1);
    expect(await sdk.pendingDeliveries, 1);
  });

  test('row 2: a successful /visit during that pause does not resend the event', () async {
    a.eventStatus = 503;
    await event('o');
    a.eventStatus = 200;

    await sdk.trackViewNoShow(pageContext: ctx());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await settled();

    expect(a.count('/visit'), greaterThanOrEqualTo(1));
    expect(a.count('/event'), 1);
    expect(outbox().pause, OutboxPause.server);
  });

  test('row 2: the queued entry counts the online attempt', () async {
    a.eventStatus = 503;
    await event('o');

    final entry = (await readDiskOutbox()).single;
    expect(entry['attempts'], 1);
    expect(entry['firstServerErrorAt'], isA<String>());
  });

  test('row 2: the timer sends the entry, and a repeated failure continues the ladder', () async {
    a.eventStatus = 503;
    await event('o');
    timers.lastWhere((t) => t.isActive).fire();
    await waitFor(() => a.count('/event') == 2, 'the timer must send the entry');
    await settled();

    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(seconds: 15));
    expect((await readDiskOutbox()).single['attempts'], 2);

    a.eventStatus = 200;
    timers.lastWhere((t) => t.isActive).fire();
    await waitFor(() => a.count('/event') == 3, 'the timer must send the entry again');
    await settled();
    expect(await sdk.pendingDeliveries, 0);
  });

  test('row 2: one warning per incident', () async {
    a.eventStatus = 503;
    for (final type in ['o1', 'o2', 'o3']) {
      // Without the per-launch fingerprint only the incident keeps it quiet.
      newLaunchForReports();
      await event(type);
    }
    expect(a.count('/event'), 3);
    expect(await sdk.pendingDeliveries, 3);

    final warning = fromOutbox().single;
    expect(warning.section, 'OutboxDispatcher');
    expect(warning.payload['level'], 'warning');
    expect(warning.payload['message'], 'Outbox paused after HTTP 503 on /event');
    expect(observed.where((r) => r.section.startsWith('Api.')), isEmpty);
    expect(observed.where((r) => r.section == 'GravityRepo.event'), isEmpty);

    // A retry from the queue that fails again adds no report.
    newLaunchForReports();
    timers.lastWhere((t) => t.isActive).fire();
    await waitFor(() => a.count('/event') == 4, 'the timer must retry the queue');
    await settled();
    expect(fromOutbox(), hasLength(1));
    expect(observed.where((r) => r.section.startsWith('Api.')), isEmpty);
  });

  test('row 2: clearQueue keeps the server pause and its reported incident', () async {
    a.eventStatus = 503;
    await event('o1');
    final until = outbox().pauseUntil;
    expect(fromOutbox(), hasLength(1));

    await sdk.clearQueue();
    expect(outbox().pause, OutboxPause.server);
    expect(outbox().pauseUntil, until);

    newLaunchForReports();
    await event('o2');
    expect(a.count('/event'), 2);
    expect(fromOutbox(), hasLength(1), reason: 'the same incident is not reported again');
  });

  test('row 2: a pause already running keeps its step and its end', () async {
    a.eventStatus = 503;
    await event('o1');
    final until = outbox().pauseUntil;
    final pauseTimer = timers.lastWhere((t) => t.isActive);

    await event('o2');

    expect(outbox().pause, OutboxPause.server);
    expect(outbox().pauseUntil, until);
    expect(pauseTimer.isActive, isTrue);
    expect(timers.where((t) => t.isActive), hasLength(1));
    // Both online attempts count; the step stays at the first one.
    expect((await readDiskOutbox()).map((e) => e['attempts']), [1, 1]);
    pauseTimer.fire();
    await waitFor(() => a.count('/event') == 3, 'the timer must retry');
    await settled();
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(seconds: 15));
  });

  test('row 2: a 503 during a longer Retry-After pause does not cut it short', () async {
    a.eventStatus = 429;
    a.eventHeaders = {'Retry-After': '60'};
    await event('r');
    final until = outbox().pauseUntil;

    a.eventStatus = 503;
    a.eventHeaders = {};
    await event('o');

    expect(outbox().pause, OutboxPause.retryAfter);
    expect(outbox().pauseUntil, until);
    expect(await sdk.pendingDeliveries, 2);
    expect(
      fromOutbox().where((r) => '${r.payload['message']}'.startsWith('Outbox paused after HTTP')),
      isEmpty,
      reason: 'no server pause started, so no server incident',
    );
  });

  test('row 1 online: a TLS failure on /event is one warning, and the event is queued', () async {
    // A session is at hand, so only /event goes out.
    await SessionManager.instance.saveUser(
      null,
      const User(uid: 'tls-uid', ses: 'tls-ses'),
      SessionManager.instance.generation,
    );
    // A Retry-After pause, which a proxyUrl change does not end, keeps the
    // drain from sending: every TLS failure below is the online path's.
    a.eventStatus = 429;
    a.eventHeaders = {'Retry-After': '60'};
    await event('hold');
    expect(outbox().pause, OutboxPause.retryAfter);
    observed.clear();

    // https to a plain-HTTP server: the handshake fails.
    sdk.setOptions(proxyUrl: a.url.replaceFirst('http://', 'https://'));
    Api.retryDelays = const [];
    await event('tls1');
    await event('tls2');

    expect(a.count('/event'), 1, reason: 'no TLS request reached the server');
    final tls = observed.where((r) => r.section == 'Network.tls').toList();
    expect(tls, hasLength(1));
    expect(tls.single.payload['level'], 'warning');
    expect(await sdk.pendingDeliveries, 3);
    expect(outbox().pause, OutboxPause.retryAfter);
  });

  test('row 6 online: /event 401 is queued and pauses the queue for 1 min', () async {
    a.eventStatus = 401;
    await event('c');

    expect(a.count('/event'), 1);
    expect(await sdk.pendingDeliveries, 1);
    expect(outbox().pause, OutboxPause.configuration);
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(minutes: 1));
    expect((await readDiskOutbox()).single['attempts'], 0);
    final report = fromOutbox().single;
    expect(report.payload['level'], 'error');
    expect(report.payload['message'], 'Event delivery refused by configuration: HTTP 401');
    expect(observed.where((r) => r.section == 'GravityRepo.event'), isEmpty);
  });

  for (final queueFirst in [true, false]) {
    test('configuration refusals with and without the queue share one delivered report (queue first: $queueFirst)',
        () async {
      final delivered = <Map<String, dynamic>>[];
      ErrorReporter.sendOverride = delivered.add;
      addTearDown(() {
        ErrorReporter.sendOverride = null;
        sdk.offlineQueue = const OfflineQueueSettings();
      });
      for (final queued in [queueFirst, !queueFirst]) {
        sdk.offlineQueue = OfflineQueueSettings(enabled: queued);
        a.eventStatus = queued ? 401 : 403;
        await event(queued ? 'queued-refusal' : 'direct-refusal');
      }

      expect(a.count('/event'), 2);
      expect(delivered, hasLength(1));
      expect(delivered.single['message'],
          'Event delivery refused by configuration: HTTP ${queueFirst ? 401 : 403}');
      expect(delivered.single['level'], 'error');
      expect(delivered.single['extra'], containsPair('context', queueFirst ? 'queue paused' : 'sent without the queue'));
      expect(delivered.single['extra'], containsPair('status', queueFirst ? 401 : 403));
      expect(await sdk.pendingDeliveries, 1, reason: 'the configuration refusal still preserves the queued event');
    });
  }

  test('row 6 online: 403, 404, 407 and 302 on an online /event keep the event queued', () async {
    for (final status in [403, 404, 407, 302]) {
      await outbox().clearAllForTests();
      a.reset();
      a.eventStatus = status;
      await event('c$status');
      expect(a.count('/event'), 1, reason: '$status');
      expect(await sdk.pendingDeliveries, 1, reason: '$status');
      expect((await readDiskOutbox()).single['attempts'], 0, reason: '$status');
      expect(outbox().pause, OutboxPause.configuration, reason: '$status');
    }
  });

  for (final status in [401, 422, 500]) {
    test('clearQueue ignores an in-flight HTTP $status response without reporting it', () async {
      a.eventStatus = status;
      final hold = Completer<void>();
      a.holdEvent = hold;
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      final pending = sdk.triggerEventNoShow(
        events: [CustomEvent(type: 'cleared', name: 'cleared')],
        pageContext: ctx(),
      );
      await waitFor(() => a.count('/event') == 1, 'the reserved online event must reach HTTP');
      expect(await sdk.pendingDeliveries, 1);

      await sdk.clearQueue();
      hold.complete();
      await pending;
      await settled();

      expect(await readDiskOutbox(), isEmpty);
      expect(outbox().pause, OutboxPause.none);
      expect(observed, isEmpty, reason: 'the cleared request no longer reports its HTTP response');
    });
  }

  test('clearQueue still reports a TLS failure of the in-flight event', () async {
    sdk.setOptions(proxyUrl: a.url.replaceFirst('http://', 'https://'));
    var cleared = false;
    Api.sleep = (_) async {
      if (!cleared) {
        cleared = true;
        await sdk.clearQueue();
      }
    };
    await event('cleared-tls');

    expect(cleared, isTrue);
    expect(await readDiskOutbox(), isEmpty);
    expect(observed, hasLength(1));
    expect(observed.single.section, 'Network.tls');
    expect(observed.single.payload['level'], 'warning');
  });

  test('clearQueue still reports a local failure before the online request starts', () async {
    Future<void>? clearing;
    await sdk.triggerEventNoShow(
      events: [_ClearThenFailEvent(() => clearing = sdk.clearQueue())],
      pageContext: ctx(),
    );
    expect(clearing, isNotNull);
    await clearing;
    await settled();

    expect(a.count('/event'), 0);
    expect(await readDiskOutbox(), isEmpty);
    expect(observed, hasLength(1));
    expect(observed.single.payload['level'], 'error');
    expect(observed.single.payload['message'], contains('local event serialization failed'));
  });

  test('row 6 online: the queued event goes out after a proxyUrl change', () async {
    a.eventStatus = 404;
    await event('route');
    expect(outbox().pause, OutboxPause.configuration);

    sdk.setOptions(proxyUrl: b.url);
    await waitFor(() => b.count('/event') == 1, 'the entry must go to the new address');
    await settled();

    expect(b.eventBodies.single, a.eventBodies.single);
    expect(await sdk.pendingDeliveries, 0);
    expect(outbox().pause, OutboxPause.none);
  });

  test('row 4 online: /event 429 with Retry-After 60 is queued with a 60 s pause', () async {
    a.eventStatus = 429;
    a.eventHeaders = {'Retry-After': '60'};
    await event('r');

    expect(a.count('/event'), 1);
    expect(sleeps, isEmpty);
    expect(await sdk.pendingDeliveries, 1);
    expect((await readDiskOutbox()).single['attempts'], 0);
    expect(outbox().pause, OutboxPause.retryAfter);
    expect(timers.lastWhere((t) => t.isActive).delay, const Duration(seconds: 60));
    final report = fromOutbox().single;
    expect(report.payload['level'], 'warning');
    expect(report.payload['message'], 'Outbox paused by Retry-After on HTTP 429');

    a.eventStatus = 200;
    await sdk.flushQueue();
    await settled();
    expect(a.count('/event'), 1, reason: 'flushQueue respects Retry-After');
    expect(await sdk.pendingDeliveries, 1);
  });

  test('row 4 online: 429 without Retry-After is a server failure', () async {
    a.eventStatus = 429;
    await event('r');

    expect(a.count('/event'), 1);
    expect((await readDiskOutbox()).single['attempts'], 1);
    expect(outbox().pause, OutboxPause.server);
  });

  for (final status in [400, 413, 422]) {
    test('row 7 online: a reserved /event rejected with $status produces a warning drop summary', () async {
      a.eventStatus = status;
      await event('EVENT_BODY_SECRET');

      expect(a.count('/event'), 1);
      expect(await sdk.pendingDeliveries, 0);
      expect(outbox().pause, OutboxPause.none);
      final summary = fromOutbox().single;
      expect(summary.payload['message'], 'Outbox dropped 1 entries: HTTP $status');
      expect(summary.payload['level'], 'warning');
      expect(summary.payload['extra'], containsPair('count', 1));
      expect(jsonEncode(summary.payload), isNot(contains('EVENT_BODY_SECRET')));
      expect(observed.where((r) => r.section == 'GravityRepo.event'), isEmpty);
    });

    test('an online /event rejected with $status without the queue produces a warning without its body', () async {
      sdk.offlineQueue = const OfflineQueueSettings(enabled: false);
      addTearDown(() => sdk.offlineQueue = const OfflineQueueSettings());
      a.eventStatus = status;
      await event('EVENT_BODY_SECRET');

      expect(a.count('/event'), 1);
      expect(await readDiskOutbox(), isEmpty);
      expect(outbox().pause, OutboxPause.none);
      expect(observed, hasLength(1));
      final report = observed.single.payload;
      expect(report['message'], 'Event rejected: HTTP $status');
      expect(report['level'], 'warning');
      expect(report['extra'], containsPair('httpStatus', status));
      expect(report['tags'], containsPair('outcome', 'rejected'));
      expect(observed.single.section, 'OutboxDispatcher');
      expect(report['tags'], containsPair('section', 'OutboxDispatcher'));
      expect(report['tags'], containsPair('category', 'delivery'));
      expect(report['tags'], containsPair('endpoint', 'event'));
      expect(jsonEncode(report), isNot(contains('EVENT_BODY_SECRET')));
    });
  }

  test('a 422 after a failed SharedPreferences write produces a queue drop summary', () async {
    disk.failNextWrite = true;
    a.eventStatus = 422;
    await event('EVENT_BODY_SECRET');

    expect(disk.entryWrites, 1, reason: 'persistence was attempted before the online request');
    expect(a.count('/event'), 1);
    expect(await readDiskOutbox(), isEmpty);
    expect(observed.where((r) => '${r.payload['message']}'.startsWith('Event rejected:')), isEmpty);
    final summary = observed.where((r) => r.payload['message'] == 'Outbox dropped 1 entries: HTTP 422');
    expect(summary, hasLength(1));
    expect(summary.single.payload['level'], 'warning');
    expect(summary.single.payload['extra'], containsPair('count', 1));
    expect(observed.where((r) => r.section == 'OutboxStore.write'), hasLength(1));
    expect(jsonEncode(observed.map((r) => r.payload).toList()), isNot(contains('EVENT_BODY_SECRET')));
  });

  test('a rejected event too large to reserve is a warning even when the queue is enabled', () async {
    a.eventStatus = 422;
    await event('EVENT_BODY_SECRET_${'x' * 70000}');

    expect(a.count('/event'), 1);
    expect(await readDiskOutbox(), isEmpty);
    expect(observed.map((r) => r.payload['message']), [
      'Outbox entry too large to persist',
      'Event rejected: HTTP 422',
    ]);
    expect(observed.map((r) => r.payload['level']), everyElement('warning'));
    expect(jsonEncode(observed.map((r) => r.payload).toList()), isNot(contains('EVENT_BODY_SECRET')));
    expect(outbox().pause, OutboxPause.none);
  });

  test('network failures still use the short retry', () async {
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:$deadPort');
    await event('net');

    expect(sleeps, contains(const Duration(seconds: 1)));
    expect(sleeps, containsAllInOrder(const [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4)]));
    expect(await sdk.pendingDeliveries, 1);
    expect((await readDiskOutbox()).single['attempts'], 0);
    expect(outbox().pause, OutboxPause.network);
    expect(fromOutbox(), isEmpty);
  });
}
