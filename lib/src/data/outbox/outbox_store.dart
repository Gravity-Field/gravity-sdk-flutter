import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/utils/clock.dart';

/// Storage reports group by operation and error class, keeping the old phase
/// in extra. Removals (complete, discard, clear, after_delivery) are delete;
/// mutations (persist, update, release, flush sync/adopt, modalRetry and drain
/// refresh) are write. Reads (start, load, flush load, pendingCount and peer
/// refresh) are load;
/// ownership failures are owner. Modal callbacks and best-effort sends are
/// not storage operations and keep their own reports.
enum StorageOperation { write, delete, load, owner }

/// The shared report type for dispatcher failures and best-effort removals.
void reportOutboxStoreError(
  StorageOperation operation,
  Object error,
  StackTrace stackTrace, {
  required String phase,
  Map<String, dynamic>? extra,
  Object? cause,
}) {
  ErrorReporter.instance.report(
    message: 'Event queue storage unavailable: ${operation.name} ${error.runtimeType}',
    level: operation == StorageOperation.write ? 'error' : 'warning',
    section: 'OutboxStore.${operation.name}',
    stacktrace: stackTrace.toString(),
    extra: {'phase': phase, 'description': ErrorReporter.messageForError(error), ...?extra},
    tags: const {'category': 'delivery', 'outcome': 'store_error'},
    cause: cause,
  );
}

/// FIFO persistence for [OutboxEntry] on top of SharedPreferences.
///
/// Every entry lives under its own key ([OutboxEntry.storageKey]), so a
/// mutation writes or removes only the entries it touches and a broken value
/// costs only that entry. The queue is read once, kept in memory in FIFO
/// order ([OutboxEntry.sequence], then [OutboxEntry.createdAt], then
/// [OutboxEntry.id]) and written through; mutations are serialised so a slow
/// write can never overwrite a newer state. Every mutation awaits [load]
/// first, so it can never act on a queue that has not been read yet.
class OutboxStore {
  OutboxStore({Prefs? prefs}) : _prefs = prefs ?? Prefs.instance;

  final Prefs _prefs;
  final List<OutboxEntry> _entries = [];
  Future<void>? _loading;
  Future<void> _writes = Future<void>.value();

  /// Keys of entries gone from memory whose removal the platform refused:
  /// the disk still has them. [sync] retries.
  final Set<String> _pendingRemovals = {};

  /// Keys of entries whose last write failed after a mutation that must not
  /// be rolled back: memory is ahead of the disk. [sync] re-writes them.
  final Set<String> _pendingWrites = {};

  /// Keys of writes the platform refused and memory rolled back. Android's
  /// `commit()` keeps a refused value in the platform's memory, so a reload
  /// can hand it back: [refresh] keeps memory's word for these keys.
  final Set<String> _refused = {};

  /// Ids of entries [refresh] found on disk without having them in memory:
  /// another engine of the process queued them, and may be sending them
  /// online right now.
  final Set<String> _foreign = {};

  /// The largest sequence ever seen or handed out in this process: on disk
  /// (entries of a newer schema included), reserved for a legacy migration
  /// or given to an append. Never decreases, so an entry appended later can
  /// never sort before one appended earlier.
  int _highWater = 0;

  /// Entries [load] and [migrateLegacy] could not read; [reportUnreadable]
  /// sends them as one report.
  int _lost = 0;

  /// Entries of a newer schema left on disk for that SDK version.
  int _futureVersion = 0;

  bool _loaded = false;

  /// Reads the queue once; concurrent and repeated calls share one read.
  /// A failed read is not memoised: the error reaches the caller and the
  /// next call tries again.
  ///
  /// An entry that cannot be read is skipped, counted for
  /// [reportUnreadable] and its key removed (best effort); an entry of a newer
  /// schema is skipped but stays on disk for that SDK version. Entry times
  /// are made sense of ([OutboxEntry.restampedAt]), on disk too: an entry
  /// created in the future, or before the device clock was set, is treated
  /// as created now, but only once the clock is set.
  Future<void> load() {
    return _loading ??= _loadFromDisk();
  }

