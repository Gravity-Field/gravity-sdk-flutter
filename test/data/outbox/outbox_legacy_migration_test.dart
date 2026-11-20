import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_namespace.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/outbox_disk.dart';
import '../../support/inert_timer.dart';

/// Loses the entry write with the given ordinal, the way a process killed in
/// the middle of the migration would leave it, and refuses the next
/// [legacyRemovalFailures] removals of the legacy key.
class _FlakyMigrationPrefs extends Prefs {
  _FlakyMigrationPrefs({
    this.failWriteAt = 0,
    this.legacyRemovalFailures = 0,
    this.failMarkerAt = 0,
    this.readFailures = 0,
  }) : super.forTesting();

  final int failWriteAt;
  int legacyRemovalFailures;
  final int failMarkerAt;
  int markers = 0;
  int readFailures;
  int writes = 0;

  @override
  Future<void> setOutboxMigration(String value) async {
    if (++markers == failMarkerAt) {
      throw StateError('SharedPreferences rejected the outbox migration marker');
    }
    return super.setOutboxMigration(value);
  }

  @override
  Future<Map<String, String?>> readOutboxEntries() async {
    if (readFailures > 0) {
      readFailures--;
      throw StateError('outbox storage unavailable');
    }
    return super.readOutboxEntries();
  }

  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    writes++;
    if (writes == failWriteAt) throw StateError('killed mid-migration');
    return super.writeOutboxEntry(key, json);
  }

  @override
  Future<void> removeOutbox() async {
    if (legacyRemovalFailures > 0) {
      legacyRemovalFailures--;
      throw StateError('SharedPreferences rejected the legacy outbox removal');
    }
    return super.removeOutbox();
  }
}

