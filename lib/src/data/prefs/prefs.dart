import 'dart:convert';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

class Prefs {
  static const _keyUserId = 'gravity_user_id';
  static const _keyEventLifetime = 'gravity_event_lifetime';
  static const _keyDeviceId = 'gravity_device_id';
  /// The queue as 0.23.0–0.26.2 stored it: one JSON array. Read only to
  /// migrate it to per-entry keys.
  static const _keyOutbox = 'gravity_outbox';

  /// Progress of moving [_keyOutbox] to per-entry keys (see
  /// `OutboxStore.migrateLegacy`). Outside [outboxEntryPrefix] on purpose.
  static const _keyOutboxMigration = 'gravity_outbox_v2_migrated';

  /// Every queued entry lives under its own key with this prefix, so a write
  /// touches one entry and a broken value loses only that entry.
  static const outboxEntryPrefix = 'gravity_outbox_v2:';

  Prefs._() {
    _startLoading();
  }

  /// A separate wrapper for tests: it runs its own load, so a test can give it
  /// the store its `setMockInitialValues` just installed instead of sharing
  /// the one [instance] loaded earlier in the process. Both constructors start
  /// loading right away, and neither remembers an attempt that failed.
  @visibleForTesting
  Prefs.forTesting() {
    _startLoading();
  }

  static Prefs _instance = Prefs._();

  static Prefs get instance => _instance;

  /// Replaces the process-wide wrapper, so a test can make one storage call
  /// fail for the whole SDK. Must be set before the SDK first touches it.
  @visibleForTesting
  static set instance(Prefs value) => _instance = value;

  /// The loaded store, or the attempt in flight. Only a successful attempt is
  /// kept: a first failure memoised here would disable persistence for the
  /// whole process, while the plugin itself drops its failed completer and is
  /// willing to try again.
  Future<SharedPreferences>? _pending;

  void _startLoading() {
    // The load begins with the object, not with the first read.
    unawaited(_prefs.then((_) {}, onError: (_) {}));
  }

  Future<SharedPreferences> get _prefs {
    final pending = _pending;
    if (pending != null) return pending;

    final attempt = SharedPreferences.getInstance();
    _pending = attempt;
    // Registered before any caller's await, so the next call already sees the
    // slot free; it also keeps a rejection nobody waited for from surfacing as
    // an unhandled zone error.
    unawaited(
      attempt.then((_) {}, onError: (_) {
        if (identical(_pending, attempt)) _pending = null;
      }),
    );
    return attempt;
  }

  Future<void> setUserId(String uid) async {
    final token = await getEventLifetime();
    if (token == null) {
      await _writeIdentity(_keyUserId, uid);
    } else {
      await setUserIdentity(uid, token);
    }
  }

  // Keep this key plain: an older SDK must still read the canonical UID.
  Future<String?> getUserId() => _readStringValue(_keyUserId);

  Future<String?> getEventLifetime() async {
    final raw = await _readStringValue(_keyEventLifetime);
    if (raw == null) return null;
    try {
      final value = jsonDecode(raw);
      if (value is Map && value['eventLifetime'] is String &&
          value.containsKey('uid') && value['uid'] == await getUserId()) {
        return value['eventLifetime'] as String;
      }
    } catch (_) {} // A partial or unknown marker cannot authorize binding.
    return null;
  }

  /// Write the intended UID/token marker BEFORE changing the plain UID. A
  /// crash between writes leaves a new token (or an owner mismatch), so old
  /// unbound events cannot adopt the replacement identity.
  /// Marker failure never changes the original UID API's success or error;
  /// its owner check also prevents a stale token authorizing a different UID.
  /// The caller disables binding in memory when the result is false.
  Future<bool> setUserIdentity(String? uid, String token) async {
    var marked = true;
    try {
      await _writeIdentity(_keyEventLifetime,
          jsonEncode({'uid': uid, 'eventLifetime': token}));
    } catch (_) { marked = false; }
    if (uid == null) {
      await removeUserId();
    } else {
      await _writeIdentity(_keyUserId, uid);
    }
    return marked;
  }

  Future<void> setEventLifetime(String token) async {
    final uid = await getUserId();
    await _writeIdentity(_keyEventLifetime,
        jsonEncode({'uid': uid, 'eventLifetime': token}));
  }

  Future<void> removeUserId() async {
    await _removeIdentity(_keyUserId);
  }

  /// Best effort, unlike the uid: no public call promises the device id is
  /// stored, and every request needs one. On a refused write the plugin's
  /// cache keeps the id, so this process goes on with it; the next launch
  /// mints another.
  Future<void> setDeviceId(String deviceId) async {
    await _setStringValue(_keyDeviceId, deviceId);
  }

  Future<String?> getDeviceId() async {
    return _readStringValue(_keyDeviceId);
  }

  /// Every per-entry queue key and its raw value, as this isolate's
  /// SharedPreferences cache has them. A value of another type under a queue
  /// key comes back as null: it cannot be an entry, and must not make the
  /// rest of the queue unreadable.
  Future<Map<String, String?>> readOutboxEntries() async {
    final prefs = await _prefs;
    return {
      for (final key in prefs.getKeys())
        if (key.startsWith(outboxEntryPrefix)) key: _stringOrNull(prefs.get(key)),
    };
  }

  /// The plugin's default key prefix on the platform side.
  static const _platformPrefix = 'flutter.';