  Future<void> _loadFromDisk() async {
    final Map<String, String?> stored;
    try {
      stored = await _prefs.readOutboxEntries();
    } catch (_) {
      // Storage itself is unavailable: forget the memoised attempt so the
      // caller can retry later, and let the error through.
      _loading = null;
      rethrow;
    }
    final now = Clock.now();
    // Keys removed below: unreadable values and stale duplicates.
    final unreadable = <String>[];
    final clamped = <OutboxEntry>[];
    for (final MapEntry(:key, :value) in stored.entries) {
      final json = value == null ? null : _decode(value);
      if (json != null && OutboxEntry.isFutureVersion(json)) {
        _futureVersion++;
        final sequence = json['seq'];
        if (sequence is int) _raiseHighWater(sequence);
        continue;
      }
      var entry = json == null ? null : OutboxEntry.fromJson(json);
      // A value that does not belong under its key is not ours to trust.
      if (entry == null || entry.storageKey != key) {
        _lost++;
        unreadable.add(key);
        continue;
      }
      final restamped = entry.restampedAt(now);
      if (restamped != null) {
        entry = restamped;
        clamped.add(entry);
      }
      _raiseHighWater(entry.sequence);
      _entries.add(entry);
    }
    unreadable.addAll(_dropDuplicateIds());
    _entries.sort(_fifo);
    _loaded = true;
    // Best effort and before any mutation can run: load() precedes them all.
    await _removeAll(unreadable);
    for (final entry in clamped) {
      if (!_entries.contains(entry)) continue;
      try {
        await _write(entry);
      } catch (_) {
        _pendingWrites.add(entry.storageKey);
      }
    }
  }

  /// An entry [adoptNamespace] moved whose old key could not be removed is
  /// on disk twice: keeps the copy that has a namespace and returns the keys
  /// of the copies dropped from memory.
  List<String> _dropDuplicateIds() {
    final stale = <String>[];
    final byId = <String, OutboxEntry>{};
    for (final entry in _entries) {
      final other = byId[entry.id];
      if (other != null && (other.namespace ?? '').isNotEmpty) {
        stale.add(entry.storageKey);
        continue;
      }
      if (other != null) stale.add(other.storageKey);
      byId[entry.id] = entry;
    }
    if (byId.length != _entries.length) {
      _entries
        ..clear()
        ..addAll(byId.values);
    }
    return stale;
  }