class _InertTimer implements Timer {
  @override
  bool get isActive => false;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

void main() {
  final t0 = DateTime.utc(2026, 11, 20, 12);
  final ns = outboxNamespace('k', 's');
  late List<Map<String, dynamic>> sent;
  late DateTime Function() originalNow;
  late Timer Function(Duration, void Function()) originalTimerFactory;
  late bool originalLifecycle;

  final legacy = <Object?>[
    {
      'v': 1,
      'id': 'e1',
      'kind': 'event',
      'createdAt': '2026-11-19T10:00:00.000Z',
      'attempts': 2,
      'body': {
        'sec': 's',
        'device': {'ua': 'ua', 'id': 'd'},
        'data': [
          {'type': 't1', 'eventTime': '2026-11-19T10:00:00.000Z'},
        ],
        'user': {'uid': 'u1', 'ses': 's1'},
        'ctx': {'type': 'CART', 'data': [], 'location': '/c', 'lng': null},
        'options': {'isReturnCounter': false},
      },
    },
    {
      'v': 1,
      'id': 'w1',
      'kind': 'engagement',
      'createdAt': '2026-11-19T10:01:00.000Z',
      'attempts': 0,
      'url': 'https://x/engagement?type=WRIMP',
      'body': {
        'modalImpression': true,
        'scope': 'sc',
        'campaignId': 'c',
        'reservationToken': 't',
        'apiKeyFingerprint': 'fp',
        'urls': ['https://x/engagement?type=WRIMP'],
      },
    },
    {
      'v': 1,
      'id': 'e2',
      'kind': 'event',
      'createdAt': '2026-11-19T10:02:00.000Z',
      'attempts': 0,
      'body': {'sec': 's', 'data': []},
    },
    {'v': 99, 'id': 'future'},
    'not-a-map',
  ];

  Map<String, dynamic> legacyEntry(int index) => legacy[index]! as Map<String, dynamic>;

  Future<bool> legacyKeyPresent() async => (await SharedPreferences.getInstance()).containsKey('gravity_outbox');

  setUp(() async {
    originalNow = Clock.now;
    originalTimerFactory = OutboxDispatcher.timerFactory;
    originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
    SharedPreferences.setMockInitialValues({});
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('migration-user');
    sent = [];
    ErrorReporter.sendOverride = sent.add;
    Clock.now = () => t0;
    OutboxDispatcher.timerFactory = (_, _) => _InertTimer();
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    OutboxDispatcher.lifecycleObserverEnabled = false;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    Clock.now = originalNow;
    OutboxDispatcher.timerFactory = originalTimerFactory;
    OutboxDispatcher.paceTimerFactory = null;
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
  });

  test('a 0.26.x queue moves to per-entry keys without losses', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed(legacy));
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    await store.migrateLegacy(ns);
    store.reportUnreadable();

    final disk = await readDiskOutbox();
    expect(disk.map((e) => e['id']), ['e1', 'w1', 'e2']);
    expect(disk.every((e) => e['ns'] == ns), isTrue);
    expect(disk.first['attempts'], 2);
    // Byte-identical body: the null ctx key stays exactly as 0.26.x stored it.
    expect(disk.first['body'], legacyEntry(0)['body']);
    expect(jsonEncode(disk.first['body']), jsonEncode(legacyEntry(0)['body']));
    expect(disk[1]['url'], legacyEntry(1)['url']);
    expect(disk[1]['body'], legacyEntry(1)['body']);
    expect(store.snapshot().map((e) => e.id), ['e1', 'w1', 'e2']);
    expect(await legacyKeyPresent(), isFalse);

    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['level'], 'error');
    expect(sent.single['message'], 'Outbox entries unreadable: 2 lost');
    expect((sent.single['tags'] as Map)['section'], 'OutboxStore.load');
    expect(sent.single['extra'], {'lostEntries': 2, 'futureVersion': 0});
  });

  test('a migrated entry is sent with the body 0.26.x stored, null ctx key included', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[0]]));
    final store = OutboxStore(prefs: Prefs.forTesting());
    final wire = <String>[];
    final dispatcher = OutboxDispatcher(
      store: store,
      // Api.postEventBody hands the stored map to Dio, which JSON-encodes it.
      sender: (entry) async => wire.add(jsonEncode(entry.body)),
      settings: () => const OfflineQueueSettings(),
      namespace: () => ns,
    );
    await dispatcher.start();
    await dispatcher.flush();

    expect(wire, [jsonEncode(legacyEntry(0)['body'])]);
    expect(wire.single, contains('"lng":null'));
    expect(await readDiskOutbox(), isEmpty);
  });

  test('a migrated entry over 64 KB stays on disk and is delivered', () async {
    // The size limit keeps new bodies off the disk; one 0.26.x already wrote
    // there is kept, since dropping it would lose the event.
    final big = {
      ...legacyEntry(0),
      'body': {
        ...legacyEntry(0)['body'] as Map<String, dynamic>,
        'data': [
          {'type': 'big', 'name': 'x' * 70000, 'eventTime': '2026-11-19T10:00:00.000Z'},
        ],
      },
    };
    expect(utf8.encode(jsonEncode(big['body'])).length, greaterThan(OutboxDispatcher.maxPersistedBodyBytes));
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([big]));
    final store = OutboxStore(prefs: Prefs.forTesting());
    final wire = <String>[];
    final dispatcher = OutboxDispatcher(
      store: store,
      sender: (entry) async => wire.add(jsonEncode(entry.body)),
      settings: () => const OfflineQueueSettings(),
      namespace: () => ns,
    );
    await store.load();
    await store.migrateLegacy(ns);
    expect((await readDiskOutbox()).single['body'], big['body']);

    await dispatcher.start();
    await dispatcher.flush();

    expect(wire, [jsonEncode(big['body'])]);
    expect(await readDiskOutbox(), isEmpty);
    expect(sent, isEmpty, reason: '$sent');
  });

  test('migration interrupted after the first entry resumes without duplicates', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed(legacy));
    final killed = OutboxStore(prefs: _FlakyMigrationPrefs(failWriteAt: 2));
    await killed.load();
    await expectLater(killed.migrateLegacy(ns), throwsA(isA<StateError>()));
    expect((await readDiskOutbox()).map((e) => e['id']), ['e1']);
    expect(await legacyKeyPresent(), isTrue, reason: 'the legacy queue goes only after every entry is on disk');
    expect(killed.snapshot(), isEmpty, reason: 'e1 sent now would be migrated and sent again on the next launch');

    final relaunched = OutboxStore(prefs: Prefs.forTesting());
    await relaunched.load();
    await relaunched.migrateLegacy(ns);

    final disk = await readDiskOutbox();
    expect(disk.map((e) => e['id']), ['e1', 'w1', 'e2']);
    expect(relaunched.snapshot().map((e) => e.id), ['e1', 'w1', 'e2']);
    expect(await legacyKeyPresent(), isFalse);

    // A third launch finds nothing left to migrate and changes nothing.
    final third = OutboxStore(prefs: Prefs.forTesting());
    await third.load();
    await third.migrateLegacy(ns);
    expect(third.snapshot().map((e) => e.id), ['e1', 'w1', 'e2']);
  });

  test('migration merges into an existing v2 queue (downgrade then upgrade)', () async {
    final upgraded = OutboxEntry.fromJson(legacyEntry(0))!.copyWith(namespace: ns, sequence: 1);
    SharedPreferences.setMockInitialValues({
      ...legacyOutboxSeed([legacy[0], legacy[2]]),
      upgraded.storageKey: jsonEncode(upgraded.toJson()),
    });
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    await store.migrateLegacy(ns);

    expect((await readDiskOutbox()).map((e) => e['id']), ['e1', 'e2']);
    expect(store.snapshot().map((e) => e.id), ['e1', 'e2']);
    expect(await legacyKeyPresent(), isFalse);
    expect(sent, isEmpty);
  });

  test('a legacy WRIMP that stored credentials is not migrated and counts as lost', () async {
    SharedPreferences.setMockInitialValues(
      legacyOutboxSeed([
        legacy[0],
        {
          ...legacyEntry(1),
          'id': 'old-wrimp',
          'body': {...legacyEntry(1)['body'] as Map<String, dynamic>, 'apiKey': 'SECRET'},
        },
      ]),
    );
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    await store.migrateLegacy(ns);
    store.reportUnreadable();

    final disk = await readDiskOutbox();
    expect(disk.map((e) => e['id']), ['e1']);
    expect(jsonEncode(disk), isNot(contains('SECRET')));
    expect(await legacyKeyPresent(), isFalse);
    expect(sent.single['extra'], containsPair('lostEntries', 1));
  });

  test('a failed legacy removal keeps migrated entries out of this launch and is only retried next time', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed(legacy));
    final first = OutboxStore(prefs: _FlakyMigrationPrefs(legacyRemovalFailures: 1));
    await first.load();
    await expectLater(first.migrateLegacy(ns), throwsA(isA<StateError>()));
    expect(first.snapshot(), isEmpty, reason: 'not sendable before the legacy queue is gone');
    expect((await readDiskOutbox()).map((e) => e['id']), ['e1', 'w1', 'e2']);
    expect(await legacyKeyPresent(), isTrue);

    final second = OutboxStore(prefs: Prefs.forTesting());
    await second.load();
    // The entries are queued from disk now; one of them is delivered.
    await second.removeById('e1');
    await second.migrateLegacy(ns);
    expect(second.snapshot().map((e) => e.id), ['w1', 'e2'], reason: 'e1 is not migrated again');
    expect((await readDiskOutbox()).map((e) => e['id']), ['w1', 'e2']);
    expect(await legacyKeyPresent(), isFalse);
  });

  test('two failed legacy removals in a row, then success: no duplicates', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed(legacy));
    final prefs = _FlakyMigrationPrefs(legacyRemovalFailures: 2);
    final first = OutboxStore(prefs: prefs);
    await first.load();
    await expectLater(first.migrateLegacy(ns), throwsA(isA<StateError>()));

    final second = OutboxStore(prefs: prefs);
    await second.load();
    await second.removeById('e1');
    await expectLater(second.migrateLegacy(ns), throwsA(isA<StateError>()));
    expect(second.snapshot().map((e) => e.id), ['w1', 'e2']);
    await second.removeById('w1');

    final third = OutboxStore(prefs: prefs);
    await third.load();
    await third.migrateLegacy(ns);
    expect(third.snapshot().map((e) => e.id), ['e2']);
    expect((await readDiskOutbox()).map((e) => e['id']), ['e2']);
    expect(await legacyKeyPresent(), isFalse);
  });

  test('a legacy queue rewritten by a rollback to 0.26.x migrates again', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[0]]));
    final first = OutboxStore(prefs: _FlakyMigrationPrefs(legacyRemovalFailures: 1));
    await first.load();
    await expectLater(first.migrateLegacy(ns), throwsA(isA<StateError>()));

    // 0.26.x ran in between: it delivered e1 and queued e2 under the old key.
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith(Prefs.outboxEntryPrefix)).toList()) {
      await prefs.remove(key);
    }
    await prefs.setString('gravity_outbox', jsonEncode([legacy[2]]));

    final second = OutboxStore(prefs: Prefs.forTesting());
    await second.load();
    await second.migrateLegacy(ns);
    expect(second.snapshot().map((e) => e.id), ['e2']);
    expect((await readDiskOutbox()).map((e) => e['id']), ['e2']);
    expect(await legacyKeyPresent(), isFalse);
  });

  test('an event queued while a migration is unfinished stays behind the legacy entries', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[0], legacy[2]]));
    final first = OutboxStore(prefs: _FlakyMigrationPrefs(failWriteAt: 2));
    await first.load();
    await expectLater(first.migrateLegacy(ns), throwsA(isA<StateError>()));
    await first.append(
      OutboxEntry(id: 'n1', kind: OutboxKind.event, createdAt: t0, body: const {'n': 1}, namespace: ns),
      maxEntries: 10,
    );

    final relaunched = OutboxStore(prefs: Prefs.forTesting());
    await relaunched.load();
    await relaunched.migrateLegacy(ns);
    expect(relaunched.snapshot().map((e) => e.id), ['e1', 'e2', 'n1'], reason: 'oldest first');
    expect((await readDiskOutbox()).map((e) => e['id']), ['e1', 'e2', 'n1']);

    await relaunched.append(
      OutboxEntry(id: 'n2', kind: OutboxKind.event, createdAt: t0, body: const {'n': 2}, namespace: ns),
      maxEntries: 10,
    );
    final third = OutboxStore(prefs: Prefs.forTesting());
    await third.load();
    expect(third.snapshot().map((e) => e.id), ['e1', 'e2', 'n1', 'n2']);
  });

  test('a legacy value of another type is dropped once, not failed on every launch', () async {
    SharedPreferences.setMockInitialValues({'gravity_outbox': 42});
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    await store.migrateLegacy(ns);
    store.reportUnreadable();

    expect(await legacyKeyPresent(), isFalse);
    expect(store.isEmpty, isTrue);
    expect(sent.single['extra'], containsPair('lostEntries', 1));
  });

  test('lost entries of the load and the migration make one report with their sum', () async {
    final future = {...OutboxEntry.fromJson(legacyEntry(2))!.copyWith(namespace: ns, sequence: 7).toJson(), 'v': 3, 'id': 'future'};
    SharedPreferences.setMockInitialValues({
      ...legacyOutboxSeed(legacy),
      '${Prefs.outboxEntryPrefix}$ns:broken': '{not json',
      '${Prefs.outboxEntryPrefix}$ns:future': jsonEncode(future),
    });
    final dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: Prefs.forTesting()),
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => ns,
    );
    await dispatcher.start();

    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['message'], 'Outbox entries unreadable: 3 lost');
    expect(sent.single['extra'], {'lostEntries': 3, 'futureVersion': 1});
    // The newer entry stays for its SDK, and migrated entries come after it.
    final disk = await readDiskOutbox();
    expect(disk.map((e) => e['id']), ['future', 'e1', 'w1', 'e2']);
  });

  test('only entries of a newer schema are not an error', () async {
    final future = {...OutboxEntry.fromJson(legacyEntry(2))!.copyWith(namespace: ns, sequence: 1).toJson(), 'v': 3, 'id': 'future'};
    SharedPreferences.setMockInitialValues({'${Prefs.outboxEntryPrefix}$ns:future': jsonEncode(future)});
    final dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: Prefs.forTesting()),
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => ns,
    );
    await dispatcher.start();
    expect(sent, isEmpty);
    expect(await readDiskOutbox(), hasLength(1));
  });

  group('a migration that keeps failing while its entries are delivered', () {
    final queue = <Object?>[
      for (final id in ['e1', 'e2', 'e3'])
        {...legacyEntry(2), 'id': id},
    ];
    late List<String> delivered;

    Future<void> launch(Prefs prefs) async {
      final dispatcher = OutboxDispatcher(
        store: OutboxStore(prefs: prefs),
        sender: (entry) async => delivered.add(entry.id),
        settings: () => const OfflineQueueSettings(),
        namespace: () => ns,
      );
      await dispatcher.start();
      await dispatcher.flush();
    }

    setUp(() {
      delivered = [];
      SharedPreferences.setMockInitialValues(legacyOutboxSeed(queue));
    });

    test('an entry delivered between two failed attempts is not migrated again', () async {
      await launch(_FlakyMigrationPrefs(failWriteAt: 2)); // e1 written, e2 lost
      expect(delivered, isEmpty);
      await launch(_FlakyMigrationPrefs(failWriteAt: 1)); // e1 loaded and sent, e2 lost again
      expect(delivered, ['e1']);
      await launch(Prefs.forTesting());

      expect(delivered, ['e1', 'e2', 'e3'], reason: 'each exactly once');
      expect(await readDiskOutbox(), isEmpty);
      expect(await legacyKeyPresent(), isFalse);
    });

    test('an entry another engine read from disk after a failed write is not migrated again', () async {
      final first = OutboxStore(prefs: _FlakyMigrationPrefs(failWriteAt: 2)); // e1 written, e2 lost
      await expectLater(first.migrateLegacy(ns), throwsStateError);
      // A peer's refresh reads what the cut-short migration left on disk;
      // the owner delivers it.
      await first.refresh();
      expect(first.snapshot().map((e) => e.id), ['e1']);
      await first.removeById('e1');

      final next = OutboxStore(prefs: Prefs.forTesting());
      await next.migrateLegacy(ns);
      expect(next.snapshot().map((e) => e.id), ['e2', 'e3'], reason: 'e1 was delivered once already');
    });

    test('a loaded entry the marker could not record waits for a later launch', () async {
      // e1 written, then killed before the marker recorded it.
      await launch(_FlakyMigrationPrefs(failMarkerAt: 2));
      // e1 loaded; recording it fails, so it must not go out now.
      await launch(_FlakyMigrationPrefs(failMarkerAt: 1));
      expect(delivered, isEmpty);
      await launch(Prefs.forTesting());

      expect(delivered, ['e1', 'e2', 'e3'], reason: 'each exactly once');
      expect(await legacyKeyPresent(), isFalse);
    });
  });

  test('lost entries are reported by the first later read when start() could not read the queue', () async {
    SharedPreferences.setMockInitialValues({'${Prefs.outboxEntryPrefix}$ns:broken': '{not json'});
    final dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: _FlakyMigrationPrefs(readFailures: 1)),
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => ns,
    );
    await dispatcher.start();
    final unreadable = sent.where((r) => r['message'].toString().startsWith('Outbox entries unreadable'));
    expect(unreadable, isEmpty);

    expect(await dispatcher.load(), isTrue);
    expect(await dispatcher.load(), isTrue);
    expect(unreadable, hasLength(1));
    expect(unreadable.single['extra'], {'lostEntries': 1, 'futureVersion': 0});
  });

  test('migrated entries follow the queue already on disk', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[2]]));
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    await store.append(
      OutboxEntry(id: 'n1', kind: OutboxKind.event, createdAt: t0, body: const {'n': 1}, namespace: ns),
      maxEntries: 10,
    );
    await store.migrateLegacy(ns);
    await store.append(
      OutboxEntry(id: 'n2', kind: OutboxKind.event, createdAt: t0, body: const {'n': 2}, namespace: ns),
      maxEntries: 10,
    );

    expect(store.snapshot().map((e) => e.id), ['n1', 'e2', 'n2']);
    expect((await readDiskOutbox()).map((e) => e['id']), ['n1', 'e2', 'n2']);
  });

  test('start() migrates into the namespace of the first initialize', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[0], legacy[2]]));
    final dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: Prefs.forTesting()),
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => ns,
    );
    await dispatcher.start();

    final disk = await readDiskOutbox();
    expect(disk.map((e) => e['id']), ['e1', 'e2']);
    expect(disk.map((e) => e['ns']), [ns, ns]);
    expect(await legacyKeyPresent(), isFalse);
  });

  test('nothing is migrated before the namespace is known', () async {
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacy[0], legacy[2]]));
    final dispatcher = OutboxDispatcher(
      store: OutboxStore(prefs: Prefs.forTesting()),
      sender: (_) async {},
      settings: () => const OfflineQueueSettings(enabled: false),
      namespace: () => '',
    );
    await dispatcher.start();

    expect(await readDiskOutbox(), isEmpty);
    expect(await legacyKeyPresent(), isTrue);
    expect(await dispatcher.pendingCount, 0);
  });

  test('the SDK namespace is empty until an api key is set', () {
    expect(GravityRepo.queueNamespace('', ''), '');
    expect(GravityRepo.queueNamespace('', 's'), '');
    expect(GravityRepo.queueNamespace('k', ''), outboxNamespace('k', ''));
    expect(GravityRepo.queueNamespace('k', 's'), ns);
    expect(ns, matches(RegExp(r'^[0-9a-f]{16}$')));
    expect(outboxNamespace('k', 's'), isNot(outboxNamespace('ks', '')), reason: 'key and section stay apart');
  });
}
