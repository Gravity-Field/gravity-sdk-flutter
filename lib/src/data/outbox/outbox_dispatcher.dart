import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:gravity_sdk/src/data/api/retry_class.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/backoff.dart';
import 'package:gravity_sdk/src/data/outbox/delivery_failure.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_owner.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/models/external/offline_queue_settings.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';

typedef OutboxSender = Future<void> Function(OutboxEntry entry);

/// The entry failed before its request went out (reading the session, a
/// storage write): it waits without an attempt of its own and without a
/// report. A server that failed the session request ([cause] 408, 429 or
/// 5xx from `/visit`) starts a server pause, or waits out its
/// `Retry-After`; any other cause waits like for the network. A failure of
/// `/visit` or of the session setup is reported by its own path.
class OutboxNotSent implements Exception {
  const OutboxNotSent(this.cause);
  final Object cause;
  @override
  String toString() => 'Outbox entry not sent: $cause';
}

/// A preparation write failed; keep the event for a storage retry.
class OutboxIdentityPersistenceFailure extends OutboxNotSent {
  const OutboxIdentityPersistenceFailure(super.cause);
  @override
  String toString() => 'Deferred identity persistence failed: $cause';
}

/// The api key or section changed while an entry was being sent: it belongs
/// to another queue now and stays on disk as it is, for its own key.
class OutboxNamespaceChanged implements Exception {
  const OutboxNamespaceChanged();
  @override
  String toString() => 'Outbox namespace changed during delivery';
}

/// Why ordinary entries are not being sent right now.
enum OutboxPause {
  /// Nothing holds the queue back.
  none,

  /// The last send did not reach the server. Any sign that the network is
  /// back ends it: a successful request, the host's network hook, the return
  /// to the foreground, [OutboxDispatcher.flush].
  network,

  /// The server failed the last send (408, 5xx, 429 without `Retry-After`),
  /// or it failed on the device. Its timer, a delivered `/event` of this
  /// queue and [OutboxDispatcher.flush] end it. A pause caused by 408, 429,
  /// 502/503/504 or Cloudflare 520–527/530 is shared backpressure:
  /// deliveries do not end it.
  server,

  /// The server asked to wait (429 or 503 with `Retry-After`): exactly that
  /// long, without counting an attempt. Only its timer ends it; even
  /// [OutboxDispatcher.flush] waits.
  retryAfter,

  /// A possible setup failure (401, 403, 404, 407 or a redirect on `/event`):
  /// the whole queue waits, 1 min … 1 h, without counting an attempt.
  /// Another event probes first; a repeated refusal after its delivery can
  /// drop only the refused entry. An online `/event` delivery, a changed
  /// key or section, a proxyUrl change
  /// ([OutboxDispatcher.onConfigurationChanged]), [OutboxDispatcher.flush]
  /// and its timer end it. An overload answer during this pause prevents
  /// a delivered `/event` from ending it early.
  configuration,
}

/// Drains ordinary entries in age order, probing unmarked entries first and
/// skipping entries waiting for their own retry time. Modal retries have their own persisted retry
/// times in the same store, so a failed WRIMP cannot block later entries. Wake-up signals: app start, return to foreground, any
/// successful online request, a backoff timer, the queue being switched on,
/// a new initialize or proxyUrl, and an explicit flush.
///
/// The online path persists an entry *before* sending it ([reserve]) and
/// removes it on success ([complete]); while it is reserved the drain steps
/// over it. After a crash nothing is reserved, so the entry is simply queued.
///
/// Only one engine of the process drains ([OutboxOwner], row 24); the others
/// write entries and make their online attempts, and ask the owner to look
/// at the disk.
///
/// Nothing here throws to the caller: the queue is best effort, so a storage
/// failure is reported and swallowed. The one exception is [clear], whose
/// caller must learn when the data is still on disk. Identity-binding writes
/// requested with requirePersistence also fail preparation so delivery retries.
class OutboxDispatcher with WidgetsBindingObserver {
  OutboxDispatcher({
    required OutboxStore store,
    required OutboxSender sender,
    required OfflineQueueSettings Function() settings,
    void Function(OutboxEntry entry)? onDropped,
    String Function()? namespace,
    bool Function(OutboxEntry entry) Function()? modalFilter,
    OutboxOwner? owner,
  }) : _store = store,
       _sender = sender,
       _settings = settings,
       _onDropped = onDropped,
       _namespace = namespace ?? _noNamespace,
       _modalFilter = modalFilter,
       _owner = owner ?? ownerFactory() {
    _owner.onPeer = _onPeer;
  }

  /// Builds the [OutboxOwner] of a dispatcher constructed without one.
  @visibleForTesting
  static OutboxOwner Function() ownerFactory = IsolateOutboxOwner.new;

  static String _noNamespace() => '';

  /// An entry the server keeps failing is dropped once it has failed this
  /// many times *and* [retryBudgetAge] has passed since its first server
  /// failure; either alone keeps it. Modal WRIMP is not subject to it: it
  /// retries until its delivery window ends.
  static const int retryBudgetAttempts = 10;

  /// See [retryBudgetAttempts].
  static const Duration retryBudgetAge = Duration(hours: 24);

  /// The largest body, in UTF-8 bytes of its JSON, that is written to disk
  /// (row 12). A larger event gets its online attempt only.
  static const int maxPersistedBodyBytes = 64 * 1024;

  /// How long an entry another engine queued ([OutboxStore.isForeign]) and
  /// never tried waits before the owner sends it: that engine may be making
  /// its online attempt with it right now (row 24).
  @visibleForTesting
  static const Duration peerSendGrace = Duration(seconds: 90);

  /// How often an engine that does not own the queue reads the disk again
  /// before counting, clearing or appending (row 24).
  @visibleForTesting
  static const Duration peerRefreshInterval = Duration(seconds: 5);

  /// The shortest time between the starts of two sends of one drain pass
  /// (row 19): a backlog goes out at most 5 requests per second.
  static const Duration minSendInterval = Duration(milliseconds: 200);

  @visibleForTesting
  static Timer Function(Duration delay, void Function() callback) timerFactory = (delay, callback) =>
      Timer(delay, callback);

  /// Makes the drain's [minSendInterval] wait; null means [timerFactory].
  /// Separate so tests can let the pace elapse without touching pauses.
  @visibleForTesting
  static Timer Function(Duration delay, void Function() callback)? paceTimerFactory;

  @visibleForTesting
  static double Function() jitter = () => Random().nextDouble();

  /// Tests without a widgets binding switch the lifecycle observer off.
  @visibleForTesting
  static bool lifecycleObserverEnabled = true;

  final OutboxStore _store;
  final OutboxSender _sender;

  /// Which engine of the process drains the queue.
  final OutboxOwner _owner;

  /// [OutboxOwner.acquire] threw: no owner can be agreed on, so this engine
  /// drains as the only one rather than never.
  bool _ownerUnavailable = false;

  /// Another engine of the process was seen: entries may reach the disk
  /// past this isolate's cache, so every drain reads the disk again first.
  /// Never set in an app with one engine, which keeps the queue's reads as
  /// they were.
  bool _peers = false;

  /// A peer may have written entries: the next poke drains (and re-reads the
  /// disk) even when this queue's memory has nothing to send.
  bool _refreshPending = false;

  /// The [_acquire] in flight; concurrent callers share it.
  Future<bool>? _acquiring;

  /// A poke came while [_acquiring] was already asking: it may follow a
  /// write the owner has not been told about, so it asks once more.
  bool _askAgain = false;

  /// When [_refreshAsPeer] last read the disk.
  DateTime? _lastPeerRefresh;

