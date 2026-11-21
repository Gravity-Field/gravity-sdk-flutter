import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_owner.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

import '../../support/inert_timer.dart';

/// Counts the platform reads the queue makes, so a test can tell a lone
/// engine never reads past its cache.
class _CountingPrefs extends Prefs {
  _CountingPrefs() : super.forTesting();

  int platformReads = 0;

  @override
  Future<Map<String, String?>?> readOutboxEntriesFromPlatform() {
    platformReads++;
    return super.readOutboxEntriesFromPlatform();
  }
}

/// Refuses writes of keys containing [refuseKeyContaining] (keeping the
/// value, as Android's `commit()` keeps it in the platform's memory, unless
/// [dropRefused]) and, with [refuseRemovals], every removal.
class _RefusingStore extends InMemorySharedPreferencesStore {
  _RefusingStore() : super.empty();

  String? refuseKeyContaining;
  bool dropRefused = false;
  bool refuseRemovals = false;

  @override
  Future<bool> remove(String key) async => refuseRemovals ? false : super.remove(key);

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final refused = refuseKeyContaining;
    final refuse = refused != null && key.contains(refused);
    if (refuse && dropRefused) return false;
    final result = await super.setValue(valueType, key, value);
    return refuse ? false : result;
  }
}

/// Once [armed], holds every read of the whole store until [open]: the
/// answer is the state at the time of the call, as a platform read that is
/// still on its way back.
class _SlowReadStore extends InMemorySharedPreferencesStore {
  _SlowReadStore() : super.empty();

  final gate = Completer<void>();
  bool armed = false;
  bool reading = false;

  void open() => gate.complete();

  Future<Map<String, Object>> _held(Future<Map<String, Object>> answer) async {
    final snapshot = await answer;
    if (!armed) return snapshot;
    reading = true;
    await gate.future;
    return snapshot;
  }

  @override
  Future<Map<String, Object>> getAll() => _held(super.getAll());

  @override
  Future<Map<String, Object>> getAllWithParameters(GetAllParameters parameters) =>
      _held(super.getAllWithParameters(parameters));
}

/// An owner whose acquire fails for a reason other than a missing name server.
class _BrokenOwner implements OutboxOwner {
  @override
  bool get isOwner => false;

  @override
  bool get hasPeers => false;

  @override
  Future<bool> acquire() async => throw StateError('name server broken');

  @override
  void release() {}

  @override
  set onPeer(bool Function()? callback) {}
}

/// A non-owner whose every acquire waits for the test to answer it.
class _AskingOwner implements OutboxOwner {
  final answers = <Completer<bool>>[];

  @override
  bool get isOwner => false;

  @override
  bool get hasPeers => true;

  @override
  Future<bool> acquire() {
    final answer = Completer<bool>();
    answers.add(answer);
    return answer.future;
  }

  @override
  void release() {}

  @override
  set onPeer(bool Function()? callback) {}
}

