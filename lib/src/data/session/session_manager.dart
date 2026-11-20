import 'dart:async';
import 'package:uuid/uuid.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/models/external/user.dart';

/// Manages user session.
/// Prevents duplicate session initialization when multiple requests happen at the same time.
class SessionManager {
  SessionManager._();

  static final SessionManager instance = SessionManager._();

  /// Runs inside the serialized response/write queue right before the uid reaches
  /// Prefs; tests use it to hold a write in flight.
  @visibleForTesting
  static Future<void> Function(String uid)? beforeUserIdWrite;

  String? _userIdCache;
  String? _sessionIdCache;

  Future<void>? _sessionInitializationFuture;
  Future<void>? _identityReplacementFuture;

  int _generation = 0;
  int get generation => _generation;

  int _anonymousGeneration = 0;
  int get anonymousGeneration => _anonymousGeneration;
  String? _eventLifetimeToken;
  bool _eventLifetimeKnown = false;
  int? _lastLifetimeWarning;

  /// Custom changes invalidate queued ownership only; the live anonymous
  /// session and its durable lifetime are unchanged.
  void endQueuedAnonymousOwnership() => _anonymousGeneration++;

  void _warnLifetimeFailure() {
    if (_lastLifetimeWarning == _generation) return;
    _lastLifetimeWarning = _generation;
    try { talker.warning('Event lifetime could not be persisted; affected events remain anonymous'); } catch (_) {}
  }

  /// Reserve this read alongside the event's user snapshot before yielding.
  Future<String?> captureEventLifetime(Future<User?> userSnapshot) {
    if (_eventLifetimeKnown) return Future.value(_eventLifetimeToken);
    final capturedGeneration = _generation;
    String? token;
    return _enqueueIdentityUpdate(() async {
      User? user;
      try { user = await userSnapshot; }
      catch (_) { return; } // The event's existing catch owns this failure.
      if (user?.uid != null || user?.custom != null) return;
      try {
        token = await Prefs.instance.getEventLifetime();
        if (token == null) {
          final created = const Uuid().v4();
          await Prefs.instance.setEventLifetime(created);
          token = created;
        }
        if (capturedGeneration == _generation) {
          _eventLifetimeToken = token;
          _eventLifetimeKnown = true;
        }
      } catch (_) {
        token = null;
        _warnLifetimeFailure();
      }
    }).then((_) => token);
  }

  Future<String?> readEventLifetime() {
    String? token;
    return _enqueueIdentityUpdate(() async {
      try {
        final stored = await Prefs.instance.getEventLifetime();
        if (!_eventLifetimeKnown || stored == _eventLifetimeToken) token = stored;
      } catch (_) { _warnLifetimeFailure(); }
    }).then((_) => token);
  }

  /// Check the durable lifetime after pending identity commits. The outbox
  /// rechecks generations when its write starts; that is the binding point.
  /// Its storage must not hold the identity queue while the write completes.
  Future<void> bindEventLifetime(String token, int generation, int processGeneration,
      Future<void> Function() persist) async {
    final stored = await readEventLifetime();
    if (stored != token || generation != _generation ||
        processGeneration != _anonymousGeneration) {
      return;
    }
    await persist();
  }

  /// Completes and is replaced on every generation bump, so a waiter parked
  /// behind an older gate can move on without waiting for that gate's owner.
  Completer<void> _generationChanged = Completer<void>();

  void _bumpGeneration() {
    _generation++;
    final changed = _generationChanged;
    _generationChanged = Completer<void>();
    changed.complete();
  }

  /// Called (in a microtask) when the stored server uid becomes known to this
  /// process or changes: after the first successful request of a cold start,
  /// after [resetSession] (with null) and after [restoreUserId]. Reading the
  /// uid is not a change; neither is a server answer echoing the current one.
  void Function(String? uid)? onUserIdChanged;

  /// The last uid handed to [onUserIdChanged]; compared and updated only at
  /// the point of a successful write, inside the write queue, so concurrent
  /// writes of one uid cannot report it twice.
  String? _notifiedUid;

  /// The uid this process has seen on the device. Reading storage is neither a
  /// session nor a change of user, so it stays out of the caches above and out
  /// of [onUserIdChanged]; it is what a request raised before the first server
  /// answer can still name as its user.
  String? _observedUserId;

  /// The identity the device is known to hold, without a session — null until
  /// some read has answered in this process, and again from the moment a reset
  /// or restore says the user is changing.
  User? get observedUser => _observedUserId == null ? null : User(uid: _observedUserId);

