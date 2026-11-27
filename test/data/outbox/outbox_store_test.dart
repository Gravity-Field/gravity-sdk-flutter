import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/outbox_disk.dart';

/// Fails the first read the way a missing platform plugin would, then behaves
/// like an empty store.
class _FlakyPrefs extends Prefs {
  _FlakyPrefs() : super.forTesting();

  int reads = 0;

  @override
  Future<Map<String, String>> readOutboxEntries() async {
    reads++;
    if (reads == 1) {
      throw MissingPluginException('no prefs plugin');
    }
    return const {};
  }
}

/// Reads fine but loses its first write.
class _FailFirstWritePrefs extends Prefs {
  _FailFirstWritePrefs() : super.forTesting();

  int writes = 0;

  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    writes++;
    if (writes == 1) throw MissingPluginException('no prefs plugin');
    return super.writeOutboxEntry(key, json);
  }
}

/// Lists the queue once, then fails every later listing.
class _FailSecondReadPrefs extends Prefs {
  _FailSecondReadPrefs() : super.forTesting();

  int reads = 0;

  @override
  Future<Map<String, String?>> readOutboxEntries() async {
    if (++reads > 1) throw MissingPluginException('no prefs plugin');
    return super.readOutboxEntries();
  }
}

/// Refuses the next [failures] removals of a queue entry.
class _FailingRemovalPrefs extends Prefs {
  _FailingRemovalPrefs(this.failures) : super.forTesting();

  int failures;

  @override
  Future<void> removeOutboxEntry(String key) async {
    if (failures > 0) {
      failures--;
      throw StateError('SharedPreferences rejected the removal of $key');
    }
    return super.removeOutboxEntry(key);
  }
}