  /// Reads the queue keys again straight from the platform store, so what
  /// other engines of this process wrote or removed shows up (row 24): an
  /// entry only the disk has joins the queue ([isForeign]), one the disk lost
  /// (another engine delivered or cleared it) leaves it, and the disk's copy
  /// replaces memory's. Memory keeps its word for keys it is ahead of the
  /// disk on: a write [sync] still has to make, a removal the platform
  /// refused (the entry is not brought back) and a write it refused (not
  /// brought back either). Values that cannot be read are skipped and left
  /// for [load] of a later launch.
  ///
  /// The SharedPreferences cache is not touched
  /// ([Prefs.readOutboxEntriesFromPlatform]). Runs serialized with the
  /// queue's own writes, after all of them reached the platform. A no-op
  /// when the platform's answer cannot be trusted.
  Future<void> refresh() async {
    await load();
    await _serialized(() async {
      final stored = await _prefs.readOutboxEntriesFromPlatform();
      if (stored == null) return;
      final inMemory = {for (final entry in _entries) entry.storageKey: entry};
      final onDisk = <String, OutboxEntry>{};
      for (final MapEntry(:key, :value) in stored.entries) {
        if (_pendingRemovals.contains(key) || _refused.contains(key)) continue;
        final json = value == null ? null : _decode(value);
        if (json == null) continue;
        if (OutboxEntry.isFutureVersion(json)) {
          final sequence = json['seq'];
          if (sequence is int) _raiseHighWater(sequence);
          continue;
        }
        var entry = OutboxEntry.fromJson(json);
        if (entry == null || entry.storageKey != key) continue;
        // Entry times are made sense of only by [load] and [pruneExpired],
        // which write the result: a restamp here would stay in memory, keep
        // [pruneExpired] from writing it and move again on every refresh.
        // A time memory already made sense of is kept until the disk has it.
        final held = inMemory[key];
        if (held != null && isPlausibleWallClock(held.createdAt) && !isPlausibleWallClock(entry.createdAt)) {
          entry = OutboxEntry(
            id: entry.id,
            kind: entry.kind,
            createdAt: held.createdAt,
            attempts: entry.attempts,
            body: entry.body,
            url: entry.url,
            anonymousGeneration: entry.anonymousGeneration,
            eventLifetime: entry.eventLifetime,
            namespace: entry.namespace,
            sequence: entry.sequence,
            firstServerErrorAt: _plausibleOrNull(entry.firstServerErrorAt) ?? held.firstServerErrorAt,
          );
        }
        _raiseHighWater(entry.sequence);
        onDisk[key] = entry;
      }
      final merged = <OutboxEntry>[];
      for (final entry in _entries) {
        final key = entry.storageKey;
        final fromDisk = onDisk.remove(key);
        if (_pendingWrites.contains(key) || _refused.contains(key)) {
          merged.add(entry);
        } else if (fromDisk != null) {
          merged.add(fromDisk);
        }
      }
      merged.addAll(onDisk.values);
      _foreign.addAll(onDisk.values.map((e) => e.id));
      _entries
        ..clear()
        ..addAll(merged);
      _dropDuplicateIds();
      _entries.sort(_fifo);
      final ids = {for (final e in _entries) e.id};
      _foreign.retainWhere(ids.contains);
    });
  }

  static DateTime? _plausibleOrNull(DateTime? time) => time != null && isPlausibleWallClock(time) ? time : null;

  /// Whether [refresh] brought the entry with [id] in from another engine.
  bool isForeign(String id) => _foreign.contains(id);

  void _raiseHighWater(int sequence) {
    if (sequence > _highWater) _highWater = sequence;
  }

  static Map<String, dynamic>? _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  static int _fifo(OutboxEntry a, OutboxEntry b) {
    final bySequence = a.sequence.compareTo(b.sequence);
    if (bySequence != 0) return bySequence;
    final byTime = a.createdAt.compareTo(b.createdAt);
    return byTime != 0 ? byTime : a.id.compareTo(b.id);
  }