  /// An engine that does not own the queue reads the disk again, at most once
  /// per [peerRefreshInterval] unless [force]d: the owner delivers and drops
  /// entries without this engine's memory knowing, which would otherwise
  /// count delivered entries, evict for an overflow that is not there and
  /// leave the owner's entries out of a clear.
  Future<void> _refreshAsPeer({bool force = false}) async {
    if (_isOwner || !_peers) return;
    final now = Clock.now();
    final last = _lastPeerRefresh;
    if (!force && last != null && !now.isBefore(last) && now.difference(last) < peerRefreshInterval) { return; }
    _lastPeerRefresh = now;
    try {
      await _store.refresh();
      _forgetMissingMarks();
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.load, error, stackTrace, phase: 'refresh');
    }
  }
  final OfflineQueueSettings Function() _settings;

  /// The queue new entries belong to ([outboxNamespace] of the current api
  /// key and section), or `''` while it is not known yet. Only entries of
  /// this namespace are sent and counted; the others wait on disk for their
  /// key to come back, or for their expiry.
  final String Function() _namespace;

  /// The namespace of the first initialize ([start]): entries saved without
  /// one belong to it.
  String _firstNamespace = '';

  /// Builds the test for modal WRIMP of the current queue. A WRIMP goes to
  /// its frozen URL with the key it was shown under, so it follows that key,
  /// not the section. Without one, WRIMP follow the namespace like the rest.
  final bool Function(OutboxEntry entry) Function()? _modalFilter;

  final void Function(OutboxEntry entry)? _onDropped;
  Timer? _modalTimer;
  final Set<String> _modalRetryOverrides = {};
  Timer? _timer;
  DateTime? _personalWakeAt;

  /// The drain's wait for [minSendInterval] between two sends. Not a pause:
  /// [_timer] and [_pause] stay untouched, and [clear] or the move to the
  /// background end it early through [_paceWait].
  Timer? _paceTimer;
  Completer<void>? _paceWait;

  /// What holds ordinary entries back, and until when. The timer only wakes
  /// the queue at [_pauseUntil]: in the background it is cancelled while the
  /// pause itself stays.
  OutboxPause _pause = OutboxPause.none;
  bool _pauseIsOverload = false;
  DateTime? _pauseStartedAt;
  DateTime? _pauseUntil;

  /// Consecutive network, server and configuration pauses so far: the step
  /// of each schedule. A current queued delivery or an online delivery that
  /// ends a pause resets them; an older success cannot reset a running pause.
  int _networkLevel = 0;
  int _serverLevel = 0;
  int _configurationLevel = 0;

  /// Retry-After, configuration and online server pauses reported since the
  /// last incident-ending delivery: one report per incident.
  final Set<OutboxPause> _reportedIncidents = {};

  /// Bumped by [onConfigurationChanged]: a configuration failure of a send
  /// begun under an older setup says nothing about the current one.
  int _configurationGeneration = 0;

  final Map<String, _FailureMark> _refusalMarks = {};
  final Set<String> _personalRetryOverrides = {};
  DateTime? _lastEventDeliveredAt;

  void _forgetMissingMarks() {
    final ids = _store.snapshot().map((e) => e.id).toSet();
    _refusalMarks.removeWhere((id, _) => !ids.contains(id));
    _personalRetryOverrides.removeWhere((id) => !ids.contains(id));
  }

  /// Captured by the online path alongside its key and section.
  int get configurationGeneration => _configurationGeneration;

  @visibleForTesting
  int get refusalMarkCount => _refusalMarks.length;

  @visibleForTesting
  DateTime? get lastEventDeliveredAt => _lastEventDeliveredAt;

  @visibleForTesting
  Map<String, DateTime> get personalRetryTimes => {
    for (final MapEntry(:key, :value) in _refusalMarks.entries)
      if (value.retryAt != null) key: value.retryAt!,
  };

  /// The app is in the background: no pause timer runs, the pause waits for
  /// [AppLifecycleState.resumed].
  bool _inBackground = false;
  Future<void>? _draining;
  bool _started = false;

  /// A poke that arrived while a drain was finishing; honoured right after.
  bool _pokeRequested = false;

  List<OutboxEntry> get snapshot => _store.snapshot();

  /// Checkpoint confirmed deliveries and permanent rejections independently.
  /// Older records keep their prefix cursor; uncertain sends stay pending.
  Future<void> recordModalUrlProgress(String id, int nextUrlIndex, {List<int>? completedUrlIndexes, bool? hasDeliveredUrl}) async {
    final current = _storedEntry(id);
    if (current == null || !current.isModalImpression) return;
    try {
      await _store.replace(current.copyWith(body: {
        ...?current.body,
        'nextUrlIndex': nextUrlIndex,
        'completedUrlIndexes': ?completedUrlIndexes,
        'hasDeliveredUrl': ?hasDeliveredUrl,
      }));
    } catch (error, stackTrace) {
      // The accepted URL is already reflected in memory. sync() can retry
      // its write; storage failure must not reject or stop this delivery.
      _reportStoreError(StorageOperation.write, error, stackTrace, phase: 'modalProgress');
    }
  }

  /// Presentation remains available when storage cannot be read. In-memory
  /// reservations still protect concurrent requests until storage recovers.
  Future<bool> load() async {
    try {
      await _store.load();
      _reportUnreadable();
      return true;
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.load, error, stackTrace, phase: 'load');
      return false;
    }
  }

  /// [start] is loading and migrating the queue: nothing drains meanwhile,
  /// so no entry the migration has not put on record yet can be sent.
  bool _migrating = false;

  /// Whether this launch has handed its unreadable-entries report over.
  bool _unreadableReported = false;

  /// One report for everything the load and the migration could not read,
  /// sent once the queue was read; if [start] could not read it, after the
  /// first later read that succeeds.
  void _reportUnreadable() {
    if (!_started || _migrating || _unreadableReported || !_store.isLoaded) { return; }
    _unreadableReported = true;
    _store.reportUnreadable();
  }

  /// The queue has something it may send: it is enabled, or modal WRIMP waits.
  bool get _queueOpen => _settings().enabled || _store.snapshot().any((e) => e.isModalImpression);

  bool get _isOwner => _ownerUnavailable || _owner.isOwner;

  bool get _canDrain => _isOwner && _queueOpen;

  /// Claims the queue for this engine (row 24). Returns whether it drains;
  /// when it has just become the owner, it drains now. After a peer was
  /// seen, the disk is read again first.
  Future<bool> _acquire() => _acquiring ??= _acquireOnce().whenComplete(() {
    _acquiring = null;
    if (_askAgain) {
      _askAgain = false;
      if (!_isOwner) unawaited(_acquire());
    }
  });

  Future<bool> _acquireOnce() async {
    final wasOwner = _isOwner;
    try {
      final owner = await _owner.acquire();
      if (_owner.hasPeers) _peers = true;
      if (!owner) {
        _peers = true;
        return false;
      }
    } catch (error, stackTrace) {
      _ownerUnavailable = true;
      _reportStoreError(StorageOperation.owner, error, stackTrace, phase: 'owner');
    }
    if (!wasOwner && _isOwner) {
      if (_peers) _refreshPending = true;
      poke();
    }
    return _isOwner;
  }

  /// Another engine asked for the queue: it may have written entries. In the
  /// background no timer runs here, and a queue switched off sends nothing,
  /// so the queue goes to the engine that asks; otherwise this one keeps it
  /// and looks at the disk.
  bool _onPeer() {
    _peers = true;
    if (_inBackground || !_queueOpen) return false;
    _refreshPending = true;
    poke();
    return true;
  }

  /// Entries the online path is sending right now; drains step over them.
  final Set<String> _inFlight = {};

  /// Bumped by [clear]. Event work that began under an older epoch (a send
  /// on the wire, an event waiting for its session) belongs to a queue that
  /// no longer exists and must neither re-queue itself nor leave a pause
  /// behind. Modal WRIMP is not part of what [clear] drops, so its paths
  /// never read it.
  int _epoch = 0;

  int get epoch => _epoch;

  /// Send attempts begun so far. [flush] compares it around the drain it waits
  /// for, to tell an attempt that started after the call from one that was
  /// already on the wire.
  int _sendAttempts = 0;

  @visibleForTesting
  int get backoffLevel => max(_networkLevel, _serverLevel);

  @visibleForTesting
  OutboxPause get pause => _pause;

  @visibleForTesting
  DateTime? get pauseUntil => _pauseUntil;

  @visibleForTesting
  bool get isDraining => _draining != null;

  /// No drain running and no online send in progress.
  @visibleForTesting
  bool get isIdle => _draining == null && _inFlight.isEmpty;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _migrating = true;
    // Pinging a dead owner takes a while: start does not wait for it. The
    // claim drains once it succeeds.
    unawaited(_acquire());
    try {
      await _store.load();
      // A queue left by 0.23.0–0.26.2 joins the namespace of the first
      // initialize; without one it waits for a later launch.
      final namespace = _namespace();
      _firstNamespace = namespace;
      if (namespace.isNotEmpty) await _store.migrateLegacy(namespace);
      await _adoptOrphans();
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.load, error, stackTrace, phase: 'start');
    } finally {
      _migrating = false;
    }
    _reportUnreadable();
    _registerLifecycleObserver();
    poke();
  }

  /// Persists [entry] for later delivery and wakes the drain. Returns whether
  /// the entry reached storage; a `false` means the event is not protected.
  /// [precondition] is asked inside the write itself, so a queue cleared while
  /// this one waited its turn cannot be brought back to life by it.
  Future<bool> enqueue(OutboxEntry entry, {bool Function()? precondition}) async {
    if (!await _persist(entry, 'enqueue', precondition: precondition)) { return false; }
    _log('queued ${entry.kind.name} ${entry.id}, pending ${_store.length}');
    poke();
    return true;
  }

  /// The first modal attempt uses the existing reserve/complete online path,
  /// independent of an older request's backoff. On failed persistence it still
  /// makes one best-effort send, with the same immutable URL/user context.
  /// A [clear] meanwhile changes nothing: the WRIMP is not part of the queue
  /// it drops.
  Future<bool> deliverModal(
    OutboxEntry entry, {
    void Function()? onEnqueued,
  }) async {
    assert(entry.isModalImpression);
    final persisted = await reserve(entry);
    // Appearance is independent of HTTP latency, rejection or retry. Notify
    // after the durable write (or its best-effort failure), before sending.
    try {
      onEnqueued?.call();
    } catch (error, stackTrace) {
      _reportModalError('modalCallback', error, stackTrace);
    }
    try {
      final sentAt = Clock.now();
      await _sender(entry);
      if (persisted) await complete(entry.id, sentAt: sentAt, isEvent: false);
      return true;
    } catch (error, stackTrace) {
      if (error is OutboxNamespaceChanged) {
        _inFlight.remove(entry.id);
        return persisted;
      }
      if (persisted) {
        final drops = _Drops();
        try {
          await _deferModal(entry, error, stackTrace, drops, phase: 'modalRetry');
        } catch (storeError, storeTrace) {
          _reportStoreError(StorageOperation.write, storeError, storeTrace, phase: 'modalRetry');
        } finally {
          _reportAll(drops);
        }
      } else if (classifyError(error) == RetryClass.permanent) {
        _dropped(entry);
        _reportDrops('rejected', [entry], error: error, stackTrace: stackTrace);
      } else {
        // The report policy skips a network failure: nothing went wrong
        // with storage that this send could tell about.
        _reportModalError('modalBestEffort', error, stackTrace, cause: error);
      }
      return persisted;
    } finally {
      _inFlight.remove(entry.id);
      poke();
    }
  }

  /// A failed WRIMP send: schedule its own retry, or drop it into [drops]
  /// when it is rejected or past its delivery window.
  Future<void> _deferModal(
    OutboxEntry entry,
    Object error,
    StackTrace stackTrace,
    _Drops drops, {
    String phase = 'queue',
  }) async {
    if (_storedEntry(entry.id) == null) return;
    final expired = entry.isExpired(_settings().maxAge, Clock.now());
    if (classifyError(error) == RetryClass.permanent || expired) {
      _dropped(entry);
      drops.add(expired ? 'expired' : 'rejected', entry, error: error, stackTrace: stackTrace);
      await _store.removeById(entry.id, reason: expired ? 'expired' : 'rejected', phase: phase);
      return;
    }
    final current = _storedEntry(entry.id)!;
    final delay = Backoff.delayFor(current.attempts, random: jitter());
    await _store.replace(
      current.copyWith(
        attempts: current.attempts + 1,
        body: {
          ...?current.body,
          'retryAt': Clock.now().add(delay).toUtc().toIso8601String(),
          'retryOnNetworkRestore': classifyError(error) == RetryClass.transient,
        },
      ),
    );
  }

  /// Persists [entry] on behalf of the online path that is about to send it.
  /// Drains skip it until [release], [complete] or [discard]. Returns whether
  /// the entry reached storage. [precondition] works as for [enqueue].
  /// [onPersistenceFailure] runs only when the storage operation failed.
  Future<bool> reserve(
    OutboxEntry entry, {
    bool Function()? precondition,
    void Function()? onPersistenceFailure,
  }) async {
    _inFlight.add(entry.id);
    final persisted = await _persist(
      entry,
      'reserve',
      precondition: precondition,
      onPersistenceFailure: onPersistenceFailure,
    );
    if (persisted) return true;
    _inFlight.remove(entry.id);
    return false;
  }

  /// The online send of a reserved entry failed for a reason worth a retry:
  /// hand it to the drain. [failure] is what the send threw, with its
  /// [stackTrace], or null when the event never went on the wire; then
  /// [cause] is what kept it off the wire, if known.
  ///
  /// A [cause] that is the server failing the session request (408, 429,
  /// 5xx from `/visit`) starts a server pause, or waits out its
  /// `Retry-After`, without counting an attempt or reporting (`/visit`
  /// reports its own failure). Any other [cause], no [failure] at all, or a
  /// connection setup failure wake the drain at once. A network failure after
  /// connecting starts a network pause: the server may have accepted the event.
  /// A server that answered is not asked again right away: a server
  /// failure (408, 5xx, 429 without `Retry-After`) counts as the entry's
  /// first attempt and starts a server pause. A first configuration refusal
  /// pauses the queue too. Proven repeated failures follow the queued rule:
  /// reject a configuration refusal, or retry a 500-class/local failure on
  /// its own timer. Overload and `Retry-After` always pause the whole queue.
  /// Each opens an incident with one report, unless a longer pause of
  /// another kind is running: that one is not cut short, and the failure
  /// opens no incident of its own. A pause of the same kind that is already
  /// running keeps its step and its end. A TLS failure is reported like one
  /// of a queued send: one warning per launch.
  Future<void> release(
    String id, {
    Object? failure,
    Object? cause,
    StackTrace? stackTrace,
    int? configurationGeneration,
  }) async {
    if (!_inFlight.contains(id)) return;
    if (failure == null && cause != null) {
      final server = _sessionServerFailure(cause);
      if (server != null) {
        _pauseUnlessLonger(server.$1, retryAfter: server.$2, overload: server.$3);
        _inFlight.remove(id);
        _log('released $id to the queue after a session server failure, pending ${_store.length}');
        return;
      }
    }
    final classified = failure == null ? null : classifyDeliveryFailure(failure, now: Clock.now());
    switch (classified?.kind) {
      case DeliveryFailureKind.local:
      case DeliveryFailureKind.server:
      case DeliveryFailureKind.configuration:
        if (classified!.kind == DeliveryFailureKind.configuration &&
            configurationGeneration != null && configurationGeneration != _configurationGeneration) {
          _inFlight.remove(id);
          poke();
          return;
        }
        final stored = _storedEntry(id);
        if (stored != null) {
          final drops = _Drops();
          try {
            await _handleMarkedFailure(
              stored,
              classified,
              failure!,
              stackTrace ?? StackTrace.current,
              drops,
              online: true,
              configurationGeneration: configurationGeneration,
            );
          } catch (error, stackTrace) {
            _reportStoreError(
              StorageOperation.write,
              error,
              stackTrace,
              phase: 'release',
            );
          } finally {
            _reportAll(drops);
          }
        } else if (classified.kind == DeliveryFailureKind.server || classified.kind == DeliveryFailureKind.local) {
          if (classified.kind == DeliveryFailureKind.local) { _reportLocalFailure(failure!, stackTrace ?? StackTrace.current); }
          if (_pauseUnlessLonger(OutboxPause.server, overload: classified.isOverload) &&
              classified.kind == DeliveryFailureKind.server) {
            _reportPauseIncident(OutboxPause.server, classified.status);
          }
        }
      case DeliveryFailureKind.retryAfter:
        if (_pauseUnlessLonger(OutboxPause.retryAfter, retryAfter: classified!.retryAfter)) {
          _reportPauseIncident(OutboxPause.retryAfter, classified.status);
        }
      case DeliveryFailureKind.network:
        if (classified!.isTls) { _reportTlsFailure(failure!, stackTrace ?? StackTrace.current); }
        _inFlight.remove(id);
        _log('released $id to the queue, pending ${_store.length}');
        if (!classified.isTls && !canRetryEventBeforeConnection(failure!)) {
          if (_pause == OutboxPause.none) _pauseUnlessLonger(OutboxPause.network);
          return;
        }
        poke();
        return;
      case null:
      case DeliveryFailureKind.rejected:
        _inFlight.remove(id);
        _log('released $id to the queue, pending ${_store.length}');
        poke();
        return;
    }
    _inFlight.remove(id);
    _log(
      'released $id to the queue after ${classified.kind.name}, pending ${_store.length}',
    );
    if (_pause == OutboxPause.none) poke();
  }

  /// Pauses the queue after a failed send. The online path does not wait for
  /// a pause, and a drain's send may be on the wire while it sets one, so a
  /// pause may already be running: the same kind keeps its step and end
  /// (a later `Retry-After` extends a Retry-After pause, an earlier one does
  /// not shorten it), and another kind that ends later stays. A network
  /// pause always gives way to a server answer. Returns whether [pause] is
  /// what holds the queue now.
  bool _pauseUnlessLonger(OutboxPause pause, {Duration? retryAfter, bool overload = false}) {
    // Shared backpressure still applies when a longer client pause wins.
    if (overload && (_pause == OutboxPause.server || _pause == OutboxPause.configuration)) {
      _pauseIsOverload = true;
    }
    if (_pause == pause) {
      final until = _pauseUntil;
      if (pause == OutboxPause.retryAfter && until != null) {
        final end = Clock.now().toUtc().add(retryAfter ?? minRetryAfter);
        if (end.isAfter(until)) _startPause(pause, retryAfter ?? minRetryAfter);
      }
      return true;
    }
    final delay = _nextDelay(pause, retryAfter: retryAfter);
    final until = _pauseUntil;
    if (_pause != OutboxPause.none &&
        _pause != OutboxPause.network &&
        until != null &&
        !Clock.now().toUtc().add(delay).isAfter(until)) {
      return false;
    }
    _startPause(pause, delay, overload: overload);
    return true;
  }

  /// Rewrites a reserved entry (the online path learned its identity after
  /// reserving it). A no-op when the entry was evicted meanwhile.
  Future<void> update(OutboxEntry entry, {bool requirePersistence = false, bool Function()? precondition}) async {
    try {
      await _store.replace(entry, precondition: precondition, rollbackOnFailure: requirePersistence);
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.write, error, stackTrace, phase: 'update');
      if (requirePersistence) throw OutboxIdentityPersistenceFailure(error);
    }
  }

  /// The online send succeeded. A null [id] is an `/event` sent without a
  /// queue write (disabled buffering, a large body or unavailable storage).
  /// Responses from before a clear or configuration change supply no evidence.
  /// [sentAt] is captured on the queue clock before the request starts, so an
  /// older request's late success cannot end a newer pause or convict an event.
  /// [isEvent] keeps a WRIMP completion distinct after its reservation was evicted.
  Future<void> complete(
    String? id, {
    required DateTime sentAt,
    int? epoch,
    int? configurationGeneration,
    bool? isEvent,
  }) async {
    final stored = id == null ? null : _storedEntry(id);
    if ((isEvent ?? (stored == null || stored.kind == OutboxKind.event)) &&
        (epoch == null || epoch == _epoch) &&
        (configurationGeneration == null || configurationGeneration == _configurationGeneration)) {
      _recordEventDelivery(sentAt);
    }
    if (id != null) await _forget(id, 'complete');
    poke();
  }

  void _recordEventDelivery(DateTime sentAt) {
    final delivered = _lastEventDeliveredAt;
    if (delivered == null || sentAt.isAfter(delivered)) { _lastEventDeliveredAt = sentAt; }
    final startedAt = _pauseStartedAt;
    if (!_pauseIsOverload &&
        (_pause == OutboxPause.server || _pause == OutboxPause.configuration) &&
        startedAt != null && sentAt.isAfter(startedAt)) {
      _endPause();
      _resetDeliveryLevels();
    }
  }

  void _resetDeliveryLevels() {
    _networkLevel = 0;
    _serverLevel = 0;
    _configurationLevel = 0;
    _reportedIncidents.clear();
  }

  /// Summarizes a permanent rejection after an attempted queue write,
  /// including one the storage failed to persist.
  bool reportRejectedEntry(OutboxEntry entry, Object failure) {
    final classified = classifyDeliveryFailure(failure, now: Clock.now());
    if (classified.kind != DeliveryFailureKind.rejected) return false;
    _dropped(entry);
    _reportDrops('HTTP ${classified.status}', [entry], error: failure);
    return true;
  }

  /// The online send of a reserved entry failed permanently, or the event
  /// is no longer wanted. When [failure] is the server refusing the event
  /// (row 7) and the entry is still stored, its drop goes into a summary
  /// like a queued one; returns whether that summary was sent, so the caller
  /// does not report the same failure again.
  Future<bool> discard(String id, {Object? failure}) async {
    final stored = _storedEntry(id);
    final reported = failure != null && stored != null && reportRejectedEntry(stored, failure);
    await _forget(id, 'discard');
    return reported;
  }

  Future<void> _forget(String id, String section) async {
    _inFlight.remove(id);
    _refusalMarks.remove(id);
    _personalRetryOverrides.remove(id);
    try {
      await _store.removeById(
        id,
        reason: section == 'complete' ? 'delivered' : 'rejected',
        phase: section,
      );
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.delete, error, stackTrace, phase: section);
    }
  }

  /// Writes [entry] for [enqueue] or [reserve] ([phase]). A body over
  /// [maxPersistedBodyBytes] is not written (one warning per launch); a
  /// write the storage refuses is one error per launch, whichever step
  /// tried it.
  Future<bool> _persist(
    OutboxEntry entry,
    String phase, {
    bool Function()? precondition,
    void Function()? onPersistenceFailure,
  }) async {
    final settings = _settings();
    if (!settings.enabled && !entry.isModalImpression) return false;
    final bytes = utf8.encode(jsonEncode(entry.body)).length;
    if (bytes > maxPersistedBodyBytes) {
      _log('${entry.kind.name} ${entry.id} too large to persist: $bytes bytes');
      ErrorReporter.instance.report(
        message: 'Outbox entry too large to persist',
        level: 'warning',
        section: 'OutboxDispatcher.persist',
        extra: {'bytes': bytes},
        tags: const {'category': 'delivery', 'outcome': 'too_large'},
      );
      return false;
    }
    // Online preparation may have captured another namespace before an
    // initialize() changed it; that namespace stays with the frozen body.
    final stamped = entry.copyWith(namespace: entry.namespace ?? _namespace());
    if (!_isOwner && _peers) await _refreshAsPeer();
    try {
      final dropped = precondition == null
          ? await _store.append(stamped, maxEntries: settings.maxEntries)
          : await _store.appendIfStillWanted(
              stamped,
              maxEntries: settings.maxEntries,
              stillWanted: precondition,
            );
      if (dropped == null) return false;
      dropped.forEach(_dropped);
      if (dropped.isNotEmpty) _reportDrops('overflow', dropped);
      return !dropped.any((e) => e.id == entry.id);
    } catch (error, stackTrace) {
      onPersistenceFailure?.call();
      _reportStoreError(StorageOperation.write, error, stackTrace, phase: phase);
      return false;
    }
  }

  /// Starts a drain unless the queue is disabled, a backoff pause is still
  /// ticking, or there is nothing to send. A drain already running picks the
  /// request up when it finishes.
  ///
  /// An engine that does not own the queue asks for it instead: the owner,
  /// if alive, then looks at the disk for what this one wrote.
  void poke() {
    // Before [start] the queue is not read and no api key is set: a drain
    // now could send an entry with an empty key. [start] pokes itself.
    if (!_started || _migrating) return;
    if (!_queueOpen) {
      if (_pause == OutboxPause.none) _cancelTimer();
      return;
    }
    if (!_isOwner) {
      if (_pause == OutboxPause.none) _cancelTimer();
      if (_acquiring != null) {
        _askAgain = true;
      } else {
        unawaited(_acquire());
      }
      return;
    }
    if (_draining != null) {
      _pokeRequested = true;
      return;
    }
    // Entries of other namespaces are never next, but a drain still has to
    // run to restamp their times after a clock sync and expire them later.
    if (_nextEntry() == null && !_needsPrune() && !_refreshPending) {
      _armModalTimer();
      _armPersonalRetryTimer();
      return;
    }
    if (_pause == OutboxPause.none) _cancelTimer();
    _draining = _drain().whenComplete(() {
      _draining = null;
      _armModalTimer();
      _armPersonalRetryTimer();
      if (_pokeRequested) {
        _pokeRequested = false;
        poke();
      }
    });
  }

  bool _networkWakeScheduled = false;

  /// Optional host signal; coalesces bursts and preserves server pauses.
  void notifyNetworkAvailable() {
    if (_networkWakeScheduled) return;
    _networkWakeScheduled = true;
    scheduleMicrotask(() {
      _networkWakeScheduled = false;
      onRequestSucceeded();
    });
  }

  /// A Gravity API request elsewhere just succeeded: the network is back.
  /// Ends a network pause; a server pause keeps ticking, since a server that
  /// just failed is not helped by an early retry.
  void onRequestSucceeded() {
    _modalRetryOverrides.addAll(
      _store
          .snapshot()
          .where((entry) => entry.isModalImpression && entry.modalRetryOnNetworkRestore)
          .map((entry) => entry.id),
    );
    _endNetworkPause();
    poke();
  }

  /// The queue was switched on (or its limits changed): look at the disk now.
  /// Like a successful request, it ends only a network pause.
  void onSettingsChanged() {
    _wakeModalRetries();
    _endNetworkPause();
    poke();
  }

  /// A new api key, section or proxyUrl: what the server refused may work
  /// now, and a network failure on the old route says nothing about the new
  /// one. Ends a configuration or network pause and drains. The configuration
  /// schedule keeps its step (only a delivery resets it), so a setup that is
  /// still wrong keeps backing off. Server and Retry-After pauses keep
  /// ticking: they are about the server, not about this setup.
  void onConfigurationChanged() {
    _configurationGeneration++;
    _resetFailureEvidence();
    _endNetworkPause();
    if (_pause == OutboxPause.configuration) _endPause();
    poke();
  }

  void _resetFailureEvidence() {
    if (_pause == OutboxPause.none) _cancelTimer();
    _refusalMarks.clear();
    _personalRetryOverrides.clear();
    _lastEventDeliveredAt = null;
  }

  /// Drains now, ending a network, server or configuration pause, and
  /// completes when the drain stops (queue empty or blocked by a failure).
  /// Personal retry times are ignored only during this flush pass. The
  /// schedules keep their step: a server that still fails continues
  /// where it left off. Guarantees one send attempt begun after the call: a
  /// drain already in flight is awaited first, and a fresh attempt follows it
  /// unless that drain sent something after the call anyway. Never throws.
  ///
  /// A Retry-After pause is the exception: the server asked for it, so no
  /// event is sent and the pause keeps its end; only due modal WRIMP, which
  /// queue pauses never hold back, goes out, and the call then completes.
  ///
  /// Sends are paced at [minSendInterval], so a full queue of 500 entries
  /// takes about 100 s before the call completes. In the background (row 18)
  /// the drain makes one send and stops, so the call completes after it.
  ///
  /// In an engine that does not own the queue (row 24) the call only wakes
  /// the owner: it asks for the queue, and completes at once while the owner
  /// is alive.
  Future<void> flush() async {
    if (!_isOwner && _queueOpen) await _acquire();
    // Optional buffering may be disabled while mandatory WRIMP still drains.
    // With no mandatory entries, preserve the disabled queue's no-op behavior.
    if (!_canDrain) return;

    // A send already on the wire was begun before the caller learned the
    // network is back, so waiting for it is not the attempt this flush asks
    // for. Awaiting it first also keeps its backoff timer from landing after
    // the reset below and blocking the fresh attempt.
    final attemptsBefore = _sendAttempts;
    await (_draining ?? Future<void>.value());
    if (_sendAttempts > attemptsBefore) return;

    _endNetworkPause();
    if (_pause == OutboxPause.server || _pause == OutboxPause.configuration) { _endPause(); }
    try {
      await _store.load();
      _reportUnreadable();
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.load, error, stackTrace, phase: 'flush');
      await (_draining ?? Future<void>.value());
      return;
    }
    try {
      _wakeModalRetries();
      // A removal whose write failed earlier is retried now that the caller
      // says storage or network is back; otherwise a delivered entry would
      // return from disk on the next launch.
      await _store.sync();
      await _adoptOrphans();
      if (_peers) _refreshPending = true;
      if (_pause != OutboxPause.retryAfter) {
        _personalRetryOverrides.addAll(
          _refusalMarks.entries.where((e) => e.value.retryAt != null).map((e) => e.key),
        );
      }
      poke();
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.write, error, stackTrace, phase: 'flush');
    }
    try {
      await (_draining ?? Future<void>.value());
    } finally {
      _personalRetryOverrides.clear();
    }
  }

  /// Drops every queued event of every namespace, including one the online
  /// path is sending right now (its completion then finds nothing to remove)
  /// and one a drain has on the wire (it is not re-queued on failure).
  /// Ends a network or configuration pause and restarts their schedules. A
  /// server or Retry-After pause stays to its end, with its step: it is
  /// about the server, not the data, so an event queued after the clear
  /// waits for it too. Works while the queue is disabled.
  ///
  /// Modal WRIMP stays, with its own retry: it is what keeps the campaign
  /// from being shown again until the server confirms the impression (or for
  /// 24 hours), not a queued event.
  ///
  /// Throws when storage refused the write: the caller asked for the data to
  /// be gone and must not be told it is when the disk still has it.
  /// Reserved ids are left alone: their owners drop them on completion, and
  /// keeping them reserved is what stops a drain from sending an entry the
  /// online path still owns while the clear waits behind an earlier write.
  Future<void> clear() async {
    _epoch++;
    _resetFailureEvidence();
    _endPaceWait();
    _resetClientPauses();
    try {
      // Every time: a clear must reach what the owner queued a moment ago.
      if (!_isOwner && _peers) await _refreshAsPeer(force: true);
      await _store.clearWhere((entry) => !entry.isModalImpression, phase: 'clear');
      // The WRIMP left may have finished a send while the clear waited for
      // storage; its retry timer follows what is on disk now.
      _armModalTimer();
      _log('cleared, pending ${_store.length}');
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.delete, error, stackTrace, phase: 'clear');
      rethrow;
    }
  }

  /// [clear], modal WRIMP included: a test's clean slate.
  @visibleForTesting
  Future<void> clearAllForTests() async {
    _epoch++;
    _resetFailureEvidence();
    _endPaceWait();
    _modalRetryOverrides.clear();
    _modalTimer?.cancel();
    _modalTimer = null;
    _resetBackoff();
    await _store.clearWhere((_) => true);
    _armModalTimer();
  }

  /// Events of the current namespace on disk, including those the online
  /// path is sending right now. Modal WRIMP is not counted: [clear] does not
  /// drop it either.
  Future<int> get pendingCount async {
    try {
      await _store.load();
      _reportUnreadable();
      if (!_isOwner && _peers) await _refreshAsPeer();
      final isCurrent = _currentFilter();
      return _store.snapshot().where((entry) => !entry.isModalImpression && isCurrent(entry)).length;
    } catch (error, stackTrace) {
      _reportStoreError(StorageOperation.load, error, stackTrace, phase: 'pendingCount');
      return 0;
    }
  }

  /// The queued entry with [id] as it stands now, or null once it is gone.
  OutboxEntry? _storedEntry(String id) {
    for (final entry in _store.snapshot()) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  /// Tells whether an entry belongs to the current queue: its namespace is
  /// the current one, or, saved without one, the first initialize's
  /// ([_adoptOrphans] writes that down); a WRIMP asks [_modalFilter]. Built
  /// once per pass over the queue.
  bool Function(OutboxEntry entry) _currentFilter() {
    final current = _namespace();
    final orphansAreCurrent = _firstNamespace == current;
    final modal = _modalFilter?.call();
    return (entry) {
      if (modal != null && entry.isModalImpression) return modal(entry);
      final namespace = entry.namespace ?? '';
      return namespace == current || (namespace.isEmpty && orphansAreCurrent);
    };
  }

  /// Gives entries saved without a namespace the first initialize's, so they
  /// are not sent with whichever key a later launch starts with.
  Future<void> _adoptOrphans() async {
    if (_firstNamespace.isEmpty) return;
    if (!_store.snapshot().any((entry) => (entry.namespace ?? '').isEmpty)) { return; }
    await _store.adoptNamespace(_firstNamespace);
  }

  /// Oldest eligible entry of the current namespace not owned by the online
  /// path; skip deferred WRIMP.
  OutboxEntry? _nextEntry({Set<String> attempted = const {}}) {
    final now = Clock.now();
    final isCurrent = _currentFilter();
    OutboxEntry? marked;
    for (final entry in _store.snapshot()) {
      if (_inFlight.contains(entry.id) ||
          attempted.contains(entry.id) ||
          !isCurrent(entry) ||
          _inPeerGrace(entry, now) != null) {
        continue;
      }
      if (entry.isModalImpression) {
        if (entry.isExpired(_settings().maxAge, now) ||
            _modalRetryOverrides.contains(entry.id) ||
            entry.modalRetryAt == null ||
            !entry.modalRetryAt!.isAfter(now)) {
          return entry;
        }
      } else if (_settings().enabled && _pause == OutboxPause.none) {
        final mark = _refusalMarks[entry.id];
        if (mark?.retryAt?.isAfter(now) == true && !_personalRetryOverrides.contains(entry.id)) { continue; }
        if (mark == null) return entry;
        marked ??= entry;
      }
    }
    return marked;
  }

  /// When the [peerSendGrace] of an entry another engine queued ends, or
  /// null when it may be sent.
  DateTime? _inPeerGrace(OutboxEntry entry, DateTime now) {
    if (entry.attempts != 0 || !_store.isForeign(entry.id)) return null;
    final end = entry.createdAt.add(peerSendGrace);
    return end.isAfter(now) ? end : null;
  }

  bool _needsPrune() {
    final now = Clock.now();
    final maxAge = _settings().maxAge;
    return _store.snapshot().any((entry) => entry.restampedAt(now) != null || entry.isExpired(maxAge, now));
  }

  void _wakeModalRetries() =>
      _modalRetryOverrides.addAll(_store.snapshot().where((entry) => entry.isModalImpression).map((entry) => entry.id));

  /// A single timer wakes eligible WRIMP retries in this same dispatcher,
  /// and entries of another engine whose [peerSendGrace] ends.
  /// Retry timestamps are persisted, so restart does not reset server backoff.
  void _armModalTimer() {
    _modalTimer?.cancel();
    _modalTimer = null;
    // Row 18: no timer in the background; the return to the foreground
    // wakes due retries and arms it again.
    if (_inBackground) return;
    DateTime? earliest;
    final now = Clock.now();
    final isCurrent = _currentFilter();
    for (final entry in _store.snapshot()) {
      if (_inFlight.contains(entry.id) || !isCurrent(entry)) continue;
      final grace = _inPeerGrace(entry, now);
      if (grace != null) {
        if (earliest == null || grace.isBefore(earliest)) earliest = grace;
        continue;
      }
      if (!entry.isModalImpression) continue;
      var retry = entry.modalRetryAt;
      if (retry == null) continue;
      final expiry = entry.createdAt.add(entry.effectiveMaxAge(_settings().maxAge));
      if (expiry.isBefore(retry)) retry = expiry;
      if (!retry.isAfter(now)) continue;
      if (earliest == null || retry.isBefore(earliest)) earliest = retry;
    }
    if (earliest != null) {
      _modalTimer = timerFactory(earliest.difference(now), () {
        _modalTimer = null;
        poke();
      });
    }
  }

  Future<void> _drain() async {
    // Names the storage step a failure came from: a write that fails right
    // after a delivery may leave the entry queued and send it twice, which is
    // a very different problem from a queue that cannot be read at all.
    var phase = 'prune';
    // The drops of the prune, then those of the sends: one summary per
    // reason for each, however the pass ends, so a failing write cannot
    // swallow it. The prune's goes out as soon as it is done, since a paced
    // pass over a long queue may take minutes.
    var drops = _Drops();
    // When the previous send of this pass began, for [minSendInterval].
    DateTime? lastSendAt;
    final attempted = <String>{};
    try {
      // A failed start may have recovered on an append: submit its one
      // unreadable-entries report even without a flush or in-app read.
      if (!await load()) return;
      // Another engine may have written or removed entries (row 24).
      if (_peers) {
        phase = 'refresh';
        _refreshPending = false;
        await _store.refresh();
        _forgetMissingMarks();
      }
      phase = 'prune';
      await _store.sync();
      final expired = await _store.pruneExpired(maxAge: _settings().maxAge, now: Clock.now());
      for (final e in expired) {
        _dropped(e);
        drops.add('expired', e);
      }
      // A limit lowered after the queue was loaded applies to it as well.
      final overflow = await _store.pruneOverflow(maxEntries: _settings().maxEntries);
      for (final e in overflow) {
        _dropped(e);
        drops.add('overflow', e);
      }
      _reportAll(drops);
      drops = _Drops();

      while (true) {
        phase = 'queue';
        if (!_canDrain) return;
        // In the background no timer runs (row 18), so the pass stops after
        // the send that was under way, however long it took; the return to
        // the foreground starts a new one. A pass begun in the background
        // (an explicit flush, an online send) still makes its first send.
        if (_inBackground && lastSendAt != null) return;
        final entry = _nextEntry(attempted: attempted);
        if (entry == null) return;

        // A slow delivery ahead of it may have aged this entry past maxAge.
        if (entry.isExpired(_settings().maxAge, Clock.now())) {
          _dropped(entry);
          drops.add('expired', entry);
          await _store.removeById(entry.id, reason: 'expired', phase: phase);
          continue;
        }

        // Row 19: at most one send per [minSendInterval]. Whatever changed
        // during the wait (a pause, a clear, another key, an entry the
        // online path took) is looked at again from the top.
        final wait = _paceDelay(lastSendAt);
        if (wait > Duration.zero) {
          final epoch = _epoch;
          await _waitForPace(wait);
          if (epoch != _epoch || _inBackground) return;
          // The interval is over; with a clock that stands still (or moved
          // back) it would not look over by [Clock.now].
          lastSendAt = null;
          continue;
        }

        // Only the send is classified; every drop is recorded before the store
        // is touched, so a failing write cannot swallow the report.
        _modalRetryOverrides.remove(entry.id);
        _personalRetryOverrides.remove(entry.id);
        _sendAttempts++;
        final sentAt = Clock.now();
        lastSendAt = sentAt;
        final epoch = _epoch;
        final configuration = _configurationGeneration;
        try {
          await _sender(entry);
        } catch (error, stackTrace) {
          // The queue was cleared while this event was on the wire: nothing
          // to retry, and no pause for whatever gets queued next. A WRIMP
          // outlives the clear.
          if (epoch != _epoch && !entry.isModalImpression) return;
          // The next two are handled before classifying: neither is a
          // delivery failure, and the classifier would count them as local.
          // Not this queue's entry any more: no attempt, no pause, no drop.
          // Nothing went on the wire, so [flush] must not take it for one.
          if (error is OutboxNamespaceChanged) {
            _sendAttempts--;
            return;
          }
          // It never went out (e.g. the disk refused the identity the event
          // needs, or /visit failed): no attempt and no report, and [flush]
          // must not take it for one either. A server that failed the
          // session request is not asked again at once; anything else waits
          // like for the network.
          if (error is OutboxNotSent) {
            _sendAttempts--;
            final server = _sessionServerFailure(error.cause);
            if (server != null) {
              _pauseUnlessLonger(server.$1, retryAfter: server.$2, overload: server.$3);
            } else {
              _pauseUnlessLonger(OutboxPause.network);
            }
            return;
          }
          if (entry.isModalImpression) {
            await _deferModal(entry, error, stackTrace, drops);
            continue;
          }
          final failure = classifyDeliveryFailure(error, now: Clock.now());
          switch (failure.kind) {
            case DeliveryFailureKind.network:
              // The reporter turns TLS into one warning per launch and skips
              // the rest of the network failures.
              if (failure.isTls) _reportTlsFailure(error, stackTrace);
              _pauseUnlessLonger(OutboxPause.network);
              return;
            // A local exception is retried like a server failure.
            case DeliveryFailureKind.local:
            case DeliveryFailureKind.server:
            case DeliveryFailureKind.configuration:
              // A stale configuration refusal is ignored; stale server/local
              // failures retain their ordinary count, report and shared pause.
              if (failure.kind == DeliveryFailureKind.configuration && configuration != _configurationGeneration) { continue; }
              if (await _handleMarkedFailure(entry, failure, error, stackTrace, drops,
                  configurationGeneration: configuration)) {
                return;
              }
              if (epoch != _epoch) return;
              attempted.add(entry.id);
              continue;
            // The server said how long to wait: not an attempt of the entry.
            case DeliveryFailureKind.retryAfter:
              _reportPauseIncident(OutboxPause.retryAfter, failure.status);
              _pauseUnlessLonger(
                OutboxPause.retryAfter,
                retryAfter: failure.retryAfter,
              );
              return;
            case DeliveryFailureKind.rejected:
              await _reject(entry, failure.status, error, stackTrace, drops);
              continue;
          }
        }

        phase = 'after_delivery';
        if (epoch != _epoch && !entry.isModalImpression) return;
        _refusalMarks.remove(entry.id);
        if (!entry.isModalImpression && configuration == _configurationGeneration) {
          if (entry.kind == OutboxKind.event) _recordEventDelivery(sentAt);
          if (!_pauseIsOverload &&
              (entry.kind != OutboxKind.event ||
                  (_pause != OutboxPause.server && _pause != OutboxPause.configuration))) {
            _resetDeliveryLevels();
          }
        }
        await _store.removeById(entry.id, phase: phase);
        _log(
          'delivered ${entry.kind.name} ${entry.id}, pending ${_store.length}',
        );
      }
    } catch (error, stackTrace) {
      // Storage is unavailable: stop this drain instead of spinning on it.
      _reportStoreError(
        phase == 'after_delivery' ? StorageOperation.delete : StorageOperation.write,
        error,
        stackTrace,
        phase: phase,
      );
    } finally {
      _personalRetryOverrides.clear();
      _reportAll(drops);
    }
  }

  bool _hasFreshEvidence() {
    final delivered = _lastEventDeliveredAt;
    return delivered != null && Clock.now().difference(delivered) <= Backoff.evidenceWindow;
  }

  bool _sandwich(_FailureMark? mark) =>
      mark != null && _hasFreshEvidence() && _lastEventDeliveredAt!.isAfter(mark.markedAt);

  /// Returns whether this failure holds the whole queue. A proven entry
  /// failure either rejects that entry or defers only its next server retry.
  Future<bool> _handleMarkedFailure(
    OutboxEntry entry,
    DeliveryFailure failure,
    Object error,
    StackTrace stackTrace,
    _Drops drops, {
    bool online = false,
    int? configurationGeneration,
  }) async {
    final previous = _refusalMarks[entry.id];
    final configuration = configurationGeneration ?? _configurationGeneration;
    final isCurrent = configuration == _configurationGeneration;
    final canMark = isCurrent && entry.kind == OutboxKind.event;
    if (failure.isOverload) {
      // Overload supplies no new evidence about this entry. Preserve its
      // history and personal step, but let the shared pause govern its retry.
      if (canMark && previous != null) {
        _refusalMarks[entry.id] = _FailureMark(
          markedAt: previous.markedAt, kind: previous.kind, personalStep: previous.personalStep,
        );
      }
      if (online && _pauseUnlessLonger(OutboxPause.server, overload: true)) {
        _reportPauseIncident(OutboxPause.server, failure.status);
      }
      final epoch = _epoch;
      if (!await _countFailure(entry, error, stackTrace, drops) || epoch != _epoch) { return false; }
      if (!online) _pauseUnlessLonger(OutboxPause.server, overload: true);
      return true;
    }
    final sandwich = canMark && _sandwich(previous);
    if (failure.kind == DeliveryFailureKind.configuration && sandwich) {
      await _reject(
        entry,
        failure.status,
        error,
        stackTrace,
        drops,
        phase: online ? 'release' : 'queue',
      );
      return false;
    }
    final server = failure.kind != DeliveryFailureKind.configuration;
    final wasPersonal = previous != null && previous.personalStep > 0 &&
        (previous.kind == DeliveryFailureKind.server || previous.kind == DeliveryFailureKind.local);
    final personal = canMark && server && (sandwich || (wasPersonal && _hasFreshEvidence()));
    final step = previous?.personalStep ?? 0;
    if (canMark) {
      _refusalMarks[entry.id] = _FailureMark(
        markedAt: Clock.now(),
        kind: failure.kind,
        personalStep: step + (personal ? 1 : 0),
        retryAt: personal
            ? Clock.now().add(
                Backoff.delayFor(
                  step,
                  random: jitter(),
                  schedule: Backoff.serverSchedule,
                  cap: Backoff.serverCap,
                ),
              )
            : null,
      );
    }
    if (server) {
      if (!personal && failure.kind == DeliveryFailureKind.local) { _reportLocalFailure(error, stackTrace); }
      if (!personal && online && _pauseUnlessLonger(OutboxPause.server) && failure.kind == DeliveryFailureKind.server) {
        _reportPauseIncident(OutboxPause.server, failure.status);
      }
      final epoch = _epoch;
      final kept = await _countFailure(entry, error, stackTrace, drops);
      if (!kept && personal && failure.kind == DeliveryFailureKind.local) { _reportLocalFailure(error, stackTrace); }
      if (!kept || epoch != _epoch) {
        return false;
      }
      if (personal && configuration == _configurationGeneration) return false;
      if (personal && failure.kind == DeliveryFailureKind.local) { _reportLocalFailure(error, stackTrace); }
      if (!online || personal) {
        final paused = _pauseUnlessLonger(OutboxPause.server);
        if (paused && online && failure.kind == DeliveryFailureKind.server) {
          _reportPauseIncident(OutboxPause.server, failure.status);
        }
      }
    } else {
      if (_pauseUnlessLonger(OutboxPause.configuration)) {
        _reportPauseIncident(OutboxPause.configuration, failure.status);
      }
    }
    return true;
  }

  Future<void> _reject(
    OutboxEntry entry,
    int? status,
    Object error,
    StackTrace stackTrace,
    _Drops drops, {
    String phase = 'queue',
  }) async {
    final reason = 'HTTP $status';
    _dropped(entry);
    drops.add(reason, entry, error: error, stackTrace: stackTrace);
    await _store.removeById(entry.id, reason: reason, phase: phase);
  }

  /// What is left of [minSendInterval] since the send begun at [lastSendAt];
  /// zero for the first send of a pass. A clock that moved back waits the
  /// interval, no longer.
  Duration _paceDelay(DateTime? lastSendAt) {
    if (lastSendAt == null) return Duration.zero;
    final elapsed = Clock.now().difference(lastSendAt);
    if (elapsed.isNegative) return minSendInterval;
    return elapsed >= minSendInterval ? Duration.zero : minSendInterval - elapsed;
  }

  /// Completes after [delay], or earlier through [_endPaceWait].
  Future<void> _waitForPace(Duration delay) {
    final wait = Completer<void>();
    _paceWait = wait;
    final timer = (paceTimerFactory ?? timerFactory)(delay, () => _endPaceWait(wait));
    // A timer that fired at once has already ended the wait.
    if (identical(_paceWait, wait)) _paceTimer = timer;
    return wait.future;
  }

  /// Ends the drain's pacing wait, [which] one or whichever is running.
  void _endPaceWait([Completer<void>? which]) {
    final wait = _paceWait;
    if (wait == null || (which != null && !identical(which, wait))) return;
    _paceWait = null;
    _paceTimer?.cancel();
    _paceTimer = null;
    wait.complete();
  }

  /// Counts a server failure or local exception against the stored [entry]:
  /// one more attempt, and the first failure time if it has none. Returns
  /// false when that spends the retry budget and the entry was dropped.
  Future<bool> _countFailure(OutboxEntry entry, Object error, StackTrace stackTrace, _Drops drops) async {
    final now = Clock.now().toUtc();
    // The sender may have written the identity it resolved onto the stored
    // entry; count the attempt on that version, or the body just frozen
    // would be replaced by the stale snapshot.
    final current = _storedEntry(entry.id) ?? entry;
    final first = current.firstServerErrorAt;
    // A device clock not set yet (1970 or 2000 until the network sets it) is
    // no time to start the budget from, nor to clamp to; the first failure
    // counted with a set clock starts it. Once set, a first failure in the
    // future (the clock moved back) is clamped to now, like a creation time:
    // the budget must not wait for that date. One from before the clock was
    // set is no start either.
    final DateTime? firstFailure;
    if (!isPlausibleWallClock(now)) {
      firstFailure = first;
    } else if (first == null || first.isAfter(now) || !isPlausibleWallClock(first)) {
      firstFailure = now;
    } else {
      firstFailure = first;
    }
    final updated = current.copyWith(attempts: current.attempts + 1, firstServerErrorAt: firstFailure);
    if (updated.attempts >= retryBudgetAttempts &&
        firstFailure != null &&
        isPlausibleWallClock(now) &&
        now.difference(firstFailure) >= retryBudgetAge) {
      _dropped(updated);
      drops.add('retry budget', updated, error: error, stackTrace: stackTrace);
      await _store.removeById(entry.id, reason: 'retry budget');
      return false;
    }
    await _store.replace(updated);
    return true;
  }

  /// The pause a session request the server failed calls for ([cause] of
  /// an [OutboxNotSent], or what kept an online event off the wire): a
  /// server pause, or the `Retry-After` it asked for; null for any other
  /// cause, which waits like for the network.
  static (OutboxPause, Duration?, bool)? _sessionServerFailure(Object cause) {
    var inner = cause;
    while (inner is OutboxNotSent) {
      inner = inner.cause;
    }
    final failure = classifyDeliveryFailure(inner, now: Clock.now());
    return switch (failure.kind) {
      DeliveryFailureKind.server => (OutboxPause.server, null, failure.isOverload),
      DeliveryFailureKind.retryAfter => (OutboxPause.retryAfter, failure.retryAfter, false),
      _ => null,
    };
  }

  /// The next step of [pause]'s schedule, jitter included; the step itself
  /// moves on only in [_startPause].
  Duration _nextDelay(OutboxPause pause, {Duration? retryAfter}) => switch (pause) {
    OutboxPause.network => Backoff.delayFor(_networkLevel, random: jitter()),
    OutboxPause.server => Backoff.delayFor(
      _serverLevel,
      random: jitter(),
      schedule: Backoff.serverSchedule,
      cap: Backoff.serverCap,
    ),
    OutboxPause.configuration => Backoff.delayFor(
      _configurationLevel,
      random: jitter(),
      schedule: Backoff.configurationSchedule,
      cap: Backoff.configurationCap,
    ),
    // Already clamped to [minRetryAfter, maxRetryAfter]; no jitter.
    OutboxPause.retryAfter => retryAfter ?? minRetryAfter,
    OutboxPause.none => throw ArgumentError.value(pause, 'pause', 'has no schedule'),
  };

  /// Holds ordinary entries back for [delay] after a failure of [pause]'s
  /// kind, and moves that schedule one step on.
  void _startPause(OutboxPause pause, Duration delay, {bool overload = false}) {
    switch (pause) {
      case OutboxPause.network:
        _networkLevel++;
      case OutboxPause.server:
        _serverLevel++;
      case OutboxPause.configuration:
        _configurationLevel++;
      case OutboxPause.retryAfter:
      case OutboxPause.none:
        break;
    }
    _pause = pause;
    _pauseIsOverload = pause == OutboxPause.server && overload;
    _pauseStartedAt = Clock.now().toUtc();
    _pauseUntil = _pauseStartedAt!.add(delay);
    _log(
      'retry in ${delay.inSeconds}s (after ${pause.name}, network level $_networkLevel, '
      'server level $_serverLevel, configuration level $_configurationLevel)',
    );
    _armPauseTimer(delay);
  }

  /// Wakes the queue when the current pause is over, [delay] from now. In
  /// the background (a send that was on the wire failed after the app left)
  /// only the pause is kept; the return to the foreground arms the timer.
  void _armPauseTimer(Duration delay) {
    _cancelTimer();
    if (_inBackground) return;
    _timer = timerFactory(delay, () {
      _timer = null;
      _pause = OutboxPause.none;
      _pauseIsOverload = false;
      _pauseStartedAt = null;
      _pauseUntil = null;
      poke();
    });
  }

  /// The longest a pause of [pause] kind can last: what is left of it after
  /// the clock moved back is capped by it.
  static Duration _pauseCap(OutboxPause pause) => switch (pause) {
    OutboxPause.server => Backoff.serverCap,
    OutboxPause.configuration => Backoff.configurationCap,
    OutboxPause.none || OutboxPause.network || OutboxPause.retryAfter => maxRetryAfter,
  };

  /// The network is back: a network pause is over and its schedule restarts.
  void _endNetworkPause() {
    _networkLevel = 0;
    if (_pause == OutboxPause.network) _endPause();
  }

  void _endPause() {
    _cancelTimer();
    _pause = OutboxPause.none;
    _pauseIsOverload = false;
    _pauseStartedAt = null;
    _pauseUntil = null;
  }

  /// Nothing left to retry: every pause, schedule and incident starts over.
  void _resetBackoff() {
    _reportedIncidents.clear();
    _networkLevel = 0;
    _serverLevel = 0;
    _configurationLevel = 0;
    _endPause();
  }

  /// What [clear] resets: the network and configuration pauses and their
  /// schedules, which are about this device and its settings. A server or
  /// Retry-After pause is the server's: it keeps its end, its timer, the
  /// server schedule and its reported incident.
  void _resetClientPauses() {
    _reportedIncidents.remove(OutboxPause.configuration);
    _networkLevel = 0;
    _configurationLevel = 0;
    if (_pause == OutboxPause.network || _pause == OutboxPause.configuration) { _endPause(); }
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
    _personalWakeAt = null;
  }

  /// Shares the pause timer while no shared pause runs. Only this namespace's
  /// unreserved entries can wake the foreground owner; WRIMP keeps its timer.
  void _armPersonalRetryTimer() {
    if (_pause != OutboxPause.none) return;
    if (!_started || _migrating || _inBackground || !_canDrain || !_settings().enabled) {
      _cancelTimer();
      return;
    }
    final now = Clock.now();
    final isCurrent = _currentFilter();
    DateTime? earliest;
    for (final entry in _store.snapshot()) {
      if (entry.isModalImpression || _inFlight.contains(entry.id) || !isCurrent(entry) ||
          _inPeerGrace(entry, now) != null) {
        continue;
      }
      final retry = _refusalMarks[entry.id]?.retryAt;
      if (retry != null && (earliest == null || retry.isBefore(earliest))) { earliest = retry; }
    }
    if (earliest == _personalWakeAt && _timer?.isActive == true) return;
    _cancelTimer();
    if (earliest == null) return;
    _personalWakeAt = earliest;
    final delay = earliest.difference(now);
    _timer = timerFactory(delay.isNegative ? Duration.zero : delay, () {
      _timer = null;
      _personalWakeAt = null;
      poke();
    });
  }

  void _registerLifecycleObserver() {
    if (!lifecycleObserverEnabled) return;
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {
      // No widgets binding (pure Dart context): rely on the other signals.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _inBackground = false;
        _wakeModalRetries();
        _endNetworkPause();
        _resumePause();
        // An engine that handed the queue over while in the background asks
        // for it again (poke does when this one does not own it).
        poke();
      // The pause and its end time stay; [_resumePause] picks them up.
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        // An engine whose view is gone lets another one drain; the return
        // to the foreground asks for the queue again.
        if (state == AppLifecycleState.detached) _owner.release();
        _inBackground = true;
        _cancelTimer();
        _endPaceWait();
        _modalTimer?.cancel();
        _modalTimer = null;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  /// Back in the foreground: a pause that is not over yet waits for the rest
  /// of its time, at most its cap (the clock may have moved back meanwhile);
  /// one that ended in the background is over now.
  void _resumePause() {
    final until = _pauseUntil;
    if (_pause == OutboxPause.none || until == null) return;
    final now = Clock.now().toUtc();
    final cap = _pauseCap(_pause);
    var remaining = until.difference(now);
    if (remaining <= Duration.zero) {
      _endPause();
      return;
    }
    if (remaining > cap) {
      remaining = cap;
      _pauseUntil = now.add(cap);
    }
    _armPauseTimer(remaining);
  }

  /// [ErrorReporter.report] turns it into its one TLS warning per launch.
  void _reportTlsFailure(Object error, StackTrace stackTrace) {
    ErrorReporter.instance.report(
      message: 'Outbox send failed: ${ErrorReporter.messageForError(error)}',
      level: 'warning',
      section: 'OutboxDispatcher.send',
      stacktrace: stackTrace.toString(),
      tags: const {'category': 'delivery'},
      cause: error,
    );
  }

  /// One report type for a configuration refusal, whether the event stayed
  /// queued or made its online attempt without a reservation.
  void reportConfigurationRefusal(int? status, {required bool queuePaused, Object? cause, StackTrace? stackTrace}) {
    final statusText = status == null || status <= 0 ? '3xx' : '$status';
    ErrorReporter.instance.report(
      message: 'Event delivery refused by configuration: HTTP $statusText',
      level: 'error',
      section: 'OutboxDispatcher',
      stacktrace: stackTrace?.toString(),
      extra: {'status': status, 'context': queuePaused ? 'queue paused' : 'sent without the queue'},
      tags: const {'category': 'delivery', 'endpoint': 'event', 'outcome': 'configuration'},
      cause: cause,
    );
  }

  /// Configuration pauses rely on the report limiter alone: each HTTP class
  /// may report once per launch, and a failed delivery may be retried.
  /// Retry-After and the server pause of an online event report only their
  /// first pause since the last delivery; queued server retries stay quiet.
  void _reportPauseIncident(OutboxPause pause, int? status) {
    if (pause == OutboxPause.configuration) {
      reportConfigurationRefusal(status, queuePaused: true);
      return;
    }
    if (!_reportedIncidents.add(pause)) return;
    final (message, outcome) = pause == OutboxPause.retryAfter
        ? ('Outbox paused by Retry-After on HTTP $status', 'retry_after')
        : ('Outbox paused after HTTP $status on /event', 'server_error');
    ErrorReporter.instance.report(
      message: message,
      level: 'warning',
      section: 'OutboxDispatcher',
      extra: {'status': status},
      tags: {'category': 'delivery', 'outcome': outcome},
    );
  }

  /// One report per exception type per launch: the type is all the message
  /// carries.
  void _reportLocalFailure(Object error, StackTrace stackTrace) {
    _log('send failed locally: ${ErrorReporter.messageForError(error)}');
    ErrorReporter.instance.report(
      message: 'Outbox send failed locally: ${error.runtimeType}',
      level: 'error',
      section: 'OutboxDispatcher.send',
      stacktrace: stackTrace.toString(),
      extra: {'error': ErrorReporter.boundedErrorDescription(error)},
      tags: const {'category': 'delivery', 'outcome': 'local_error'},
    );
  }

  /// Per-entry side of a drop: the owner releases what it held for [entry]
  /// (a WRIMP reservation) right away; the report waits for the summary.
  void _dropped(OutboxEntry entry) {
    _refusalMarks.remove(entry.id);
    _personalRetryOverrides.remove(entry.id);
    _onDropped?.call(entry);
    _modalRetryOverrides.remove(entry.id);
  }

  void _reportAll(_Drops drops) {
    for (final MapEntry(key: reason, value: batch) in drops.byReason.entries) {
      _reportDrops(
        reason,
        batch.entries,
        error: batch.error,
        stackTrace: batch.stackTrace,
        errors: batch.descriptions,
      );
    }
  }

  /// Ids listed in the drop log line; the rest are only counted.
  static const int _maxLoggedDropIds = 10;

  /// Distinct failure descriptions kept per drop summary.
  static const int _maxDropErrors = 5;

  /// One report for every entry a check or drain pass dropped for [reason].
  /// [error] is the failure behind the first of them, if any; its description
  /// goes to `extra`, so the message, and with it the report type, stays the
  /// same however many entries were dropped. [errors] are the distinct
  /// descriptions of all of them, at most [_maxDropErrors].
  void _reportDrops(
    String reason,
    List<OutboxEntry> entries, {
    Object? error,
    StackTrace? stackTrace,
    List<String>? errors,
  }) {
    if (entries.isEmpty) return;
    final listed = entries.take(_maxLoggedDropIds).map((e) => '${e.kind.name} ${e.id}').join(', ');
    final more = entries.length > _maxLoggedDropIds ? ', +${entries.length - _maxLoggedDropIds} more' : '';
    _log('dropped ${entries.length} ($listed$more): $reason');
    final first = error == null ? null : ErrorReporter.boundedErrorDescription(error);
    ErrorReporter.instance.report(
      message: 'Outbox dropped ${entries.length} entries: $reason',
      level: 'warning',
      section: 'OutboxDispatcher',
      stacktrace: stackTrace?.toString(),
      extra: {
        'count': entries.length,
        'reason': reason,
        // Sorted names in a list: the payload must stay JSON-encodable.
        'kinds': entries.map((e) => e.kind.name).toSet().toList()..sort(),
        'error': ?first,
        if (first != null) 'errors': (errors == null || errors.isEmpty) ? [first] : errors.take(_maxDropErrors).toList(),
      },
      tags: {'category': 'delivery', 'outcome': reason},
    );
  }

  void _reportStoreError(
    StorageOperation operation,
    Object error,
    StackTrace stackTrace, {
    required String phase,
    Map<String, dynamic>? extra,
    Object? cause,
  }) {
    _log('store unavailable in $phase${extra == null ? '' : ' $extra'}: ${ErrorReporter.messageForError(error)}');
    reportOutboxStoreError(operation, error, stackTrace, phase: phase, extra: extra, cause: cause);
  }

  // A modal callback or best-effort send failed, independently of storage.
  void _reportModalError(String section, Object error, StackTrace stackTrace, {Object? cause}) {
    _log('failure in $section: ${ErrorReporter.messageForError(error)}');
    ErrorReporter.instance.report(
      message: 'Outbox store unavailable: ${ErrorReporter.messageForError(error)}',
      level: 'warning',
      section: 'OutboxDispatcher.$section',
      stacktrace: stackTrace.toString(),
      tags: const {'category': 'delivery', 'outcome': 'store_error'},
      cause: cause,
    );
  }

  void _log(String message) {
    if (LoggerManager.instance.isInitialized) talker.debug('[outbox] $message');
  }
}

/// Process-local failure history; persisted attempts keep their existing budget.
class _FailureMark {
  const _FailureMark({
    required this.markedAt,
    required this.kind,
    required this.personalStep,
    this.retryAt,
  });
  final DateTime markedAt;
  final DeliveryFailureKind kind;
  final int personalStep;
  final DateTime? retryAt;
}

/// The entries one drain pass (or one modal failure) dropped, grouped by
/// reason in the order the reasons first appeared.
class _Drops {
  final Map<String, _DropBatch> byReason = {};

  void add(String reason, OutboxEntry entry, {Object? error, StackTrace? stackTrace}) {
    final batch = byReason.putIfAbsent(reason, _DropBatch.new);
    batch.entries.add(entry);
    if (error == null) return;
    if (batch.error == null) {
      batch.error = error;
      batch.stackTrace = stackTrace;
    }
    if (batch.descriptions.length < OutboxDispatcher._maxDropErrors) {
      final description = ErrorReporter.boundedErrorDescription(error);
      if (!batch.descriptions.contains(description)) { batch.descriptions.add(description); }
    }
  }
}

class _DropBatch {
  final List<OutboxEntry> entries = [];
  Object? error;
  StackTrace? stackTrace;

  /// Distinct, bounded failure descriptions, at most five.
  final List<String> descriptions = [];
}
