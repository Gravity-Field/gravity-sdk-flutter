import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import '../support/outbox_disk.dart';

class _Timer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

class _Disk extends InMemorySharedPreferencesStore {
  _Disk() : super.empty();
  bool refuseOutbox = false;
  bool refuseLifetime = false;
  bool refuseIdentityRemoval = false;
  bool refuseReplacement = false;
  @override
  Future<bool> remove(String key) async {
    if (refuseIdentityRemoval && key.endsWith('gravity_user_id')) return false;
    return super.remove(key);
  }

  int outboxWrites = 0;
  Completer<void>? bindingStarted;
  Completer<void>? releaseBinding;
  Completer<void>? eventStored;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (refuseReplacement &&
        key.endsWith('gravity_user_id') &&
        value is String &&
        value.contains('refused-uid')) {
      return false;
    }
    if (isOutboxEntryKey(key)) {
      outboxWrites++;
      if (refuseOutbox) return false;
      if (releaseBinding != null &&
          value is String &&
          value.contains('original-uid')) {
        final held = releaseBinding!;
        releaseBinding = null;
        bindingStarted!.complete();
        await held.future;
      }
    }
    if (refuseLifetime && key.endsWith('gravity_event_lifetime')) {
      return false;
    }
    final result = await super.setValue(type, key, value);
    if (result &&
        isOutboxEntryKey(key) &&
        eventStored?.isCompleted == false) {
      eventStored!.complete();
    }
    return result;
  }
}