  /// Moves the queue an SDK of 0.23.0–0.26.2 left under its single key into
  /// per-entry keys of [namespace], after everything already queued and in
  /// the legacy order. Safe to cut short at any point (a failed write, a
  /// killed process): the next launch resumes it without duplicates.
  ///
  /// A marker keyed by the hash of the legacy value records the progress: the
  /// sequence range reserved for the legacy entries, so a resumed migration
  /// puts them where the first attempt would have, ahead of anything queued
  /// in between, and the ids already moved, updated after every entry. A
  /// moved id is never written again, even after it was delivered and left
  /// the queue. Legacy entries this launch loaded from disk go on record
  /// first; if that fails, they sit out this launch. Once every entry is on disk the marker
  /// says so, and only then does the legacy key go: if that removal fails, the
  /// next launch only retries it. Migrated entries join this process's queue
  /// last, so none can be sent while a later launch could still migrate it a
  /// second time. A legacy value of another hash (the app went back to
  /// 0.26.x and queued more) migrates again.
  ///
  /// Unreadable legacy entries, and modal WRIMP of the old format that stored
  /// credentials, are not carried over; they count for [reportUnreadable].
  Future<void> migrateLegacy(String namespace) async {
    await load();
    await _serialized(() async {
      final raw = await _prefs.getOutbox();
      if (raw == null) return;
      if (raw is! String) {
        // Not ours to read; dropping it beats failing on every launch.
        _lost++;
        await _prefs.removeOutbox();
        return;
      }
      final hash = sha256.convert(utf8.encode(raw)).toString();
      final marker = _MigrationMarker.parse(await _prefs.getOutboxMigration());
      final resumed = marker?.hash == hash ? marker : null;
      if (resumed != null && resumed.done) {
        await _removeLegacy();
        return;
      }
      List<Object?>? items;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) items = decoded;
      } on FormatException {
        // Counted below as one lost entry: the real count cannot be known.
      }
      final legacy = items ?? const <Object?>[];
      final base = resumed?.base ?? _highWater;
      _raiseHighWater(base + legacy.length);
      var lost = items == null ? 1 : 0;
      final now = Clock.now();
      final pending = <OutboxEntry>[];
      for (final (index, item) in legacy.indexed) {
        final parsed = item is Map<String, dynamic> ? OutboxEntry.fromJson(item) : null;
        if (parsed == null) {
          lost++;
          continue;
        }
        var entry = parsed.copyWith(namespace: namespace, sequence: base + index + 1);
        entry = entry.restampedAt(now) ?? entry;
        pending.add(entry);
      }
      _lost += lost;
      final legacyIds = {for (final entry in pending) entry.id};
      // Ids on record as moved: never written again, even once delivered and
      // gone from the queue.
      final moved = <String>{...?resumed?.moved};
      var recorded = Set.of(moved);
      final migrated = <OutboxEntry>[];
      try {
        // Legacy entries this launch loaded from disk can be sent now, so
        // they go on record before anything else can fail.
        moved.addAll(_entries.map((e) => e.id).where(legacyIds.contains));
        await _prefs.setOutboxMigration(_MigrationMarker(hash, base, moved, done: false).encode());
        recorded = Set.of(moved);
        for (final entry in pending) {
          if (!moved.add(entry.id)) continue;
          await _write(entry);
          migrated.add(entry);
          // Per entry, not once after the loop: a migration cut short leaves
          // the entries it wrote on disk, where a [refresh] of this launch
          // may read and deliver them; a later launch must know they moved.
          await _prefs.setOutboxMigration(_MigrationMarker(hash, base, moved, done: false).encode());
          recorded = Set.of(moved);
        }
        await _prefs.setOutboxMigration(_MigrationMarker(hash, base, moved, done: true).encode());
        await _removeLegacy();
      } catch (_) {
        // A loaded legacy entry not on record could be sent now and migrated
        // again by a later launch: it waits for that launch instead.
        _entries.removeWhere((e) => legacyIds.contains(e.id) && !recorded.contains(e.id));
        rethrow;
      }
      _entries
        ..addAll(migrated)
        ..sort(_fifo);
    });
  }

  /// Moves entries without a namespace (saved before initialize() set an
  /// api key) into [namespace], keeping their queue position. Each moved
  /// entry is written under its new key before the old key goes; if that
  /// removal fails, [load] keeps the copy with the namespace. Throws on a
  /// failed write: the entries not moved yet stay as they are.
  Future<void> adoptNamespace(String namespace) async {
    assert(namespace.isNotEmpty);
    await load();
    await _serialized(() async {
      for (final entry in List.of(_entries)) {
        if ((entry.namespace ?? '').isNotEmpty) continue;
        final adopted = entry.copyWith(namespace: namespace);
        await _write(adopted);
        final position = _entries.indexWhere((e) => e.id == entry.id);
        if (position != -1) _entries[position] = adopted;
        await _removeAll([entry.storageKey]);
      }
    });
  }

  /// Removes the migrated legacy queue, then its marker. A marker left behind
  /// is harmless: it only matches that same legacy value.
  Future<void> _removeLegacy() async {
    await _prefs.removeOutbox();
    try {
      await _prefs.removeOutboxMigration();
    } catch (_) {}
  }

  /// Sends what [load] and [migrateLegacy] found unreadable so far as one
  /// error, with the entries of a newer schema left on disk in `extra`, and
  /// consumes those counts only after delivery. Calls [onDelivered] then,
  /// or immediately when nothing was lost and no report is needed.
  void reportUnreadable({void Function()? onDelivered}) {
    final lost = _lost;
    final futureVersion = _futureVersion;
    if (lost == 0) {
      onDelivered?.call();
      return;
    }
    ErrorReporter.instance.report(
      message: 'Outbox entries unreadable: $lost lost',
      level: 'error',
      section: 'OutboxStore.load',
      extra: {'lostEntries': lost, 'futureVersion': futureVersion},
      tags: const {'category': 'delivery', 'outcome': 'corrupt_store'},
      onDelivered: () {
        _lost -= lost;
        _futureVersion -= futureVersion;
        onDelivered?.call();
      },
    );
  }

  /// Whether [load] has read the queue.
  bool get isLoaded => _loaded;

  int get length => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  OutboxEntry? get head => _entries.isEmpty ? null : _entries.first;

  List<OutboxEntry> snapshot() => List.unmodifiable(_entries);

  /// Appends [entry] at the end of the queue; when the queue exceeds
  /// [maxEntries] the oldest entries are dropped and returned, optional
  /// entries before modal WRIMP. With only WRIMP remaining, the oldest WRIMP
  /// is evicted. An incoming optional entry may itself be dropped when all
  /// capacity is occupied by modal WRIMP. A [maxEntries] below 1 is treated
  /// as 1.
  ///
  /// Not on disk means not queued: a failed write rolls the append back, so a
  /// drain never sends an entry its caller still owns.
  Future<List<OutboxEntry>> append(OutboxEntry entry, {required int maxEntries}) async {
    final dropped = await appendIfStillWanted(
      entry,
      maxEntries: maxEntries,
      stillWanted: _alwaysWanted,
    );
    return dropped ?? const [];
  }

  static bool _alwaysWanted() => true;

  /// [append] for a caller whose entry can become obsolete while the write
  /// waits its turn behind other mutations. [stillWanted] is asked inside the
  /// serialized mutation, the only place where the answer cannot go stale
  /// between the question and the write; a `no` leaves the queue untouched
  /// and answers null.
  Future<List<OutboxEntry>?> appendIfStillWanted(
    OutboxEntry entry, {
    required int maxEntries,
    required bool Function() stillWanted,
  }) async {
    await load();
    final limit = maxEntries < 1 ? 1 : maxEntries;
    return _transaction(
      () {
        // After every entry queued so far, whatever its clock says.
        final queued = entry.copyWith(sequence: ++_highWater);
        _entries.add(queued);
        final dropped = <OutboxEntry>[];
        while (_entries.length > limit) {
          dropped.add(_removeOverflowEntry());
        }
        final evicted = dropped.where((e) => !identical(e, queued));
        return _Change(
          dropped,
          writes: dropped.any((e) => identical(e, queued)) ? const [] : [queued],
          removals: evicted.map((e) => e.storageKey).toList(),
          removalReason: 'overflow',
        );
      },
      rollbackOnFailure: true,
      precondition: stillWanted,
    );
  }

  /// Drops the oldest entries beyond [maxEntries] and returns them; applies a
  /// lowered limit to what was loaded from disk.
  Future<List<OutboxEntry>> pruneOverflow({required int maxEntries}) async {
    await load();
    final limit = maxEntries < 1 ? 1 : maxEntries;
    final dropped = await _transaction(() {
      if (_entries.length <= limit) return null;
      final dropped = <OutboxEntry>[];
      while (_entries.length > limit) {
        dropped.add(_removeOverflowEntry());
      }
      return _Change(dropped, removals: dropped.map((e) => e.storageKey).toList(), removalReason: 'overflow');
    });
    return dropped ?? const [];
  }

  OutboxEntry _removeOverflowEntry() {
    final optional = _entries.indexWhere((entry) => !entry.isModalImpression);
    return _entries.removeAt(optional == -1 ? 0 : optional);
  }

  /// Forgets the entry with [id]; [reason] says why (`delivered`,
  /// `expired`, `rejected`, …) in the report a refused removal sends. Memory
  /// is updated whatever the disk says: a removal the platform refused is
  /// retried by [sync] and reported once per launch, since the entry could
  /// come back on the next launch.
  Future<void> removeById(String id, {String reason = 'delivered', String phase = 'remove'}) async {
    await load();
    await _transaction(() {
      final removed = _entries.where((e) => e.id == id).toList();
      if (removed.isEmpty) return null;
      _entries.removeWhere((e) => e.id == id);
      return _Change(
        true,
        removals: removed.map((e) => e.storageKey).toList(),
        removalReason: reason,
        removalPhase: phase,
      );
    });
  }

  /// Writes [entry] over the queued entry with the same id; a no-op when the
  /// entry is already gone. The entry keeps its stored namespace and queue
  /// position, whatever the caller built it from.
  Future<void> replace(OutboxEntry entry, {bool Function()? precondition, bool rollbackOnFailure = false}) async {
    await load();
    await _transaction(() {
      final index = _entries.indexWhere((e) => e.id == entry.id);
      if (index == -1) return null;
      final stored = _entries[index];
      final updated = OutboxEntry(
        id: entry.id,
        kind: entry.kind,
        createdAt: entry.createdAt,
        attempts: entry.attempts,
        body: entry.body,
        url: entry.url,
        anonymousGeneration: entry.anonymousGeneration,
        eventLifetime: entry.eventLifetime,
        namespace: stored.namespace,
        sequence: stored.sequence,
        // Set once: a rewrite from an older snapshot cannot clear it.
        firstServerErrorAt: entry.firstServerErrorAt ?? stored.firstServerErrorAt,
      );
      _entries[index] = updated;
      return _Change(true, writes: [updated]);
    }, precondition: precondition, rollbackOnFailure: rollbackOnFailure);
  }

  /// Drops entries whose [OutboxEntry.createdAt] is older than [maxAge]
  /// relative to [now] and returns them. First makes sense of entry times
  /// at [now] ([OutboxEntry.restampedAt]): the device clock may have been
  /// set since the queue was loaded, and an entry stamped before then must
  /// not expire by that stamp. A restamp the platform refuses to write stays
  /// in memory for [sync]; the prune goes on.
  Future<List<OutboxEntry>> pruneExpired({required Duration maxAge, required DateTime now}) async {
    await load();
    try {
      await _transaction(() {
        final restamped = <OutboxEntry>[];
        for (final (index, entry) in _entries.indexed) {
          final updated = entry.restampedAt(now);
          if (updated == null) continue;
          _entries[index] = updated;
          restamped.add(updated);
        }
        return restamped.isEmpty ? null : _Change(true, writes: restamped);
      });
    } catch (_) {
      // Memory is ahead of the disk; [sync] writes it again.
    }
    final dropped = await _transaction(() {
      final dropped = _entries.where((e) => e.isExpired(maxAge, now)).toList();
      if (dropped.isEmpty) return null;
      _entries.removeWhere(dropped.contains);
      return _Change(dropped, removals: dropped.map((e) => e.storageKey).toList(), removalReason: 'expired');
    });
    return dropped ?? const [];
  }

  /// Drops every entry [test] matches, and with it every matching queue key
  /// on disk, the ones [load] skipped included: an entry of a newer schema is
  /// tested as if it were of this one, and a value that cannot be read at all
  /// is removed. A legacy queue not migrated yet keeps only what [test] does
  /// not match, so that part still migrates; the key goes once nothing is
  /// left. Works even when the queue could not be loaded: an unreadable queue
  /// is still data the caller asked to remove.
  ///
  /// Throws when the platform refused a removal or a write; the keys it kept
  /// are retried by [sync].
  Future<void> clearWhere(bool Function(OutboxEntry entry) test, {String phase = 'clear'}) async {
    try {
      await load();
    } catch (_) {
      // Fall through: the keys are listed again below.
    }
    await _serialized(() async {
      final loaded = {for (final entry in _entries) entry.storageKey};
      final keys = <String>{..._entries.where(test).map((e) => e.storageKey), ..._pendingRemovals};
      _Failure? failure;
      try {
        for (final MapEntry(:key, :value) in (await _prefs.readOutboxEntries()).entries) {
          if (loaded.contains(key)) continue;
          if (_matches(value == null ? null : _decode(value), test)) keys.add(key);
        }
      } catch (error, stackTrace) {
        // Remove what is known, then tell the caller the rest may remain.
        failure = (error, stackTrace);
      }
      _entries.removeWhere(test);
      final removal = await _removeAll(keys, phase: phase);
      failure ??= removal;
      try {
        await _clearLegacyWhere(test);
      } catch (error, stackTrace) {
        failure ??= (error, stackTrace);
      }
      if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    });
  }

  /// Whether [test] matches a stored value: one of a newer schema is read as
  /// if it were of this one; one that cannot be read matches.
  static bool _matches(Map<String, dynamic>? json, bool Function(OutboxEntry entry) test) {
    if (json == null) return true;
    final entry = OutboxEntry.fromJson(
      OutboxEntry.isFutureVersion(json) ? {...json, 'v': OutboxEntry.schemaVersion} : json,
    );
    return entry == null || test(entry);
  }

  /// [clearWhere] for the legacy queue. Entries its migration already moved
  /// are not kept: they live under their own keys, or were delivered. The
  /// rest is written back with the migration's progress carried over to the
  /// new value, so a later migration puts it where this one would have.
  Future<void> _clearLegacyWhere(bool Function(OutboxEntry entry) test) async {
    final raw = await _prefs.getOutbox();
    if (raw == null) return;
    List<Object?> items = const [];
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) items = decoded;
      } on FormatException {
        // Nothing readable to keep.
      }
    }
    final marker = raw is String ? _MigrationMarker.parse(await _prefs.getOutboxMigration()) : null;
    final hash = raw is String ? sha256.convert(utf8.encode(raw)).toString() : null;
    final moved = marker != null && marker.hash == hash ? marker.moved : const <String>{};
    final kept = [
      for (final item in items)
        if (item is Map<String, dynamic> && !moved.contains(item['id']) && !_matches(item, test)) item,
    ];
    if (kept.isEmpty) {
      await _prefs.removeOutbox();
      try {
        await _prefs.removeOutboxMigration();
      } catch (_) {
        // Harmless when left: it only matches the legacy value just removed.
      }
      return;
    }
    if (kept.length == items.length) return;
    final rewritten = jsonEncode(kept);
    await _prefs.setOutbox(rewritten);
    if (marker == null || marker.hash != hash) return;
    try {
      await _prefs.setOutboxMigration(
        _MigrationMarker(sha256.convert(utf8.encode(rewritten)).toString(), marker.base, moved, done: false).encode(),
      );
    } catch (_) {
      // Without it the kept entries migrate after everything queued by then.
    }
  }

  /// Re-writes entries and retries removals an earlier failure left behind,
  /// so a delivered entry does not come back from disk on the next launch.
  /// Throws when a write fails again; removals stay best effort.
  Future<void> sync() async {
    await load();
    if (_pendingWrites.isEmpty && _pendingRemovals.isEmpty) return;
    await _serialized(() async {
      for (final key in List.of(_pendingWrites)) {
        final entry = _entries.where((e) => e.storageKey == key).firstOrNull;
        if (entry == null) {
          _pendingWrites.remove(key);
        } else {
          await _write(entry);
        }
      }
      await _removeAll(List.of(_pendingRemovals));
    });
  }

  /// Runs [mutate] and applies the entries it wrote and removed, serialised
  /// with every other mutation so a snapshot can never include or roll back
  /// someone else's change. [mutate] returns `null` to signal "nothing
  /// changed". On a failed write the memory is rolled back when
  /// [rollbackOnFailure] is set, otherwise it stays ahead of the disk and is
  /// re-written by [sync]; either way the error reaches the caller. Removals
  /// run after the writes and never throw (see [removeById]).
  /// [precondition], when given, is asked here rather than at the call site,
  /// where the answer could go stale while the mutation waits its turn.
  Future<T?> _transaction<T>(
    _Change<T>? Function() mutate, {
    bool rollbackOnFailure = false,
    bool Function()? precondition,
  }) {
    return _serialized(() async {
      if (precondition != null && !precondition()) return null;
      final before = rollbackOnFailure ? List.of(_entries) : null;
      final change = mutate();
      if (change == null) return null;
      for (final (index, entry) in change.writes.indexed) {
        try {
          await _write(entry);
        } catch (_) {
          if (before != null) {
            _entries
              ..clear()
              ..addAll(before);
            // Even the writes that landed: memory no longer has them.
            _refused.addAll(change.writes.map((e) => e.storageKey));
          } else {
            _pendingWrites.addAll(change.writes.skip(index).map((e) => e.storageKey));
          }
          rethrow;
        }
      }
      await _removeAll(change.removals, reason: change.removalReason, phase: change.removalPhase);
      return change.result;
    });
  }

  Future<T> _serialized<T>(Future<T> Function() body) {
    final run = _writes.then((_) => body());
    // The chain must survive a failed write, so it keeps only the completion.
    _writes = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _write(OutboxEntry entry) async {
    final key = entry.storageKey;
    await _prefs.writeOutboxEntry(key, jsonEncode(entry.toJson()));
    _pendingWrites.remove(key);
    _pendingRemovals.remove(key);
    _refused.remove(key);
  }

  /// Removes [keys] one by one; a refused one is kept for [sync]. Returns
  /// the first failure, or null when all of them are gone. With a [reason],
  /// a refusal is reported (once per launch: the report type has no reason).
  Future<_Failure?> _removeAll(Iterable<String> keys, {String? reason, String phase = 'remove'}) async {
    _Failure? failure;
    for (final key in keys) {
      _pendingWrites.remove(key);
      try {
        await _prefs.removeOutboxEntry(key);
        _pendingRemovals.remove(key);
        _refused.remove(key);
      } catch (error, stackTrace) {
        _pendingRemovals.add(key);
        failure ??= (error, stackTrace);
      }
    }
    if (failure != null && reason != null) {
      reportOutboxStoreError(
        StorageOperation.delete,
        failure.$1,
        failure.$2,
        phase: phase,
        extra: {'reason': reason},
      );
    }
    return failure;
  }
}