  /// Freezes the identity of a newly raised event without waiting for the
  /// session response. On cold start, reserve a storage read now, before a
  /// later reset can remove the uid. An event raised after a replacement
  /// began must not pick up the uid that replacement is dropping.
  Future<User?> snapshotEventUser(User? customUser) {
    if (customUser != null) return Future.value(customUser);
    final uid = _userIdCache ?? _observedUserId;
    final ses = _sessionIdCache;
    if (uid != null || _identityReplacementFuture != null) {
      return Future.value(uid == null ? null : User(uid: uid, ses: ses));
    }
    return _readUserInIdentityQueue().then(
      (user) => User(uid: user.uid, ses: user.ses ?? ses),
    );
  }

  /// Records a uid a read of storage returned. [capturedGeneration] is the
  /// generation taken before that read: a reset or restore since then has
  /// already said who the user is now, and an older answer may not undo it.
  void noteObservedUserId(String? uid, int capturedGeneration) {
    if (capturedGeneration != _generation) return;
    _observedUserId = uid;
  }

  /// The identity the next request must carry, after any session
  /// initialization in flight.
  ///
  /// With [toleratesForeignFailure] the failure of an initialization this
  /// caller does not own is not adopted as its own: the caller parks behind
  /// whoever takes over and otherwise moves on with what is known. A failure
  /// of the storage read below always reaches the caller.
  Future<User?> getUser(User? customUser, {bool toleratesForeignFailure = false}) async {
    if (customUser != null) {
      return customUser;
    }

    while (true) {
      // Taken before the wait: a reset or restore that lands at any point from
      // here to the end of the read below has already said who the user is,
      // and an answer read around it may not be kept or handed out.
      final capturedGeneration = _generation;

      if (toleratesForeignFailure) {
        while (true) {
          try {
            await _awaitSessionGate();
            break;
          } catch (_) {
            // The owner reports its own failure and has already released the
            // gate; loop to park behind its successor, if one took over.
          }
        }
      } else {
        await _awaitSessionGate();
      }

      if (capturedGeneration != _generation) continue;
      final user = await getUserAfterIdentityUpdates();
      if (capturedGeneration != _generation) continue;
      return user;
    }
  }

  /// Reads a complete cached pair, or storage after pending identity writes.
  /// Does not wait for the session gate: its owner must also use this path.
  Future<User> getUserAfterIdentityUpdates({Future<String?> Function()? readStoredUserId}) async {
    while (true) {
      final capturedGeneration = _generation;
      if (_userIdCache != null && _sessionIdCache != null) {
        return User(uid: _userIdCache, ses: _sessionIdCache);
      }
      final user = await _readUserInIdentityQueue(readStoredUserId: readStoredUserId);
      if (capturedGeneration != _generation) continue;
      return user;
    }
  }

  Future<User> _readUserInIdentityQueue({Future<String?> Function()? readStoredUserId}) async {
    final capturedGeneration = _generation;
    late User user;
    // Reserve a FIFO position instead of chasing a changing queue tail.
    // Prefs exposes provisional uid writes, so the read must also finish
    // before later writes can start and change the pair underneath it.
    await _enqueueIdentityUpdate(() async {
      if (_userIdCache != null && _sessionIdCache != null) {
        user = User(uid: _userIdCache, ses: _sessionIdCache);
        return;
      }
      final ses = _sessionIdCache;
      final uid = await (readStoredUserId ?? Prefs.instance.getUserId)();
      noteObservedUserId(uid, capturedGeneration);
      user = User(uid: uid, ses: ses);
    });
    return user;
  }

  /// The server-assigned uid of the anonymous session, waiting for an
  /// initialization in flight. Null until the server has assigned one.
  Future<String?> loadUserId() async => (await getUser(null))?.uid;

  /// Parks behind the current gate until none is stored. A reset or restore
  /// bumps the generation and replaces the gate: the waiter is released at
  /// once (without waiting for the old owner's network round trip) and parks
  /// behind whatever gate is stored then (the replacing write may still hold
  /// its own). An old gate failing later says nothing about the current
  /// session: its error is dropped. A failure of the current generation is
  /// rethrown.
  Future<void> _awaitSessionGate() async {
    while (true) {
      final gate = _sessionInitializationFuture;
      if (gate == null) {
        return;
      }
      final capturedGeneration = _generation;
      try {
        // Future.any keeps listening to the loser, so an old gate's late
        // error never surfaces as an unhandled zone error.
        await Future.any([gate, _generationChanged.future]);
      } catch (_) {
        if (capturedGeneration == _generation) {
          rethrow;
        }
      }
    }
  }