class _FakeTimer implements Timer {
  _FakeTimer(this.delay, this.callback);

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

void main() {
  final t0 = DateTime.utc(2026, 11, 20, 12);
  const short = Duration(milliseconds: 50);
  var names = 0;
  late String name;
  late DateTime now;
  late List<_FakeTimer> timers;

  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late bool originalLifecycleObserverEnabled;
  final owners = <IsolateOutboxOwner>[];
  final ports = <ReceivePort>[];

  IsolateOutboxOwner owner({Duration pingTimeout = short}) {
    final created = IsolateOutboxOwner(portName: name, pingTimeout: pingTimeout);
    owners.add(created);
    return created;
  }

  ReceivePort port() {
    final created = ReceivePort();
    ports.add(created);
    return created;
  }

  /// An entry created [age] before the test's start.
  OutboxEntry entry(String id, {Duration age = Duration.zero, int attempts = 0}) => OutboxEntry(
    id: id,
    kind: OutboxKind.event,
    createdAt: t0.subtract(age),
    namespace: 'ns',
    attempts: attempts,
    body: {'id': id},
  );

  /// Older than [OutboxDispatcher.peerSendGrace]: the owner sends it at once.
  OutboxEntry old(String id) => entry(id, age: const Duration(minutes: 5));

  OutboxDispatcher dispatcher(
    Prefs prefs,
    OutboxOwner owner,
    List<String> sent, {
    OfflineQueueSettings Function()? settings,
    List<String>? dropped,
  }) => OutboxDispatcher(
    store: OutboxStore(prefs: prefs),
    sender: (e) async => sent.add(e.id),
    settings: settings ?? () => const OfflineQueueSettings(),
    namespace: () => 'ns',
    owner: owner,
    onDropped: dropped == null ? null : (e) => dropped.add(e.id),
  );

  /// Writes [e] straight into the platform store, past this isolate's
  /// SharedPreferences cache: what another engine's write looks like here.
  Future<void> writeAsAnotherEngine(OutboxEntry e) => SharedPreferencesStorePlatform.instance.setValue(
    'String',
    'flutter.${e.storageKey}',
    jsonEncode(e.toJson()),
  );

  Future<Iterable<String>> platformOutboxKeys() async =>
      (await SharedPreferencesStorePlatform.instance.getAll()).keys.where((k) => k.contains(Prefs.outboxEntryPrefix));

  /// Port messages arrive as events: waits for them in real time.
  Future<void> waitFor(bool Function() condition, {Duration within = const Duration(seconds: 3)}) async {
    final deadline = DateTime.now().add(within);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('condition not met within $within');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void fireTimers() {
    for (final t in List.of(timers)) {
      t.fire();
    }
  }

  setUp(() {
    name = 'gravity_outbox_owner_test_${names++}';
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalLifecycleObserverEnabled = OutboxDispatcher.lifecycleObserverEnabled;
    SharedPreferences.setMockInitialValues({});
    LoggerManager.instance.configure(LogLevel.none);
    ErrorReporter.sendOverride = (_) {};
    now = t0;
    timers = [];
    Clock.now = () => now;
    OutboxDispatcher.timerFactory = (delay, callback) {
      final t = _FakeTimer(delay, callback);
      timers.add(t);
      return t;
    };
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
  });

  tearDown(() {
    for (final o in owners) {
      o.release();
    }
    owners.clear();
    for (final p in ports) {
      p.close();
    }
    ports.clear();
    try {
      IsolateNameServer.removePortNameMapping(name);
    } catch (_) {}
    ErrorReporter.sendOverride = null;
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.paceTimerFactory = null;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycleObserverEnabled;
  });

  group('IsolateOutboxOwner', () {
    test('row 24: only the first owner in the process drains', () async {
      final a = owner(), b = owner();
      expect(await a.acquire(), isTrue);
      expect(await b.acquire(), isFalse);
      expect(a.isOwner, isTrue);
      expect(b.isOwner, isFalse);
      expect(b.hasPeers, isTrue);
      expect(await a.acquire(), isTrue, reason: 'idempotent');
      expect(a.hasPeers, isTrue, reason: 'b asked');
    });

    test('row 24: release hands ownership over', () async {
      final a = owner(), b = owner();
      expect(await a.acquire(), isTrue);
      a.release();
      expect(a.isOwner, isFalse);
      expect(await b.acquire(), isTrue);
      expect(await a.acquire(), isFalse);
    });

    test('row 24: a dead owner is taken over after the ping timeout', () async {
      final dead = ReceivePort();
      expect(IsolateNameServer.registerPortWithName(dead.sendPort, name), isTrue);
      dead.close();
      final b = owner();
      expect(await b.acquire(), isTrue);
      expect(IsolateNameServer.lookupPortByName(name), isNot(dead.sendPort));
      expect(b.hasPeers, isFalse, reason: 'a dead port is no peer');
    });

    test('row 24: a holder that does not answer in time is told its name was taken', () async {
      final slow = port();
      final received = <Object?>[];
      slow.listen(received.add);
      expect(IsolateNameServer.registerPortWithName(slow.sendPort, name), isTrue);

      expect(await owner().acquire(), isTrue);
      await waitFor(() => received.length == 2);

      expect((received.first as List).first, IsolateOutboxOwner.pingMessage);
      expect(received.last, [IsolateOutboxOwner.takenMessage]);
    });

    test('row 24: a slow owner told its name was taken stops draining', () async {
      final a = owner();
      expect(await a.acquire(), isTrue);
      final aPort = IsolateNameServer.lookupPortByName(name)!;
      IsolateNameServer.removePortNameMapping(name);
      expect(IsolateNameServer.registerPortWithName(port().sendPort, name), isTrue);

      aPort.send(const [IsolateOutboxOwner.takenMessage]);
      await waitFor(() => !a.isOwner);
    });

    test('row 24: an owner whose name was taken over finds out on its next acquire', () async {
      final a = owner(), b = owner();
      expect(await a.acquire(), isTrue);
      IsolateNameServer.removePortNameMapping(name);
      expect(await b.acquire(), isTrue);

      expect(await a.acquire(), isFalse);
      expect(a.isOwner, isFalse);
      expect(b.isOwner, isTrue);
    });

    test('row 24: acquire gives up after maxRounds lost registrations', () async {
      // A holder that answers "free" every time but keeps its name: every
      // round loses the registration again.
      final holder = port();
      var pings = 0;
      holder.listen((message) {
        pings++;
        ((message as List)[1] as SendPort).send(IsolateOutboxOwner.freeMessage);
      });
      expect(IsolateNameServer.registerPortWithName(holder.sendPort, name), isTrue);

      expect(await owner().acquire(), isFalse);
      expect(pings, IsolateOutboxOwner.maxRounds);
    });

    test('row 24: an owner that cannot drain now hands the queue to the engine that asks', () async {
      var keep = false;
      final a = owner()..onPeer = () => keep;
      final b = owner();
      expect(await a.acquire(), isTrue);
      expect(await b.acquire(), isTrue);
      expect(a.isOwner, isFalse);
      keep = true;
      expect(await a.acquire(), isFalse);
    });
  });

  group('OutboxDispatcher', () {
    test('row 24: start does not wait for a dead owner to time out', () async {
      final dead = ReceivePort();
      expect(IsolateNameServer.registerPortWithName(dead.sendPort, name), isTrue);
      dead.close();
      const timeout = Duration(milliseconds: 400);
      final sent = <String>[];
      final a = dispatcher(Prefs.forTesting(), owner(pingTimeout: timeout), sent);

      final watch = Stopwatch()..start();
      await a.start();
      expect(watch.elapsed, lessThan(timeout));
      expect(await a.enqueue(entry('e1')), isTrue);
      expect(sent, isEmpty, reason: 'not the owner yet');

      await waitFor(() => sent.isNotEmpty);
      expect(sent, ['e1']);
    });

    test('row 24: two dispatchers on one disk deliver each entry once', () async {
      final prefs = Prefs.forTesting();
      final sentA = <String>[], sentB = <String>[];
      final a = dispatcher(prefs, owner(), sentA);
      final b = dispatcher(prefs, owner(), sentB);
      await a.start();
      await b.start();

      expect(await b.enqueue(entry('e1')), isTrue);
      await a.flush();
      await b.flush();
      await pumpEventQueue();
      expect(sentA, isEmpty, reason: 'b may still be sending it online');

      final grace = timers.where((t) => t.isActive && t.delay == OutboxDispatcher.peerSendGrace);
      expect(grace, isNotEmpty);
      now = t0.add(OutboxDispatcher.peerSendGrace);
      fireTimers();
      await pumpEventQueue();
      await b.flush();

      expect(sentA, ['e1']);
      expect(sentB, isEmpty);
      expect(await platformOutboxKeys(), isEmpty);
    });

    test('row 24: an entry of another engine that was already tried is sent at once', () async {
      final sent = <String>[];
      final a = dispatcher(Prefs.forTesting(), owner(), sent);
      await a.start();
      await writeAsAnotherEngine(entry('tried', attempts: 1));
      await writeAsAnotherEngine(entry('fresh').copyWith(sequence: 5));

      expect(await owner().acquire(), isFalse);
      await waitFor(() => sent.isNotEmpty);
      await a.flush();

      expect(sent, ['tried']);
    });

    test('row 24: an entry another engine stamped before the clock was set goes out after the grace', () async {
      final synced = DateTime.utc(2026, 11, 21, 12);
      now = synced;
      final sent = <String>[];
      final a = dispatcher(Prefs.forTesting(), owner(), sent);
      await a.start();
      await writeAsAnotherEngine(entry('early').copyWith(createdAt: DateTime.utc(1970, 1, 1, 0, 5)));

      expect(await owner().acquire(), isFalse);
      await waitFor(() => timers.any((t) => t.isActive && t.delay == OutboxDispatcher.peerSendGrace));
      expect(sent, isEmpty, reason: 'the other engine may still be sending it online');

      now = synced.add(OutboxDispatcher.peerSendGrace);
      fireTimers();
      await waitFor(() => sent.isNotEmpty);

      expect(sent, ['early']);
    });

    test('row 24: the owner sees entries written by another engine', () async {
      final sent = <String>[];
      final a = dispatcher(Prefs.forTesting(), owner(), sent);
      await a.start();

      await writeAsAnotherEngine(old('other'));
      // The other engine asks for the queue after its write: the owner
      // answers and looks at the disk.
      expect(await owner().acquire(), isFalse);
      await waitFor(() => sent.isNotEmpty);

      expect(sent, ['other']);
    });

    test('row 24: a lone engine never reads past its cache', () async {
      final prefs = _CountingPrefs();
      final sent = <String>[];
      final lone = owner();
      final a = dispatcher(prefs, lone, sent);
      await a.start();
      await a.enqueue(entry('mine'));
      await a.flush();
      a.didChangeAppLifecycleState(AppLifecycleState.paused);
      a.didChangeAppLifecycleState(AppLifecycleState.resumed);
      a.didChangeAppLifecycleState(AppLifecycleState.detached);
      expect(lone.isOwner, isFalse, reason: 'a detached engine lets another one drain');
      a.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await a.enqueue(entry('later'));
      await pumpEventQueue();
      await a.flush();
      expect(await a.pendingCount, 0);
      await a.clear();

      expect(sent, ['mine', 'later']);
      expect(prefs.platformReads, 0);
    });

    test('row 24: a write made while the owner is being asked asks once more', () async {
      final asking = _AskingOwner();
      final b = dispatcher(Prefs.forTesting(), asking, []);
      unawaited(b.start());
      await pumpEventQueue();
      expect(asking.answers, hasLength(1));
      asking.answers.single.complete(false);
      await pumpEventQueue();

      await b.enqueue(old('e1'));
      expect(asking.answers, hasLength(2));
      // The owner is still being asked about e1 when e2 is written.
      await b.enqueue(old('e2'));
      expect(asking.answers, hasLength(2));
      asking.answers.last.complete(false);
      await pumpEventQueue();

      expect(asking.answers, hasLength(3), reason: 'the owner hears about e2 too');
      asking.answers.last.complete(false);
      await pumpEventQueue();
      expect(asking.answers, hasLength(3));
    });

    test('row 24: a queue whose owner fails still drains', () async {
      final sent = <String>[];
      final a = dispatcher(Prefs.forTesting(), _BrokenOwner(), sent);
      await a.start();
      await a.enqueue(entry('alone'));
      await a.flush();

      expect(sent, ['alone']);
    });

    test('row 24: an owner in the background hands the queue over; back in front it asks again', () async {
      final prefs = Prefs.forTesting();
      final sentA = <String>[], sentB = <String>[];
      final ownerA = owner(), ownerB = owner();
      final a = dispatcher(prefs, ownerA, sentA);
      final b = dispatcher(prefs, ownerB, sentB);
      await a.start();
      a.didChangeAppLifecycleState(AppLifecycleState.paused);

      await b.start();
      await waitFor(() => ownerB.isOwner);
      expect(ownerA.isOwner, isFalse);

      // The new owner drains what is on disk, the old owner's entries too.
      await writeAsAnotherEngine(old('queued'));
      await b.flush();
      expect(sentB, ['queued']);

      // Back in front, a asks again; b is in front as well and keeps it.
      a.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await waitFor(() => ownerA.hasPeers && !a.isIdle || ownerB.hasPeers);
      await pumpEventQueue();
      expect(ownerA.isOwner, isFalse);
      expect(ownerB.isOwner, isTrue);

      // Once b leaves, a's next request takes the queue.
      b.didChangeAppLifecycleState(AppLifecycleState.paused);
      await writeAsAnotherEngine(old('later'));
      await a.flush();
      await waitFor(() => ownerA.isOwner);
      await a.flush();
      expect(sentA, ['later']);
    });

    test('row 24: an owner whose queue is switched off hands it over', () async {
      final prefs = Prefs.forTesting();
      final ownerA = owner(), ownerB = owner();
      final a = dispatcher(prefs, ownerA, [], settings: () => const OfflineQueueSettings(enabled: false));
      final b = dispatcher(prefs, ownerB, []);
      await a.start();
      expect(ownerA.isOwner, isTrue);

      await b.start();
      await waitFor(() => ownerB.isOwner);
      expect(ownerA.isOwner, isFalse);
    });

    test('row 24: a non-owner counts, clears and evicts against the disk', () async {
      final prefs = Prefs.forTesting();
      final sentA = <String>[], droppedB = <String>[];
      final a = dispatcher(prefs, owner(), sentA);
      final b = dispatcher(
        prefs,
        owner(),
        [],
        settings: () => const OfflineQueueSettings(maxEntries: 2),
        dropped: droppedB,
      );
      await a.start();
      await b.start();

      expect(await b.enqueue(old('e1')), isTrue);
      expect(await b.enqueue(old('e2')), isTrue);
      await waitFor(() => sentA.length == 2);
      await a.flush();
      expect(await platformOutboxKeys(), isEmpty);
      expect(await b.pendingCount, 0, reason: 'the owner delivered both');

      // Within the refresh interval b counts from memory, then reads again.
      await writeAsAnotherEngine(old('x'));
      expect(await b.pendingCount, 0);
      now = now.add(OutboxDispatcher.peerRefreshInterval);
      expect(await b.pendingCount, 1);

      // A clear reaches what another engine queued a moment ago.
      await writeAsAnotherEngine(old('y'));
      await b.clear();
      expect(await platformOutboxKeys(), isEmpty);

      // No overflow for entries the owner already delivered.
      now = now.add(OutboxDispatcher.peerRefreshInterval);
      expect(await b.enqueue(old('e3')), isTrue);
      expect(await b.enqueue(old('e4')), isTrue);
      await waitFor(() => sentA.length == 4);
      now = now.add(OutboxDispatcher.peerRefreshInterval);
      expect(await b.enqueue(old('e5')), isTrue);
      expect(droppedB, isEmpty);
    });
  });

  group('OutboxStore.refresh', () {
    test('adds entries another engine wrote and drops those it removed', () async {
      final store = OutboxStore(prefs: Prefs.forTesting());
      await store.append(entry('kept'), maxEntries: 500);
      await store.append(entry('gone'), maxEntries: 500);
      await SharedPreferencesStorePlatform.instance.remove('flutter.${entry('gone').storageKey}');
      // Queued by the other engine after these two.
      await writeAsAnotherEngine(entry('new').copyWith(sequence: 10));

      await store.refresh();

      expect(store.snapshot().map((e) => e.id), ['kept', 'new']);
      expect(store.isForeign('new'), isTrue);
      expect(store.isForeign('kept'), isFalse);
    });

    test('an entry stamped before the device clock was set is restamped once, on disk, and expires', () async {
      final unset = DateTime.utc(1970, 1, 1, 0, 5);
      final synced = DateTime.utc(2026, 11, 21, 12);
      final early = entry('early').copyWith(createdAt: unset);
      now = unset;
      final store = OutboxStore(prefs: Prefs.forTesting());
      await store.append(early, maxEntries: 500);

      // Every drain of an owner with peers refreshes before it prunes.
      now = synced;
      await store.refresh();
      expect(await store.pruneExpired(maxAge: const Duration(days: 7), now: now), isEmpty);
      expect(store.snapshot().single.createdAt, synced);
      final disk = (await SharedPreferencesStorePlatform.instance.getAll())['flutter.${early.storageKey}'];
      expect((jsonDecode(disk! as String) as Map)['createdAt'], '2026-11-21T12:00:00.000Z');

      now = synced.add(const Duration(days: 8));
      await store.refresh();
      expect(store.snapshot().single.createdAt, synced, reason: 'not moved by every refresh');
      final expired = await store.pruneExpired(maxAge: const Duration(days: 7), now: now);
      expect(expired.map((e) => e.id), ['early']);
      expect(store.isEmpty, isTrue);
    });

    test('a removal still pending is not brought back', () async {
      final disk = _RefusingStore();
      SharedPreferencesStorePlatform.instance = disk;
      final store = OutboxStore(prefs: Prefs.forTesting());
      await store.append(entry('done'), maxEntries: 500);
      // The removal reached memory, the platform refused it.
      disk.refuseRemovals = true;
      await store.removeById('done');
      disk.refuseRemovals = false;

      await store.refresh();

      expect(store.snapshot(), isEmpty);
    });

    test('an append the platform refused is not brought back', () async {
      final disk = _RefusingStore();
      SharedPreferencesStorePlatform.instance = disk;
      final store = OutboxStore(prefs: Prefs.forTesting());
      // Refused, and so is the put-back: the platform keeps the value.
      disk
        ..refuseKeyContaining = 'refused'
        ..refuseRemovals = true;
      await expectLater(store.append(entry('refused'), maxEntries: 500), throwsA(anything));
      disk
        ..refuseKeyContaining = null
        ..refuseRemovals = false;

      await store.refresh();

      expect(store.snapshot(), isEmpty);
    });

    test('a write still pending keeps memory ahead of the disk', () async {
      final disk = _RefusingStore();
      SharedPreferencesStorePlatform.instance = disk;
      final store = OutboxStore(prefs: Prefs.forTesting());
      await store.append(entry('e'), maxEntries: 500);
      disk
        ..refuseKeyContaining = 'e'
        ..dropRefused = true;
      // Memory moves on, the disk keeps attempts 0 until sync.
      await expectLater(store.replace(entry('e', attempts: 3)), throwsA(anything));
      disk.refuseKeyContaining = null;

      await store.refresh();

      expect(store.snapshot().single.attempts, 3);
    });

    test('an app key written while the queue reads the disk is not rolled back', () async {
      final disk = _SlowReadStore();
      SharedPreferencesStorePlatform.instance = disk;
      final prefs = Prefs.forTesting();
      final store = OutboxStore(prefs: prefs);
      await store.load();
      final app = await SharedPreferences.getInstance();

      disk.armed = true;
      final refreshing = store.refresh();
      await waitFor(() => disk.reading);
      await app.setString('app_key', 'written meanwhile');
      disk.open();
      await refreshing;

      expect(app.getString('app_key'), 'written meanwhile');
    });

    test('the read keeps the identity and the migration marker', () async {
      final prefs = Prefs.forTesting();
      await prefs.setUserId('uid-1');
      await prefs.setOutboxMigration('marker');
      final store = OutboxStore(prefs: prefs);
      await store.load();

      await store.refresh();

      expect(await prefs.getUserId(), 'uid-1');
      expect(await prefs.getOutboxMigration(), 'marker');
    });

    test('an app that moved the plugin prefix leaves the queue as it is', () async {
      final prefs = Prefs.forTesting();
      final store = OutboxStore(prefs: prefs);
      await store.append(entry('kept'), maxEntries: 500);
      // The platform has the queue under another prefix: none under ours.
      final all = await SharedPreferencesStorePlatform.instance.getAll();
      for (final key in all.keys) {
        await SharedPreferencesStorePlatform.instance.remove(key);
        await SharedPreferencesStorePlatform.instance.setValue('String', 'app.$key', all[key]!);
      }

      await store.refresh();

      expect(store.snapshot().map((e) => e.id), ['kept']);
    });
  });
}