void main() {
  final t0 = DateTime.utc(2026, 8, 28, 11);
  OutboxEntry entry(String id, {DateTime? createdAt, String? namespace}) =>
      OutboxEntry(id: id, kind: OutboxKind.event, createdAt: createdAt ?? t0, body: {'id': id}, namespace: namespace);

  // A separate Prefs wrapper per store: `Prefs.instance` captured its
  // `SharedPreferences.getInstance()` future once, before these tests ran, so
  // it keeps reading that snapshot and would leak state between tests.
  OutboxStore newStore() => OutboxStore(prefs: Prefs.forTesting());

  late List<Map<String, dynamic>> sent;
  late DateTime Function() originalNow;

  Future<List<String>> diskIds() async => (await readDiskOutbox()).map((e) => e['id'] as String).toList();

  Future<Set<String>> outboxKeys() async =>
      (await SharedPreferences.getInstance()).getKeys().where((k) => k.startsWith(Prefs.outboxEntryPrefix)).toSet();

  setUp(() async {
    originalNow = Clock.now;
    SharedPreferences.setMockInitialValues({});
    LoggerManager.instance.configure(LogLevel.none);
    await SessionManager.instance.restoreUserId('store-user');
    sent = [];
    ErrorReporter.sendOverride = sent.add;
    Clock.now = () => t0;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    Clock.now = originalNow;
  });

  test('starts empty and persists appended entries in FIFO order', () async {
    final store = newStore();
    await store.load();
    expect(store.isEmpty, isTrue);
    expect(store.head, isNull);

    await store.append(entry('a'), maxEntries: 10);
    await store.append(entry('b'), maxEntries: 10);
    expect(store.length, 2);
    expect(store.head!.id, 'a');

    expect(await diskIds(), ['a', 'b']);

    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.snapshot().map((e) => e.id), ['a', 'b']);
  });

  test('removeById and replace update disk', () async {
    final store = newStore();
    await store.load();
    await store.append(entry('a'), maxEntries: 10);
    await store.append(entry('b'), maxEntries: 10);

    await store.replace(store.head!.copyWith(attempts: 4));
    await store.removeById('b');

    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.length, 1);
    expect(reloaded.head!.id, 'a');
    expect(reloaded.head!.attempts, 4);
  });

  test('overflow drops the oldest entries and reports them', () async {
    final store = newStore();
    await store.load();
    await store.append(entry('a'), maxEntries: 2);
    await store.append(entry('b'), maxEntries: 2);
    final dropped = await store.append(entry('c'), maxEntries: 2);
    expect(dropped.map((e) => e.id), ['a']);
    expect(store.snapshot().map((e) => e.id), ['b', 'c']);
  });

  test('a maxEntries below 1 still keeps the appended entry', () async {
    final store = newStore();
    await store.load();
    final dropped = await store.append(entry('a'), maxEntries: 0);
    expect(dropped, isEmpty);
    expect(store.snapshot().length, 1);
    expect(store.snapshot().single.id, 'a');
  });

  test('pruneExpired removes entries older than maxAge', () async {
    final store = newStore();
    await store.load();
    await store.append(entry('old', createdAt: t0.subtract(const Duration(days: 8))), maxEntries: 10);
    await store.append(entry('fresh'), maxEntries: 10);
    final dropped = await store.pruneExpired(maxAge: const Duration(days: 7), now: t0);
    expect(dropped.map((e) => e.id), ['old']);
    expect(store.snapshot().map((e) => e.id), ['fresh']);
  });

  test('each entry lives under its own key', () async {
    final store = newStore();
    await store.append(entry('a', namespace: 'ns'), maxEntries: 10);
    await store.append(entry('b', namespace: 'ns'), maxEntries: 10);
    expect(await outboxKeys(), {'gravity_outbox_v2:ns:a', 'gravity_outbox_v2:ns:b'});

    await store.removeById('a');
    expect(await outboxKeys(), {'gravity_outbox_v2:ns:b'});
    expect((await SharedPreferences.getInstance()).containsKey('gravity_outbox'), isFalse);
  });

  test('FIFO order survives a reload', () async {
    final store = newStore();
    // Same millisecond and ids that sort the other way: only the sequence
    // keeps the order.
    await store.append(entry('c'), maxEntries: 10);
    await store.append(entry('b'), maxEntries: 10);
    await store.append(entry('a'), maxEntries: 10);

    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.snapshot().map((e) => e.id), ['c', 'b', 'a']);
    await reloaded.append(entry('d'), maxEntries: 10);
    expect(await diskIds(), ['c', 'b', 'a', 'd']);
  });

  test('row 22: a corrupt entry is skipped and the rest kept', () async {
    final valid = entry('valid').copyWith(sequence: 1);
    final future = {...entry('future').toJson(), 'v': 7};
    SharedPreferences.setMockInitialValues({
      '${Prefs.outboxEntryPrefix}:corrupt': '{not json',
      '${Prefs.outboxEntryPrefix}:list': '[]',
      '${Prefs.outboxEntryPrefix}:future': jsonEncode(future),
      valid.storageKey: jsonEncode(valid.toJson()),
    });
    final store = newStore();
    await store.load();
    expect(sent, isEmpty, reason: 'the load only counts; start() reports');
    store.reportUnreadable();

    expect(store.snapshot().map((e) => e.id), ['valid']);
    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['level'], 'error');
    expect(sent.single['message'], 'Outbox entries unreadable: 2 lost');
    expect((sent.single['tags'] as Map)['section'], 'OutboxStore.load');
    expect(sent.single['extra'], {'lostEntries': 2, 'futureVersion': 1});
    // Unreadable keys go; an entry of a newer schema stays for a newer SDK.
    expect(await outboxKeys(), {valid.storageKey, '${Prefs.outboxEntryPrefix}:future'});

    // One report per launch.
    SharedPreferences.setMockInitialValues({'${Prefs.outboxEntryPrefix}:corrupt': '{not json'});
    final again = newStore();
    await again.load();
    again.reportUnreadable();
    expect(sent, hasLength(1));
  });

  test('row 22: a value of another type loses only that entry', () async {
    final a = entry('a').copyWith(sequence: 1);
    final b = entry('b').copyWith(sequence: 2);
    SharedPreferences.setMockInitialValues({
      '${Prefs.outboxEntryPrefix}:odd': 42,
      a.storageKey: jsonEncode(a.toJson()),
      b.storageKey: jsonEncode(b.toJson()),
    });
    final delivered = <String>[];
    final dispatcher = OutboxDispatcher(
      store: newStore(),
      sender: (e) async => delivered.add(e.id),
      settings: () => const OfflineQueueSettings(),
    );
    await dispatcher.start();
    await dispatcher.flush();

    expect(delivered, ['a', 'b']);
    expect(await outboxKeys(), isEmpty, reason: 'the odd key is removed with the delivered ones');
    expect(sent.single['extra'], containsPair('lostEntries', 1));
  });

  test('row 23: createdAt in the future is clamped to now on load', () async {
    final ahead = OutboxEntry(
      id: 'ahead',
      kind: OutboxKind.event,
      createdAt: t0.add(const Duration(days: 3)),
      body: {
        'data': [
          {'type': 't', 'eventTime': '2026-08-31T11:00:00.000Z'},
        ],
      },
    );
    SharedPreferences.setMockInitialValues({ahead.storageKey: jsonEncode(ahead.toJson())});
    final store = newStore();
    await store.load();

    final loaded = store.snapshot().single;
    expect(loaded.createdAt, t0);
    expect(loaded.body, ahead.body, reason: 'eventTime is the moment of the event and is never rewritten');
    final stored = (await readDiskOutbox()).single;
    expect(stored['body'], ahead.body);
    expect(stored['createdAt'], '2026-08-28T11:00:00.000Z', reason: 'the clamp is written back');
    expect(sent, isEmpty);
  });

  test('row 21: a failed removal is retried by sync and reported once per launch', () async {
    final prefs = _FailingRemovalPrefs(2);
    final store = OutboxStore(prefs: prefs);
    await store.append(entry('a'), maxEntries: 10);
    await store.append(entry('b'), maxEntries: 10);

    await store.removeById('a');
    await store.removeById('b');
    expect(store.isEmpty, isTrue, reason: 'delivered entries are gone from memory');
    expect(await diskIds(), ['a', 'b']);
    expect(sent, hasLength(1), reason: '$sent');
    expect(sent.single['level'], 'warning');
    expect(sent.single['message'], 'Event queue storage unavailable: delete StateError');
    expect(sent.single['extra'], {
      'reason': 'delivered',
      'phase': 'remove',
      'description': 'Bad state: SharedPreferences rejected the removal of ${entry('a').storageKey}',
    });
    expect((sent.single['tags'] as Map)['section'], 'OutboxStore.delete');

    await store.sync();
    expect(await diskIds(), isEmpty);
    expect(sent, hasLength(1));
  });

  test('a failed append rolls back and is not visible', () async {
    final prefs = _FailFirstWritePrefs();
    final store = OutboxStore(prefs: prefs);
    await expectLater(store.append(entry('a'), maxEntries: 10), throwsA(isA<MissingPluginException>()));
    expect(store.isEmpty, isTrue);
    expect(await diskIds(), isEmpty);

    await store.append(entry('b'), maxEntries: 10);
    expect(store.snapshot().map((e) => e.id), ['b']);
    expect(await diskIds(), ['b']);
  });

  test('replace keeps the stored key and position', () async {
    final store = newStore();
    await store.append(entry('a', namespace: 'ns'), maxEntries: 10);
    await store.append(entry('b', namespace: 'ns'), maxEntries: 10);
    // A caller that rebuilt the entry without its storage fields.
    await store.replace(entry('a').copyWith(attempts: 3));

    expect(store.snapshot().map((e) => e.id), ['a', 'b']);
    expect(store.head!.namespace, 'ns');
    expect(await outboxKeys(), {'gravity_outbox_v2:ns:a', 'gravity_outbox_v2:ns:b'});
    expect((await readDiskOutbox()).first['attempts'], 3);
  });

  test('replace from a snapshot without firstServerErrorAt keeps the stored one', () async {
    final first = t0.add(const Duration(minutes: 3));
    final store = newStore();
    await store.append(entry('a'), maxEntries: 10);
    await store.replace(store.head!.copyWith(attempts: 1, firstServerErrorAt: first));
    // An older snapshot, taken before the first server failure.
    await store.replace(entry('a').copyWith(attempts: 2));

    expect(store.head!.firstServerErrorAt, first);
    expect(store.head!.attempts, 2);
    expect((await readDiskOutbox()).single['firstServerErrorAt'], '2026-08-28T11:03:00.000Z');
  });

  test('firstServerErrorAt survives a restart', () async {
    final first = t0.add(const Duration(minutes: 3));
    final store = newStore();
    await store.append(entry('a'), maxEntries: 10);
    await store.replace(store.head!.copyWith(attempts: 1, firstServerErrorAt: first));

    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.head!.firstServerErrorAt, first);
    expect(reloaded.head!.attempts, 1);
  });

  test('row 15: adoptNamespace moves entries without a namespace and keeps their order', () async {
    final store = newStore();
    await store.append(entry('a', namespace: ''), maxEntries: 10);
    await store.append(entry('b', namespace: 'other'), maxEntries: 10);
    await store.append(entry('c'), maxEntries: 10);

    await store.adoptNamespace('first');

    expect(store.snapshot().map((e) => (e.id, e.namespace)), [('a', 'first'), ('b', 'other'), ('c', 'first')]);
    expect(await outboxKeys(), {'gravity_outbox_v2:first:a', 'gravity_outbox_v2:other:b', 'gravity_outbox_v2:first:c'});
    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.snapshot().map((e) => (e.id, e.namespace)), [('a', 'first'), ('b', 'other'), ('c', 'first')]);
  });

  test('row 15: an adopted entry whose old key stayed on disk loads once, with its namespace', () async {
    final store = OutboxStore(prefs: _FailingRemovalPrefs(1));
    await store.append(entry('a', namespace: ''), maxEntries: 10);
    await store.adoptNamespace('first');
    expect(await outboxKeys(), {'gravity_outbox_v2::a', 'gravity_outbox_v2:first:a'});

    // The next launch.
    final reloaded = newStore();
    await reloaded.load();
    expect(reloaded.snapshot().map((e) => (e.id, e.namespace)), [('a', 'first')]);
    expect(await outboxKeys(), {'gravity_outbox_v2:first:a'}, reason: 'the stale copy is removed');
    reloaded.reportUnreadable();
    expect(sent.where((r) => r['level'] == 'error'), isEmpty, reason: 'a stale copy is not a lost entry');
  });

  test('clear removes every queue key, including ones it could not read', () async {
    final valid = entry('valid');
    SharedPreferences.setMockInitialValues({
      ...legacyOutboxSeed([entry('legacy').toJson()]),
      valid.storageKey: jsonEncode(valid.toJson()),
      '${Prefs.outboxEntryPrefix}:future': jsonEncode({...entry('future').toJson(), 'v': 7}),
      'gravity_user_id': 'kept',
    });
    final store = newStore();
    await store.load();
    await store.clearWhere((_) => true);

    expect(await outboxKeys(), isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('gravity_outbox'), isFalse);
    expect(prefs.getString('gravity_user_id'), 'kept');
  });

  OutboxEntry modal(String id) => OutboxEntry(
    id: id,
    kind: OutboxKind.engagement,
    createdAt: t0,
    url: 'http://127.0.0.1/engagement?id=$id',
    body: const {'modalImpression': true},
  );

  bool notModal(OutboxEntry e) => !e.isModalImpression;

  test('clearWhere removes only the entries the test matches, in memory and on disk', () async {
    final store = newStore();
    await store.append(entry('a'), maxEntries: 10);
    await store.append(modal('wrimp'), maxEntries: 10);
    await store.append(entry('b', namespace: 'other'), maxEntries: 10);

    await store.clearWhere(notModal);

    expect(store.snapshot().map((e) => e.id), ['wrimp']);
    expect(await diskIds(), ['wrimp']);
  });

  test('clearWhere keeps an entry of a newer schema the test would keep', () async {
    final futureModal = modal('future-wrimp').copyWith(namespace: 'ns');
    final futureEvent = entry('future-event', namespace: 'ns');
    SharedPreferences.setMockInitialValues({
      futureModal.storageKey: jsonEncode({...futureModal.toJson(), 'v': 7}),
      futureEvent.storageKey: jsonEncode({...futureEvent.toJson(), 'v': 7}),
      '${Prefs.outboxEntryPrefix}ns:broken': '{not json',
    });
    final store = newStore();
    await store.load();

    await store.clearWhere(notModal);

    expect(await outboxKeys(), {futureModal.storageKey});
  });

  test('clearWhere keeps the matching part of a legacy queue not migrated yet', () async {
    final legacyModal = modal('legacy-wrimp').toJson()..['v'] = 1;
    final legacyEvent = entry('legacy-event').toJson()..['v'] = 1;
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacyEvent, legacyModal, 'garbage']));
    final store = newStore();
    await store.load();

    await store.clearWhere(notModal);

    final prefs = await SharedPreferences.getInstance();
    final legacy = jsonDecode(prefs.getString('gravity_outbox')!) as List;
    expect(legacy.map((e) => (e as Map)['id']), ['legacy-wrimp']);

    // It still migrates on the next launch, the WRIMP alone.
    final next = newStore();
    await next.migrateLegacy('ns');
    expect(next.snapshot().map((e) => e.id), ['legacy-wrimp']);
    expect(prefs.containsKey('gravity_outbox'), isFalse);
  });

  test('clearWhere removes a legacy queue that keeps nothing', () async {
    final legacyEvent = entry('legacy-event').toJson()..['v'] = 1;
    SharedPreferences.setMockInitialValues(legacyOutboxSeed([legacyEvent]));
    final store = newStore();
    await store.load();

    await store.clearWhere(notModal);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('gravity_outbox'), isFalse);
  });

  test('clear removes what it loaded even when the keys cannot be listed', () async {
    final prefs = _FailSecondReadPrefs();
    final store = OutboxStore(prefs: prefs);
    await store.append(entry('a'), maxEntries: 10);

    await expectLater(store.clearWhere((_) => true), throwsA(isA<MissingPluginException>()));
    expect(store.isEmpty, isTrue);
    expect(await outboxKeys(), isEmpty, reason: 'the loaded key is removed despite the failed listing');
  });

  test('a mutation before load() keeps what is already on disk', () async {
    final persisted = entry('persisted').copyWith(sequence: 1);
    SharedPreferences.setMockInitialValues({persisted.storageKey: jsonEncode(persisted.toJson())});
    final store = OutboxStore(prefs: Prefs.forTesting());

    // No explicit load(): the mutation must read the queue first.
    await store.append(entry('new'), maxEntries: 10);

    expect(store.snapshot().map((e) => e.id), ['persisted', 'new']);
    expect(await diskIds(), ['persisted', 'new']);
  });

  test('load is idempotent and concurrent mutations serialise on disk', () async {
    final store = newStore();
    await Future.wait([store.load(), store.load()]);
    await Future.wait([
      store.append(entry('a'), maxEntries: 10),
      store.append(entry('b'), maxEntries: 10),
      store.append(entry('c'), maxEntries: 10),
    ]);
    expect(await diskIds(), ['a', 'b', 'c']);
  });

  test('a failed load is not memoised and the next load retries', () async {
    final prefs = _FlakyPrefs();
    final store = OutboxStore(prefs: prefs);

    await expectLater(store.load(), throwsA(isA<MissingPluginException>()));

    await store.load();
    expect(prefs.reads, 2);
    expect(store.isEmpty, isTrue);
  });

  test('a failed append does not roll back a concurrent append', () async {
    final prefs = _FailFirstWritePrefs();
    final store = OutboxStore(prefs: prefs);
    await store.load();

    final a = store.append(entry('a'), maxEntries: 10);
    final b = store.append(entry('b'), maxEntries: 10);
    await expectLater(a, throwsA(isA<MissingPluginException>()));
    await b;

    expect(store.snapshot().map((e) => e.id), ['b'], reason: "'a' never reached the disk, 'b' did");
    expect(await diskIds(), ['b']);
  });
}