  User? getCachedUser() {
    if (_userIdCache != null || _sessionIdCache != null) {
      return User(uid: _userIdCache, ses: _sessionIdCache);
    }
    return null;
  }

  // Serializes whole accepted responses, including ses-only answers, with
  // identity writes. The awaits inside Prefs must neither reorder responses
  // nor let stale cleanup erase a newer generation's uid.
  Future<void> _identityUpdates = Future<void>.value();

  /// Detaches work left in a disposed test zone before the next test resets
  /// the session. Only call between tests, when old work will not be resumed.
  @visibleForTesting
  void resetIdentityQueueForTests() {
    _identityUpdates = Future<void>.value();
    beforeUserIdWrite = null;
  }

  Future<void> _enqueueIdentityUpdate(Future<void> Function() op) {
    final run = _identityUpdates.then((_) => op());
    // Callers observe errors through `run`; the chain itself must survive.
    _identityUpdates = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _writeUserId(String uid, {String? eventLifetime}) async {
    // A refused boundary keeps the old disk record, but the next successful
    // response belongs to the new in-memory lifetime. Persist its marker first
    // so a restarted dispatcher cannot bind old entries to this later UID.
    final lifetime = eventLifetime ?? (_eventLifetimeKnown
        ? (_eventLifetimeToken ??= const Uuid().v4()) : null);
    final hook = beforeUserIdWrite;
    if (hook != null) {
      await hook(uid);
    }
    if (lifetime == null) {
      await Prefs.instance.setUserId(uid);
    } else {
      if (!await Prefs.instance.setUserIdentity(uid, lifetime)) {
        if (_eventLifetimeToken == lifetime) _eventLifetimeToken = null;
        _warnLifetimeFailure();
      }
    }
  }

  /// Records [uid] as the one the listener knows and notifies it if that is a
  /// change. Called only from inside the write queue, after the write landed.
  void _noteUserId(String? uid) {
    if (uid == _notifiedUid) {
      return;
    }
    _notifiedUid = uid;
    final listener = onUserIdChanged;
    if (listener != null) {
      // Off the write chain: a throwing listener must not break later writes.
      scheduleMicrotask(() => listener(uid));
    }
  }

  /// Whether [_userIdCache] is known to match the disk. A uid learned from a
  /// delivered response is cached even when the write failed, so waiters do
  /// not fall back to a cold start, but the next answer carrying it must try
  /// the write again instead of treating the cache as proof.
  bool _userIdOnDisk = false;

  void _reportStorageFailure(Object error, StackTrace stackTrace) {
    ErrorReporter.instance.report(
      message: ErrorReporter.messageForError(error),
      level: 'warning',
      section: 'SessionManager.saveUser',
      stacktrace: stackTrace.toString(),
      tags: const {'category': 'session'},
      cause: error,
    );
  }

  Future<void> saveUser(User? customUser, User? serverUser, int capturedGeneration) async {
    if (capturedGeneration != _generation) {
      return;
    }
    if (customUser != null) {
      return;
    }

    final receivedUid = serverUser?.uid;
    final uid = receivedUid != null && receivedUid.isNotEmpty ? receivedUid : null;
    final ses = serverUser?.ses;
    if (uid == null && ses == null) {
      return;
    }

    await _enqueueIdentityUpdate(() async {
      if (capturedGeneration != _generation) {
        return;
      }
      // Decide against the pair left by the preceding response, which may
      // still have been waiting for storage when this response arrived.
      if (uid != null && (uid != _userIdCache || !_userIdOnDisk)) {
        // The request this answers is already delivered: storage refusing the
        // uid must not turn it into a failed call, so the failure is reported
        // and the uid is marked as not confirmed on disk.
        var written = true;
        try {
          await _writeUserId(uid);
        } catch (error, stackTrace) {
          written = false;
          _reportStorageFailure(error, stackTrace);
        }
        if (capturedGeneration != _generation) {
          // A reset landed during our write; undo it. Writes are serialized,
          // so this cannot hit foreign data. A write that never landed leaves
          // nothing to undo, which the read below sees for itself.
          try {
            if (await Prefs.instance.getUserId() == uid) {
              await Prefs.instance.removeUserId();
            }
          } catch (error, stackTrace) {
            _reportStorageFailure(error, stackTrace);
          }
          return;
        }
        // Publish the accepted pair without an await between its fields,
        // before scheduling the uid notification or releasing the write queue.
        _userIdCache = uid;
        _sessionIdCache = ses ?? _sessionIdCache;
        _userIdOnDisk = written;
        // The listener and getUserId answer for the same thing — the uid this
        // process is using — so a uid taken into the cache is announced even
        // when the device refused to keep it. A repeated write of the same
        // uid is not a second change: _noteUserId sees to that.
        _noteUserId(uid);
      } else if (ses != null) {
        _sessionIdCache = ses;
      }
    });
  }

  Future<void> resetSession() async {
    final token = const Uuid().v4();
    _eventLifetimeToken = token;
    _eventLifetimeKnown = true;
    _bumpGeneration();
    _userIdCache = null;
    _userIdOnDisk = false;
    _observedUserId = null;
    _sessionIdCache = null;
    final resetCompleter = Completer<void>();
    _sessionInitializationFuture = resetCompleter.future;
    _identityReplacementFuture = resetCompleter.future;
    try {
      await _enqueueIdentityUpdate(() async {
        // A uid left by a previous launch that nobody reported yet is still
        // a uid the app may hold a copy of: removing it is a change to tell.
        final stored = await Prefs.instance.getUserId();
        try {
          // Marker first, then the original plain-UID removal. Marker
          // refusal adds no reset error; a mismatched marker never binds.
          if (!await Prefs.instance.setUserIdentity(null, token)) {
            if (_eventLifetimeToken == token) _eventLifetimeToken = null;
            _warnLifetimeFailure();
          }
        } finally {
          // The session is gone from memory whatever the disk did, so the
          // listener hears about it either way; the caller learns from the
          // thrown error that the device may still hold the uid.
          if (stored != null) {
            _notifiedUid ??= stored;
          }
          _noteUserId(null);
        }
      });
    } finally {
      if (identical(_identityReplacementFuture, resetCompleter.future)) {
        _identityReplacementFuture = null;
      }
      if (identical(_sessionInitializationFuture, resetCompleter.future)) {
        _sessionInitializationFuture = null;
      }
      resetCompleter.complete();
    }
  }

  /// Makes [uid] the stored uid without a session, as if the app had started
  /// with it on disk: the next session request carries it and the server
  /// restores that user (or, for an unknown uid, assigns a new one).
  ///
  /// Like [resetSession] it opens a new generation and holds the gate for the
  /// duration of the write. The uid cache is filled only after the write, so
  /// readers released by the gate see the stored value.
  Future<void> restoreUserId(String uid) async {
    final token = const Uuid().v4();
    _eventLifetimeToken = token;
    _eventLifetimeKnown = true;
    _bumpGeneration();
    final capturedGeneration = _generation;
    _userIdCache = null;
    _userIdOnDisk = false;
    _observedUserId = null;
    _sessionIdCache = null;
    final restoreCompleter = Completer<void>();
    _sessionInitializationFuture = restoreCompleter.future;
    _identityReplacementFuture = restoreCompleter.future;
    try {
      await _enqueueIdentityUpdate(() async {
        await _writeUserId(uid, eventLifetime: token);
        if (capturedGeneration != _generation) {
          // A newer reset or restore is queued behind us and will overwrite
          // the stored uid; its generation owns the cache now.
          return;
        }
        _userIdCache = uid;
        _userIdOnDisk = true;
        _noteUserId(uid);
      });
    } finally {
      if (identical(_identityReplacementFuture, restoreCompleter.future)) {
        _identityReplacementFuture = null;
      }
      if (identical(_sessionInitializationFuture, restoreCompleter.future)) {
        _sessionInitializationFuture = null;
      }
      restoreCompleter.complete();
    }
  }

  Completer<void> beginSessionInitialization() {
    final completer = Completer<void>();
    // The stored future may have no awaiter when it error-completes, which
    // would leak an unhandled Zone error; real getUser awaiters attach their
    // own listeners and still observe it.
    unawaited(completer.future.catchError((_) {}));
    _sessionInitializationFuture = completer.future;
    return completer;
  }

  void completeSessionInitialization(Completer<void> completer) {
    if (!completer.isCompleted) {
      completer.complete();
    }
    if (identical(_sessionInitializationFuture, completer.future)) {
      _sessionInitializationFuture = null;
    }
  }

  void failSessionInitialization(Completer<void> completer, Object error, StackTrace stackTrace) {
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
    if (identical(_sessionInitializationFuture, completer.future)) {
      _sessionInitializationFuture = null;
    }
  }

  bool get isInitializing => _sessionInitializationFuture != null;

  /// A session exists once the server has answered. A restored uid alone is
  /// not a session: the next request must still open one.
  bool get hasSession => _sessionIdCache != null;

  String? get userId => _userIdCache;

  String? get sessionId => _sessionIdCache;
}