  /// [readOutboxEntries] straight from the platform store, so writes made by
  /// another engine of the process show up (row 24). Unlike
  /// `SharedPreferences.reload()` it leaves the cache alone: a key the app
  /// writes meanwhile is not rolled back, and neither is the identity.
  ///
  /// Null when the platform's answer cannot be trusted: the app moved the
  /// plugin off its default prefix (`SharedPreferences.setPrefix`), which
  /// shows as a cached SDK key the platform does not have under it.
  Future<Map<String, String?>?> readOutboxEntriesFromPlatform() async {
    final prefs = await _prefs;
    final stored = await SharedPreferencesStorePlatform.instance.getAllWithParameters(
      GetAllParameters(filter: PreferencesFilter(prefix: '${_platformPrefix}gravity_')),
    );
    final cachedSdkKeys = prefs.getKeys().where((key) => key.startsWith('gravity_'));
    if (prefs.containsKey(_keyDeviceId) && !stored.containsKey('$_platformPrefix$_keyDeviceId')) return null;
    if (stored.isEmpty && cachedSdkKeys.isNotEmpty) return null;
    return {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key.startsWith('$_platformPrefix$outboxEntryPrefix'))
          key.substring(_platformPrefix.length): _stringOrNull(value),
    };
  }

  static String? _stringOrNull(Object? value) => value is String ? value : null;

  /// Throws when the platform refused the write (Android reports the result
  /// of `commit()`): the in-memory copy would then differ from the disk. The
  /// plugin caches a value before the platform sees it, so a refused value is
  /// put back first: a later [readOutboxEntries] in this process must not
  /// find an entry the disk does not have.
  Future<void> writeOutboxEntry(String key, String json) async {
    assert(key.startsWith(outboxEntryPrefix));
    final prefs = await _prefs;
    final previous = _stringOrNull(prefs.get(key));
    bool written;
    try {
      written = await prefs.setString(key, json);
    } catch (_) {
      await _putBack(key, previous);
      rethrow;
    }
    if (!written) {
      await _putBack(key, previous);
      throw StateError('SharedPreferences rejected the outbox entry write');
    }
  }

  /// Throws when the platform refused the removal.
  Future<void> removeOutboxEntry(String key) async {
    assert(key.startsWith(outboxEntryPrefix));
    if (!await _removeValue(key)) throw StateError('SharedPreferences rejected the outbox entry removal');
  }

  /// The legacy single-key queue, if an older SDK left one.
  /// Whatever value is stored there, a String or (left by foreign code)
  /// something else; null when there is none.
  Future<Object?> getOutbox() async {
    final prefs = await _prefs;
    return prefs.get(_keyOutbox);
  }

  /// Replaces the legacy queue with [json] (what a clear left of it, still
  /// waiting for its migration); throws when the platform refused.
  Future<void> setOutbox(String json) async {
    if (!await _setStringValue(_keyOutbox, json)) {
      throw StateError('SharedPreferences rejected the legacy outbox write');
    }
  }

  /// Removes the legacy queue; throws when the platform refused.
  Future<void> removeOutbox() async {
    if (!await _removeValue(_keyOutbox)) throw StateError('SharedPreferences rejected the legacy outbox removal');
  }

  /// The legacy migration marker, or null (also for a value of another type).
  Future<String?> getOutboxMigration() async {
    final prefs = await _prefs;
    return _stringOrNull(prefs.get(_keyOutboxMigration));
  }

  /// Throws when the platform refused the write.
  Future<void> setOutboxMigration(String value) async {
    if (!await _setStringValue(_keyOutboxMigration, value)) {
      throw StateError('SharedPreferences rejected the outbox migration marker');
    }
  }

  /// Throws when the platform refused the removal.
  Future<void> removeOutboxMigration() async {
    if (!await _removeValue(_keyOutboxMigration)) {
      throw StateError('SharedPreferences rejected the outbox migration marker removal');
    }
  }

  /// Identity keys back a promise the public API makes — resetUser() claims
  /// the uid is gone, restoreUserId() that it is stored — so a refused write
  /// is retried once and then told to the caller. A write that throws counts
  /// as refused. The outbox has its own retry machinery and is deliberately
  /// not routed through here.
  Future<void> _writeIdentity(String key, String value) async {
    // Read before writing: the plugin caches a value before the platform sees
    // it, so afterwards this would answer with the refused one.
    final previous = await _readStringValue(key);
    Object? error;
    StackTrace? stackTrace;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        if (await _setStringValue(key, value)) return;
        error = null;
      } catch (e, s) {
        error = e;
        stackTrace = s;
      }
    }
    await _putBack(key, previous);
    if (error != null) Error.throwWithStackTrace(error, stackTrace!);
    throw StateError('SharedPreferences rejected the write of $key');
  }

  /// Best effort: writes [previous] back over a refused value, so readers do
  /// not answer with a uid the device does not have. Re-reading would not do:
  /// Android's commit() changes the platform's own memory before the disk
  /// refuses, and a reload hands the refused value back. The plugin updates
  /// its cache before it calls the platform, so even a put-back the platform
  /// refuses leaves this process reading [previous].
  Future<void> _putBack(String key, String? previous) async {
    try {
      final prefs = await _prefs;
      if (previous == null) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, previous);
      }
    } catch (_) {}
  }

  Future<void> _removeIdentity(String key) async {
    if (await _removeValue(key)) return;
    if (await _removeValue(key)) return;
    // Deliberately no re-read here: the caller asked for this key to be gone.
    // The device may still hold it, but the SDK must stop using a value it was
    // told to drop, and the throw tells the app the device is not clean.
    throw StateError('SharedPreferences rejected the removal of $key');
  }

  Future<bool> _setStringValue(String key, String value) async {
    final prefs = await _prefs;
    return prefs.setString(key, value);
  }

  Future<bool> _removeValue(String key) async {
    final prefs = await _prefs;
    return prefs.remove(key);
  }

  Future<String?> _readStringValue(String key) async {
    final prefs = await _prefs;
    if (prefs.containsKey(key)) {
      return prefs.getString(key);
    } else {
      return null;
    }
  }
}