void main() {
  final sdk = GravitySDK.instance;
  final recorded = <Map<String, dynamic>>[];
  final notified = <String?>[];
  late HttpServer server;
  late _Disk disk;
  var status = 503;
  Completer<void>? arrival;
  Completer<void>? release;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/anonymous',
  );
  Future<void> raise() => sdk.triggerEventNoShow(
    events: [CustomEvent(type: 'custom-v1', name: 'original')],
    pageContext: page,
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    disk = _Disk();
    SharedPreferencesStorePlatform.instance = disk;
    PackageInfo.setMockInitialValues(
      appName: 'anonymous',
      packageName: 'anonymous',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'ua',
      id: 'device',
    );
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, _) => _Timer();
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      recorded.add(body);
      final held = release;
      release = null;
      if (held != null) {
        arrival!.complete();
        await held.future;
      }
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'response-uid', 'ses': 'response-ses'},
          'campaigns': <Object>[],
          'data': <Object>[],
        }),
      );
      await request.response.close();
    });
    await sdk.initialize(apiKey: 'key', section: 'section');
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() async {
    disk.refuseOutbox = false;
    disk.refuseLifetime = false;
    disk.refuseIdentityRemoval = false;
    disk.refuseReplacement = false;
    disk.eventStored = null;
    arrival = null;
    release = null;
    SessionManager.instance.resetIdentityQueueForTests();
    sdk.setUserIdListener(null);
    await sdk.clearQueue();
    await sdk.resetUser();
    status = 503;
    sdk.setOptions(offlineQueue: const OfflineQueueSettings());
    recorded.clear();
    notified.clear();
    sdk.setUserIdListener(notified.add);
  });
  tearDownAll(() async {
    sdk.setUserIdListener(null);
    await server.close(force: true);
    Api.retryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ];
    OutboxDispatcher.lifecycleObserverEnabled = true;
    OutboxDispatcher.timerFactory = Timer.new;
  });

  test(
    'outbox refusal cannot block reset, reads, content, uid saving or new events',
    () async {
      await raise();
      await sdk.flushQueue();
      disk.refuseOutbox = true;
      await sdk.resetUser();
      expect(await sdk.getUserId(), isNull);
      status = 200;
      final before = recorded.length;
      await sdk.getContentBySelector(selector: 'live', pageContext: page);
      expect(recorded.length, greaterThan(before));
      expect(await sdk.getUserId(), 'response-uid');
      expect(SessionManager.instance.sessionId, 'response-ses');
      final afterContent = recorded.length;
      await raise();
      expect(recorded.length, greaterThan(afterContent));
    },
  );

  test(
    'dirty identified deletion with no unbound entries cannot break logout',
    () async {
      await SessionManager.instance.saveUser(
        null,
        const User(uid: 'known', ses: 'ses'),
        SessionManager.instance.generation,
      );
      await raise();
      await sdk.flushQueue();
      disk.refuseOutbox = true;
      status = 200;
      await sdk.flushQueue();
      expect(await sdk.pendingDeliveries, 0);
      final resetNotice = Completer<void>();
      sdk.setUserIdListener((uid) {
        if (uid == null && !resetNotice.isCompleted) resetNotice.complete();
      });
      await sdk.resetUser();
      await resetNotice.future;
      expect(await sdk.getUserId(), isNull);
      expect(await Prefs.instance.getUserId(), isNull);
    },
  );

  test(
    'a deferred POST from before restore neither owns a gate nor blocks live visit',
    () async {
      await raise();
      await sdk.flushQueue();
      await sdk.restoreUserId('later-uid');
      arrival = Completer<void>();
      final held = Completer<void>();
      release = held;
      status = 200;
      final flushing = sdk.flushQueue();
      await arrival!.future;
      try {
        expect(SessionManager.instance.isInitializing, isFalse);
        final before = recorded.length;
        await sdk.trackViewNoShow(pageContext: page);
        expect(recorded.length, greaterThan(before));
        expect(held.isCompleted, isFalse);
      } finally {
        held.complete();
        await flushing;
      }
    },
  );

  test(
    'a live anonymous event adopts the current restored session as in main',
    () async {
      status = 200;
      arrival = Completer<void>();
      final held = Completer<void>();
      release = held;
      final visit = sdk.trackViewNoShow(pageContext: page);
      await arrival!.future;
      disk.eventStored = Completer<void>();
      final sending = raise();
      await disk.eventStored!.future;
      try {
        await sdk.resetUser();
        await sdk.restoreUserId('later-uid');
        await sending;
        expect((recorded.last['user'] as Map)['uid'], 'later-uid');
        expect(SessionManager.instance.userId, 'response-uid');
        expect(SessionManager.instance.sessionId, 'response-ses');
      } finally {
        held.complete();
        await visit;
      }
    },
  );

  test('a live anonymous event keeps the anonymous session across setUser', () async {
    status = 200;
    arrival = Completer<void>();
    final held = Completer<void>();
    release = held;
    final visit = sdk.trackViewNoShow(pageContext: page);
    await arrival!.future;
    disk.eventStored = Completer<void>();
    final sending = raise();
    await disk.eventStored!.future;
    final lifetime = await Prefs.instance.getEventLifetime();
    sdk.setUser('custom-after-event', 'custom-session');
    expect(await Prefs.instance.getEventLifetime(), lifetime);
    held.complete();
    await Future.wait([visit, sending]);
    expect((recorded.last['user'] as Map)['uid'], 'response-uid');
    expect((recorded.last['user'] as Map)['custom'], isNull);
    expect(SessionManager.instance.userId, 'response-uid');
  });

  test('reserved retry keeps the live wire owner after setUser during initialization', () async {
    status = 200;
    arrival = Completer<void>();
    final held = Completer<void>();
    release = held;
    final visit = sdk.trackViewNoShow(pageContext: page);
    await arrival!.future;
    disk.eventStored = Completer<void>();
    final sending = raise();
    await disk.eventStored!.future;
    sdk.setUser('later-custom', 'custom-session');
    SessionManager.beforeUserIdWrite = (_) async { status = 503; };
    addTearDown(() => SessionManager.beforeUserIdWrite = null);
    held.complete();
    await Future.wait([visit, sending]);
    final liveBody = recorded.last;
    expect((liveBody['user'] as Map)['uid'], 'response-uid');
    expect(await sdk.pendingDeliveries, 1);
    expect(GravityRepo.instance.outbox.snapshot.single.body, liveBody);
    status = 200;
    await sdk.flushQueue();
    expect(recorded.last, liveBody);
    expect(await sdk.pendingDeliveries, 0);
    expect(sdk.user!.custom, 'later-custom');
  });

  test('first anonymous event waits only for the existing main identity write', () async {
    final writing = Completer<void>();
    final releaseWrite = Completer<void>();
    SessionManager.beforeUserIdWrite = (_) async {
      if (!writing.isCompleted) writing.complete();
      await releaseWrite.future;
    };
    addTearDown(() => SessionManager.beforeUserIdWrite = null);
    final save = SessionManager.instance.saveUser(null, const User(uid: 'held-uid', ses: 'held-ses'), SessionManager.instance.generation);
    await writing.future;
    final before = recorded.length;
    final sending = raise();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(recorded.length, before);
    releaseWrite.complete();
    await Future.wait([save, sending]).timeout(const Duration(seconds: 2));
    expect((recorded.last['user'] as Map)['uid'], 'held-uid');
  });

  test(
    'failed token persistence never loses a live event or its returned uid',
    () async {
      disk.refuseLifetime = true;
      await sdk.resetUser();
      expect(await SessionManager.instance.readEventLifetime(), isNull);
      status = 200;
      await raise();
      expect(recorded.last['user'], isEmpty);
      expect(SessionManager.instance.userId, 'response-uid');
      expect(SessionManager.instance.sessionId, 'response-ses');
      expect(await sdk.getUserId(), 'response-uid');
      expect(await Prefs.instance.getUserId(), 'response-uid');
      expect(await sdk.pendingDeliveries, 0);
    },
  );

  test('same custom id with another session preserves the lifetime', () async {
    sdk.setUser('same-custom', 's1');
    final generation = SessionManager.instance.anonymousGeneration;
    sdk.setUser('same-custom', 's2');
    expect(SessionManager.instance.anonymousGeneration, generation);
  });

  test('queued {} keeps its original user after reset and restore', () async {
    await raise();
    final original = recorded.first;
    expect(original['user'], isEmpty);
    expect(await sdk.pendingDeliveries, 1);
    await sdk.resetUser();
    final restored = Completer<void>();
    sdk.setUserIdListener((uid) {
      notified.add(uid);
      if (uid == 'later-uid' && !restored.isCompleted) restored.complete();
    });
    await sdk.restoreUserId('later-uid');
    await restored.future;
    final beforeReplay = List<String?>.of(notified);
    status = 200;
    await sdk.flushQueue();
    expect(recorded.last, original);
    expect(SessionManager.instance.userId, 'later-uid');
    expect(SessionManager.instance.sessionId, isNull);
    expect(notified, beforeReplay);
    expect(await sdk.pendingDeliveries, 0);
  });

  test(
    'final anonymous ownership survives loading persisted entries afresh',
    () async {
      await raise();
      await sdk.flushQueue();
      sdk.setOptions(offlineQueue: const OfflineQueueSettings(enabled: false));
      await sdk.resetUser();
      await sdk.restoreUserId('later-uid');
      final loaded = OutboxStore(prefs: Prefs.forTesting());
      await loaded.load();
      status = 200;
      recorded.clear();
      await GravityRepo.instance.sendOutboxEntry(loaded.snapshot().single);
      expect(recorded.single['user'], isEmpty);
      expect(SessionManager.instance.userId, 'later-uid');
    },
  );

  test(
    'a same-lifetime binding stays frozen across later identity changes and retries',
    () async {
      await raise();
      await SessionManager.instance.saveUser(
        null,
        const User(uid: 'original-uid', ses: 'original-ses'),
        SessionManager.instance.generation,
      );
      await sdk
          .flushQueue(); // 503: the resolved owner must already be durable.
      final loaded = OutboxStore(prefs: Prefs.forTesting());
      await loaded.load();
      expect(loaded.snapshot().single.body!['user'], {
        'uid': 'original-uid',
        'ses': 'original-ses',
      });
      await sdk.resetUser();
      await sdk.restoreUserId('later-uid');
      status = 200;
      await sdk.flushQueue();
      expect(recorded.last['user'], {
        'uid': 'original-uid',
        'ses': 'original-ses',
      });
      expect(SessionManager.instance.userId, 'later-uid');
    },
  );

  test(
    'an identity boundary while the original send is held also survives its 503',
    () async {
      arrival = Completer<void>();
      final held = Completer<void>();
      release = held;
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      final sending = raise();
      await arrival!.future;
      await sdk.resetUser();
      await sdk.restoreUserId('later-uid');
      held.complete();
      await sending;
      status = 200;
      await sdk.flushQueue();
      expect(recorded.every((body) => (body['user'] as Map).isEmpty), isTrue);
      expect(SessionManager.instance.userId, 'later-uid');
      expect(SessionManager.instance.sessionId, isNull);
    },
  );

  test(
    'a refused binding write retains the event and retries before sending',
    () async {
      await raise();
      await sdk.flushQueue();
      await SessionManager.instance.saveUser(
        null,
        const User(uid: 'original-uid', ses: 'original-ses'),
        SessionManager.instance.generation,
      );
      disk.refuseOutbox = true;
      status = 200;
      final before = recorded.length;
      await sdk.flushQueue();
      expect(recorded, hasLength(before));
      expect(await sdk.pendingDeliveries, 1);
      expect(
        GravityRepo.instance.outbox.snapshot.single.body!['user'],
        isEmpty,
        reason: 'refused binding rolls back its proposed body, as on Android',
      );
      disk.refuseOutbox = false;
      await sdk.flushQueue();
      expect(recorded.last['user'], {
        'uid': 'original-uid',
        'ses': 'original-ses',
      });
      expect(await sdk.pendingDeliveries, 0);
      expect(SessionManager.instance.userId, 'response-uid');
    },
  );

  test(
    'a refused binding write is reported once, by the queue, not as a session failure',
    () async {
      await raise();
      await sdk.flushQueue();
      await SessionManager.instance.saveUser(
        null,
        const User(uid: 'original-uid', ses: 'original-ses'),
        SessionManager.instance.generation,
      );
      final sections = <String>[];
      ErrorReporter.observer = (section, _) => sections.add(section);
      addTearDown(() => ErrorReporter.observer = null);
      disk.refuseOutbox = true;
      status = 200;

      await sdk.flushQueue();
      await sdk.flushQueue();
      await Future<void>.delayed(Duration.zero);

      expect(await sdk.pendingDeliveries, 1);
      expect(
        sections.where((s) => s == 'OutboxDispatcher.update'),
        hasLength(1),
        reason: '$sections',
      );
      expect(sections, isNot(contains('GravityRepo.visit')));
      disk.refuseOutbox = false;
      await sdk.flushQueue();
      expect(await sdk.pendingDeliveries, 0);
    },
  );

  for (final reset in [true, false]) {
    test(
      'a server uid saved after a refused ${reset ? 'reset' : 'restore'} rotates the durable lifetime',
      () async {
        await raise();
        await SessionManager.instance.saveUser(
          null,
          const User(uid: 'old-uid', ses: 'old-ses'),
          SessionManager.instance.generation,
        );
        final oldToken = await Prefs.instance.getEventLifetime();
        expect(oldToken, isNotNull);
        disk.refuseIdentityRemoval = reset;
        disk.refuseReplacement = !reset;
        await expectLater(
          reset ? sdk.resetUser() : sdk.restoreUserId('refused-uid'),
          throwsStateError,
        );
        disk.refuseIdentityRemoval = false;
        disk.refuseReplacement = false;
        // The plugin's provisional removal cache is empty, as on origin/main.
        // Reload what the device actually retained before the next response.
        await (await SharedPreferences.getInstance()).reload();
        expect(await Prefs.instance.getUserId(), 'old-uid');
        expect(
          await Prefs.instance.getEventLifetime(),
          isNull,
          reason: 'the marker was written first but the plain UID write failed',
        );
        await SessionManager.instance.saveUser(
          null,
          const User(uid: 'later-uid', ses: 'later-ses'),
          SessionManager.instance.generation,
        );
        expect(await sdk.getUserId(), 'later-uid');
        expect(await Prefs.instance.getUserId(), 'later-uid');
        expect(await Prefs.instance.getEventLifetime(), isNotNull);
        expect(
          await Prefs.instance.getEventLifetime(),
          isNot(oldToken),
          reason:
              'a later successful uid save must not reuse the old lifetime after restart',
        );
        status = 200;
        await sdk.flushQueue();
        expect(recorded.last['user'], isEmpty);
      },
    );
  }

  test('a pending binding write cannot stall identity APIs', () async {
    await raise();
    await SessionManager.instance.saveUser(
      null,
      const User(uid: 'original-uid', ses: 'original-ses'),
      SessionManager.instance.generation,
    );
    final held = Completer<void>();
    disk.bindingStarted = Completer<void>();
    disk.releaseBinding = held;
    status = 200;
    final replay = sdk.flushQueue();
    await disk.bindingStarted!.future;
    try {
      // A timeout only detects a deadlock: the store remains explicitly held
      // until every identity assertion has finished.
      await sdk.resetUser().timeout(const Duration(seconds: 2));
      await sdk.restoreUserId('later-uid').timeout(const Duration(seconds: 2));
      expect(
        await sdk.getUserId().timeout(const Duration(seconds: 2)),
        'later-uid',
      );
    } finally {
      held.complete();
      await replay;
    }
    expect(recorded.last['user'], {
      'uid': 'original-uid',
      'ses': 'original-ses',
    });
    expect(await sdk.getUserId(), 'later-uid');
    expect(SessionManager.instance.sessionId, isNull);
  });

  test('same-lifetime cold-start binding is retained', () async {
    await raise();
    await SessionManager.instance.saveUser(
      null,
      const User(uid: 'same-uid', ses: 'same-ses'),
      SessionManager.instance.generation,
    );
    status = 200;
    await sdk.flushQueue();
    expect(recorded.last['user'], {'uid': 'same-uid', 'ses': 'same-ses'});
    expect(SessionManager.instance.userId, 'response-uid');
    expect(SessionManager.instance.sessionId, 'response-ses');
  });

  test(
    'a failed token rotation keeps old events anonymous without blocking uid operations',
    () async {
      await raise();
      await sdk.flushQueue();
      final oldToken = await Prefs.instance.getEventLifetime();
      expect(oldToken, isNotNull);
      disk.refuseLifetime = true;
      await sdk.resetUser();
      expect(await sdk.getUserId(), isNull);
      expect(
        await Prefs.instance.getEventLifetime(),
        oldToken,
        reason: 'L3a leaves the unchanged persisted anonymous identity after a refused token write',
      );
      await sdk.restoreUserId('later-uid');
      expect(await sdk.getUserId(), 'later-uid');
      status = 200;
      await sdk.flushQueue();
      expect(recorded.last['user'], isEmpty);
      expect(SessionManager.instance.userId, 'later-uid');
    },
  );

  test(
    'custom changes perform no queue IO and do not persist custom lifetime metadata',
    () async {
      await raise();
      await sdk.flushQueue();
      disk.refuseOutbox = true;
      final writes = disk.outboxWrites;
      final token = await Prefs.instance.getEventLifetime();
      sdk.setUser('later-custom', 'custom-session');
      expect(sdk.user!.custom, 'later-custom');
      expect(await sdk.getUserId(), isNull);
      expect(disk.outboxWrites, writes);
      expect(await Prefs.instance.getEventLifetime(), token);
      final loaded = OutboxStore(prefs: Prefs.forTesting());
      await loaded.load();
      final restarted = loaded.snapshot().single;
      expect(restarted.anonymousGeneration, 0);
      // A new process starts at generation zero (covered by the isolated
      // restart test), while this process keeps its original anonymous body.
      disk.refuseOutbox = false;
      status = 200;
      await sdk.flushQueue();
      expect(recorded.last['user'], isEmpty);
    },
  );

  test('changing custom user ends anonymous binding', () async {
    await raise();
    sdk.setUser('later-custom', 'custom-session');
    status = 200;
    await sdk.flushQueue();
    expect(recorded.last['user'], isEmpty);
    expect(sdk.user!.custom, 'later-custom');
    expect(SessionManager.instance.userId, isNull);
  });
}