typedef _Failure = (Object, StackTrace);

/// What one mutation changed: its [result], the entries to write and the
/// keys to remove.
class _Change<T> {
  const _Change(
    this.result, {
    this.writes = const [],
    this.removals = const [],
    this.removalReason,
    this.removalPhase = 'remove',
  });

  final T result;
  final List<OutboxEntry> writes;
  final List<String> removals;
  final String removalPhase;

  /// Why the entries were removed, for the report a refused removal sends.
  final String? removalReason;
}

/// Progress of one legacy migration: the hash of the legacy value it is for,
/// the sequence its entries start after, and whether all of them are on disk.
class _MigrationMarker {
  const _MigrationMarker(this.hash, this.base, this.moved, {required this.done});

  final String hash;
  final int base;

  /// Ids written to per-entry keys (or found there) by this migration.
  final Set<String> moved;
  final bool done;

  static _MigrationMarker? parse(String? raw) {
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      final moved = json is Map ? json['moved'] : null;
      if (json is Map &&
          json['hash'] is String &&
          json['base'] is int &&
          json['done'] is bool &&
          moved is List &&
          moved.every((id) => id is String)) {
        return _MigrationMarker(
          json['hash'] as String,
          json['base'] as int,
          moved.cast<String>().toSet(),
          done: json['done'] as bool,
        );
      }
    } on FormatException {
      // An unreadable marker matches nothing: the migration runs again.
    }
    return null;
  }

  String encode() => jsonEncode({'hash': hash, 'base': base, 'moved': moved.toList(), 'done': done});
}
