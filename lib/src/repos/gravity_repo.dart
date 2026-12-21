import 'dart:async';
import 'dart:io';
import 'dart:convert';
import '../utils/requested_variation.dart';
import '../data/api/retry_class.dart';
import 'package:crypto/crypto.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';

import 'package:flutter/foundation.dart';
import 'package:gravity_sdk/gravity_sdk.dart' show GravitySDK;
import 'package:gravity_sdk/src/data/batching/request_batcher.dart';
import 'package:gravity_sdk/src/data/outbox/delivery_failure.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_namespace.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/repos/choose_batch_keys.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/external/gravity_data_response.dart';
import 'package:gravity_sdk/src/models/external/page_context.dart';
import 'package:gravity_sdk/src/models/external/rt_rule.dart';
import 'package:gravity_sdk/src/models/external/trigger_event.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:uuid/uuid.dart';

import '../data/api/api.dart';
import '../data/error_reporting/error_helpers.dart';
import '../data/error_reporting/error_reporter.dart';
import '../data/api/content_ids_response.dart';
import '../data/api/content_response.dart';
import '../models/external/content_settings.dart';
import '../models/external/options.dart';
import '../models/external/user.dart';
import '../version.dart';

/// Ownership of the session gate as one request carries it: taken (or not)
/// before the first await, possibly handed over to a new owner when a reset
/// invalidates it, and always readable by the request's error path.
class _SessionOwnership {
  _SessionOwnership(this.completer, this.generation);

  /// The gate this request holds, or null while somebody else owns it.
  Completer<void>? completer;

  /// The session generation the identity below belongs to.
  int generation;
}

class GravityRepo {
  GravityRepo._() {
    Api.onRequestSucceeded = () => outbox.onRequestSucceeded();
  }

  static final GravityRepo instance = GravityRepo._();

  final _api = Api();
  final _sessionManager = SessionManager.instance;

  /// Deferred delivery of requests that failed for network reasons.
  late final OutboxDispatcher outbox = OutboxDispatcher(
    store: OutboxStore(),
    sender: sendOutboxEntry,
    settings: () => GravitySDK.instance.offlineQueue,
    namespace: () => queueNamespace(GravitySDK.instance.apiKey, GravitySDK.instance.section),
    modalFilter: currentModalFilter,
    onDropped: (entry) {
      if (!entry.isModalImpression) return;
      final scope = entry.body?['scope'];
      final campaign = entry.body?['campaignId'];
      if (scope is String && campaign is String) {
        final token = entry.body?['reservationToken'];
        InAppPresentationGate.instance.rejected(scope, campaign, token is String ? token : null);
      }
    },
  );

  /// The outbox namespace for [apiKey] and [section]; empty before
  /// initialize() set an api key, so nothing is migrated or stamped with a
  /// namespace that no key will ever own.
  static String queueNamespace(String apiKey, String section) =>
      apiKey.isEmpty ? '' : outboxNamespace(apiKey, section);

  /// Builds the test for WRIMP of the current api key: a WRIMP follows the
  /// key it was shown under, whatever the section. One without a fingerprint
  /// counts as current, so the send rejects and drops it.
  static bool Function(OutboxEntry entry) currentModalFilter() {
    final current = _fingerprint(GravitySDK.instance.apiKey);
    return (entry) {
      final fingerprint = entry.body?['apiKeyFingerprint'];
      return fingerprint is! String || fingerprint == current;
    };
  }

  /// Sends one persisted entry. Responses are used only as a success signal:
  /// campaigns are ignored.
  ///
  /// The dispatcher picked the entry for the api key and section current
  /// now; if initialize() changes either while the send waits (for a session,
  /// for storage), [OutboxNamespaceChanged] stops it before the next request,
  /// and the key captured here goes out explicitly, so a change between that
  /// check and the request cannot send the entry with another key.
  Future<void> sendOutboxEntry(OutboxEntry entry) async {
    // Queue generation this event delivery belongs to; a clearQueue() bumps
    // it and the event must stop rather than send what was just dropped.
    final epoch = outbox.epoch;
    final apiKey = GravitySDK.instance.apiKey;
    final namespace = queueNamespace(apiKey, GravitySDK.instance.section);
    final stored = entry.namespace ?? '';
    void checkNamespace() {
      if ((stored.isNotEmpty && stored != namespace) ||
          queueNamespace(GravitySDK.instance.apiKey, GravitySDK.instance.section) != namespace) {
        throw const OutboxNamespaceChanged();
      }
    }

    switch (entry.kind) {
      case OutboxKind.event:
        await _sendDeferredEvent(entry, epoch, apiKey, checkNamespace);
      case OutboxKind.engagement:
        if (entry.isModalImpression) {
          final body = outbox.snapshot.where((e) => e.id == entry.id).firstOrNull?.body ?? entry.body!;
          final urls = body['urls'];
          if (urls is! List ||
              urls.isEmpty ||
              urls.any((url) => url is! String) ||
              body['scope'] is! String ||
              body['campaignId'] is! String) {
            throw const FormatException('Invalid modal impression entry');
          }
          // A clearQueue() meanwhile does not stop it: WRIMP is not part of
          // what it drops, and the acknowledgement below must still happen.
          final nextUrlIndex = body['nextUrlIndex'] ?? 0;
          if (nextUrlIndex is! int || nextUrlIndex < 0 || nextUrlIndex > urls.length) {
            throw const FormatException('Invalid modal impression progress');
          }
          final savedCompleted = body['completedUrlIndexes'];
          if (savedCompleted != null && (savedCompleted is! List ||
              savedCompleted.any((index) => index is! int || index < 0 || index >= urls.length))) {
            throw const FormatException('Invalid modal URL completions');
          }
          final completed = <int>{
            if (savedCompleted is List) ...savedCompleted.cast<int>(),
          };
          var hasDeliveredUrl = body['hasDeliveredUrl'] == true ||
              (!body.containsKey('hasDeliveredUrl') && nextUrlIndex > 0);
          var prefix = nextUrlIndex;
          Object? rejection;
          StackTrace? rejectionTrace;
          Object? retryError;
          StackTrace? retryTrace;
          final unreachable = <String>{};
          for (var index = nextUrlIndex; index < urls.length; index++) {
            if (index < prefix || completed.contains(index)) continue;
            final authority = Uri.tryParse(urls[index] as String)?.authority;
            // The rest of a host that did not answer waits for the next attempt.
            if (unreachable.contains(authority)) continue;
            // Never keep or restore a credential from disk. Recheck before
            // each URL because initialize() can change the key during a send.
            final apiKey = GravitySDK.instance.apiKey;
            final fingerprint = body['apiKeyFingerprint'];
            if (fingerprint is! String) {
              throw const FormatException('Modal impression fingerprint missing');
            }
            // Shown under another key: it stays queued for that key.
            if (fingerprint != _fingerprint(apiKey)) { throw const OutboxNamespaceChanged(); }
            try {
              await _api.triggerEventUrl(urls[index] as String, deferred: true, apiKey: apiKey);
              hasDeliveredUrl = true;
            } catch (error, stackTrace) {
              final retryClass = classifyError(error);
              if (retryClass != RetryClass.permanent) {
                if (retryClass == RetryClass.transient && authority != null) {
                  unreachable.add(authority);
                }
                retryError ??= error;
                retryTrace ??= stackTrace;
                continue;
              }
              // A rejected URL cannot prevent independent URLs from being sent.
              rejection ??= error;
              rejectionTrace ??= stackTrace;
              ErrorReporter.instance.report(
                message: ErrorReporter.messageForError(error), level: 'warning',
                section: 'GravityRepo.modalImpressionUrl', stacktrace: stackTrace.toString(),
                tags: const {'category': 'tracking'}, cause: error,
              );
            }
            completed.add(index);
            while (completed.remove(prefix)) { prefix++; }
            await outbox.recordModalUrlProgress(entry.id, prefix,
              completedUrlIndexes: completed.toList(), hasDeliveredUrl: hasDeliveredUrl);
          }
          if (retryError != null) Error.throwWithStackTrace(retryError, retryTrace!);
          if (!hasDeliveredUrl) {
            Error.throwWithStackTrace(
              rejection ?? const FormatException('All modal impression URLs were permanently rejected'),
              rejectionTrace ?? StackTrace.current,
            );
          }
          InAppPresentationGate.instance.acknowledged(
            body['scope'] as String,
            body['campaignId'] as String,
            token: body['reservationToken'] as String? ?? '',
          );
        } else {
          checkNamespace();
          await _api.triggerEventUrl(entry.url!, deferred: true, apiKey: apiKey);
        }
      case OutboxKind.visit:
        throw UnsupportedError('visit entries are not delivered by this version');
    }
  }

  /// Reuses main session initialization only while this queued anonymous
  /// event still belongs to the same persisted and process-local owner.
  /// [apiKey] is sent with every request; [checkNamespace] throws
  /// [OutboxNamespaceChanged] when the entry no longer belongs to the current
  /// queue and runs before each of them.
  ///
  /// A failure before the request goes out (reading the event lifetime or
  /// the session user, binding the identity) is not an attempt of the event:
  /// it reaches the outbox as [OutboxNotSent], reported here unless it is
  /// one already (its own path reported it).
  Future<void> _sendDeferredEvent(
    OutboxEntry entry,
    int epoch,
    String apiKey,
    void Function() checkNamespace,
  ) async {
    var sent = false;
    Future<User?> post(Map<String, dynamic> body) {
      checkNamespace();
      sent = true;
      return _api.postDeferredEvent(body, apiKey: apiKey);
    }

    try {
      await _prepareAndSendDeferredEvent(entry, epoch, checkNamespace, post);
    } catch (error, stackTrace) {
      if (sent || error is OutboxNamespaceChanged || error is OutboxNotSent) { rethrow; }
      // Not the event's failure, but the session's: reported as /visit's
      // are (network failures are skipped by the report policy, the rest
      // once per launch), never by the outbox.
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: 'error',
        section: 'GravityRepo.visit',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'event', 'phase': 'deferred_session'},
        cause: error,
      );
      Error.throwWithStackTrace(OutboxNotSent(error), stackTrace);
    }
  }

  Future<void> _prepareAndSendDeferredEvent(
    OutboxEntry entry,
    int epoch,
    void Function() checkNamespace,
    Future<User?> Function(Map<String, dynamic> body) post,
  ) async {
    final body = entry.body!;
    if (_hasIdentity(body['user'])) {
      await post(body);
      return;
    }
    final sessionGeneration = _sessionManager.generation;
    final processGeneration = _sessionManager.anonymousGeneration;
    bool sameOwner() => sessionGeneration == _sessionManager.generation &&
        processGeneration == _sessionManager.anonymousGeneration &&
        (entry.anonymousGeneration ?? 0) == processGeneration;
    final token = sameOwner() ? await _sessionManager.readEventLifetime() : null;
    if (outbox.epoch != epoch) return;
    if (!sameOwner() || token == null || token != entry.eventLifetime) {
      await post(body);
      return;
    }
    // Before this event can become the session's first request.
    checkNamespace();
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(null), sessionGeneration,
    );
    try {
      final user = await _resolveSessionUser(null, ownership);
      if (outbox.epoch != epoch) {
        _releaseSessionOwnership(ownership);
        return;
      }
      if (!sameOwner()) {
        _releaseSessionOwnership(ownership);
        await post(body);
        return;
      }
      void checkNamespaceOwned() {
        try {
          checkNamespace();
        } on OutboxNamespaceChanged {
          // Not this queue's event any more: the session is not its to set up.
          _releaseSessionOwnership(ownership);
          rethrow;
        }
      }

      // The session it waited for may have ended under another key: its
      // identity must not be written onto this entry.
      checkNamespaceOwned();
      var resolved = _withIdentity(body, user);
      if (!identical(resolved, body)) {
        await _sessionManager.bindEventLifetime(
          token, sessionGeneration, processGeneration,
          () => outbox.update(entry.copyWith(body: resolved),
            requirePersistence: true,
            precondition: () => sameOwner() && outbox.epoch == epoch),
        );
        if (outbox.epoch != epoch) {
          _releaseSessionOwnership(ownership);
          return;
        }
        resolved = outbox.snapshot.where((e) => e.id == entry.id).firstOrNull?.body ?? body;
      }
      checkNamespaceOwned();
      final serverUser = await post(resolved);
      // An answer that could not be read is still a delivery, but it names
      // no user: the current one stays as it is.
      if (serverUser != null && sameOwner()) {
        await _finalizeSession(null, serverUser, ownership.completer, sessionGeneration);
      } else {
        _releaseSessionOwnership(ownership);
      }
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);
      rethrow;
    }
  }

  /// Identity of a body already frozen as JSON.
  static bool _hasIdentity(Object? user) => user is Map && (user['uid'] != null || user['custom'] != null);

  /// Identity of a live [User]. The JSON check above answers false for every
  /// [User], so the two cannot share one predicate.
  static bool _hasUserIdentity(User? user) => user?.uid != null || user?.custom != null;

  static Map<String, dynamic> _withIdentity(Map<String, dynamic> body, User? user) {
    final uid = user?.uid;
    if (uid == null) return body;
    final existing = body['user'];
    final ses = user?.ses;
    return {
      ...body,
      'user': {
        ...(existing is Map<String, dynamic> ? existing : const <String, dynamic>{}),
        'uid': uid,
        'ses': ?ses,
      },
    };
  }

  static OutboxEntry _eventEntry(
    Map<String, dynamic> body,
    DateTime raisedAt,
    int anonymousGeneration,
    String? eventLifetime,
    String? namespace,
  ) => OutboxEntry(
    id: const Uuid().v4(),
    kind: OutboxKind.event,
    createdAt: raisedAt.toUtc(),
    body: body,
    anonymousGeneration: anonymousGeneration,
    eventLifetime: eventLifetime,
    namespace: namespace,
  );

  /// Baked into [_chooseBatcher] on first use; override in tests before the
  /// first getContent* call to widen the merge window.
  @visibleForTesting
  static Duration chooseBatchDelay = const Duration(milliseconds: 10);

  /// Observes tracking batches without replacing the production transport.
  @visibleForTesting
  static void Function(List<String> urls)? triggerEventUrlsObserver;

  /// Replaces the Prefs read of the stored uid in the session owner's identity
  /// snapshot; tests use it to make that read fail.
  @visibleForTesting
  static Future<String?> Function()? storedUserIdReadOverride;

  /// Replaces the whole [event] pipeline in tests. Invoked synchronously so
  /// side effects scheduled by the caller during a fire-and-forget dispatch
  /// happen inside that dispatch (the double-tap tests depend on this).
  @visibleForTesting
  static Future<CampaignIdsResponse> Function(
    List<TriggerEvent> events,
    PageContext pageContext,
  )?
  eventOverride;

  late final _chooseBatcher = RequestBatcher<ContentResponse>(
    batchExecutor: _executeChooseBatch,
    batchDelay: chooseBatchDelay,
    dedupKeyGenerator: chooseDedupKey,
    groupKeyGenerator: chooseGroupKey,
  );

  /// Choose requests currently waiting in the batch window.
  @visibleForTesting
  int get debugPendingChooseRequests => _chooseBatcher.pendingCount;

  Future<CampaignIdsResponse> event({
    required List<TriggerEvent> events,
    User? customUser,
    required PageContext pageContext,
    required Options options,
  }) async {
    final override = eventOverride;
    if (override != null) return override(events, pageContext);

    // The event happened now; everything below may wait for the session.
    final raisedAt = Clock.now();
    final anonymousGeneration = _sessionManager.anonymousGeneration;
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(customUser),
      _sessionManager.generation,
    );

    // Generation before the user snapshot: if a reset lands between the two,
    // the stale user must carry a stale generation so saveUser skips it.
    final raisedGen = ownership.generation;

    Map<String, dynamic>? frozen;
    OutboxEntry? reserved;
    OutboxEntry? failedReservation;
    String? capturedLifetime;
    String? capturedNamespace;
    int? capturedConfiguration;
    // Until our own request is on the wire, any failure is someone else's
    // (the session request we waited for, storage) and says nothing about
    // this event: it must stay queued rather than be dropped as rejected.
    var sent = false;
    // Queue generation this call belongs to; a clearQueue() bumps it.
    final epoch = outbox.epoch;
    try {
      // Everything the body needs, with the identity known right now, then
      // disk first: a process killed while this call waits for a session
      // another request is creating, or while its own request hangs, must
      // not lose the event. The drain steps over the entry until we let go.
      // Reserve the cold-start read before yielding: even if a reset follows
      // while storage is loading, the event keeps the uid from before it.
      // Do not reserve an anonymous body before this snapshot has resolved.
      final snapshot = _sessionManager.snapshotEventUser(customUser);
      final lifetimeSnapshot = _sessionManager.captureEventLifetime(snapshot);
      final known = await snapshot;
      final eventLifetime = await lifetimeSnapshot;
      capturedLifetime = eventLifetime;
      final context = await _mixPageContextAttributes(pageContext);
      // Capture the whole namespace before device preparation or storage
      // yields: initialize() may change it before the request is sent.
      final apiKey = GravitySDK.instance.apiKey;
      final section = GravitySDK.instance.section;
      capturedConfiguration = outbox.configurationGeneration;
      capturedNamespace = queueNamespace(apiKey, section);
      frozen = await _api.buildEventBody(
        events,
        known,
        context,
        options,
        now: raisedAt,
        section: section,
      );
      final entry = _eventEntry(frozen, raisedAt, anonymousGeneration, capturedLifetime, capturedNamespace);
      // Asked inside the write: a clear that lands while the body is being
      // built or while the write waits its turn keeps the event off the disk,
      // where a restart would otherwise find it and send it.
      if (await outbox.reserve(
        entry,
        precondition: () => outbox.epoch == epoch,
        onPersistenceFailure: () => failedReservation = entry,
      )) {
        reserved = entry;
      }
      if (outbox.epoch != epoch) {
        if (reserved != null) await outbox.discard(reserved.id);
        _releaseSessionOwnership(ownership);
        return const CampaignIdsResponse(user: User());
      }

      final resolved = await _resolveSessionUser(
        customUser,
        ownership,
        keepsItsIdentity: _hasUserIdentity(known),
      );
      // clearQueue() ran after this call began: the event was part of what
      // the caller asked to drop, and that holds whether or not it ever
      // reached the disk — a reservation the storage refused, or a queue
      // switched off, does not buy the event a way past the cancellation.
      if (outbox.epoch != epoch) {
        if (reserved != null) await outbox.discard(reserved.id);
        // Nothing goes on the wire, so no session will come back: a gate this
        // call owns (taken up front or adopted above) must not stay pending.
        // Without a session the next request elects an owner again.
        _releaseSessionOwnership(ownership);
        return const CampaignIdsResponse(user: User());
      }

      final owner = _eventOwner(
        known,
        resolved,
        identityChanged:
            raisedGen != ownership.generation,
      );
      var body = _withUser(frozen, owner);
      // Whatever has to be re-queued below is re-queued for the same user as
      // the request on the wire.
      frozen = body;
      // The event belongs to the user it was raised for: freeze that identity
      // before sending, or a replay after a logout would attribute it to
      // whoever is signed in by then.
      if (reserved != null && !_sameIdentity(known, owner)) {
        reserved = reserved.copyWith(body: body);
        // This is the body about to go on the wire, regardless of a custom
        // identity change while initialization was pending. A retry must keep it.
        await outbox.update(reserved, precondition: () => outbox.epoch == epoch);
      }
      // That write is a suspension point of its own: a clear inside it takes
      // this event with it just as one before it would.
      if (outbox.epoch != epoch) {
        if (reserved != null) await outbox.discard(reserved.id);
        _releaseSessionOwnership(ownership);
        return const CampaignIdsResponse(user: User());
      }

      sent = true;
      final sentAt = Clock.now();
      final response = await _api.postEventBody(
        body,
        apiKey: apiKey,
        stopRetry: () => outbox.epoch != epoch,
      );

      if (response == null) {
        // Delivered, but the answer names no user and no campaign (empty, or
        // unreadable and reported by the Api once per launch): the current
        // user stays, and the session is neither set up nor failed by it.
        _releaseSessionOwnership(ownership);
        await outbox.complete(
          reserved?.id,
          sentAt: sentAt,
          epoch: epoch,
          configurationGeneration: capturedConfiguration,
        );
        return const CampaignIdsResponse(user: User());
      }
      await _finalizeSession(
        customUser,
        response.serverUser,
        ownership.completer,
        _hasUserIdentity(known) ? raisedGen : ownership.generation,
      );
      await outbox.complete(
        reserved?.id,
        sentAt: sentAt,
        epoch: epoch,
        configurationGeneration: capturedConfiguration,
      );
      return response;
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);

      // A queue cleared meanwhile takes this event with it: nothing that
      // began before the clear may put itself back.
      final cleared = outbox.epoch != epoch;
      // Before our own request was on the wire the failure says nothing about
      // this event. After it, the event stays queued unless the server
      // refused it for good or answered 2xx (an unreadable success was still
      // delivered).
      final failure = sent || cleared ? classifyDeliveryFailure(error, now: Clock.now()) : null;
      if (cleared && failure?.isTls != true && failure?.kind != DeliveryFailureKind.local) {
        if (reserved != null) await outbox.discard(reserved.id);
        // The facade must ignore this cleared request too. TLS and local
        // failures still reach their normal report below.
        ErrorReporter.markReported(error);
        rethrow;
      }
      final keep = !cleared && (failure == null || _keepsEventQueued.contains(failure.kind));
      var queued = false;
      var reported = false;
      if (keep && reserved != null) {
        // Already on disk: it stays there even if the queue was switched off
        // meanwhile (disabled only stops sending, it never drops entries).
        await outbox.release(
          reserved.id,
          failure: sent ? error : null,
          cause: error,
          stackTrace: stackTrace,
          configurationGeneration: capturedConfiguration,
        );
        queued = true;
      } else if (keep && frozen != null && GravitySDK.instance.offlineQueue.enabled) {
        // Built but never reserved (storage refused, or the queue was off at
        // the time): one more try to get it on disk, then handed over like a
        // reserved one, so a server failure pauses the queue instead of
        // waking it. The epoch is checked inside the write, where a clear can
        // no longer slip past it.
        final entry = _eventEntry(
          frozen,
          raisedAt,
          anonymousGeneration,
          capturedLifetime,
          capturedNamespace,
        );
        queued = await outbox.reserve(
          entry,
          precondition: () => outbox.epoch == epoch,
        );
        if (queued) {
          await outbox.release(
            entry.id,
            failure: sent ? error : null,
            cause: error,
            stackTrace: stackTrace,
            configurationGeneration: capturedConfiguration,
          );
        }
      } else if (reserved != null) {
        // A refusal (row 7) of a stored entry goes into the dispatcher's
        // drop summary; that is this failure's report.
        reported = await outbox.discard(reserved.id, failure: sent && !cleared ? error : null);
      } else if (!cleared && sent && failedReservation != null) {
        reported = outbox.reportRejectedEntry(failedReservation!, error);
      }

      // A queued event is not reported: the outbox dispatcher reports what
      // happens to the queue, not each event that went into it.
      if (queued) return const CampaignIdsResponse(user: User());
      if (reported) {
        // The drop summary was this failure's report: the facade that
        // catches it next must not send another one.
        ErrorReporter.markReported(error);
        rethrow;
      }
      if (sent && failure?.kind == DeliveryFailureKind.configuration) {
        outbox.reportConfigurationRefusal(failure!.status, queuePaused: reserved != null, cause: error, stackTrace: stackTrace);
        rethrow;
      }
      if (sent && failure?.kind == DeliveryFailureKind.rejected) {
        ErrorReporter.instance.report(
          message: 'Event rejected: HTTP ${failure!.status}',
          level: 'warning',
          section: 'OutboxDispatcher',
          stacktrace: stackTrace.toString(),
          tags: const {'category': 'delivery', 'endpoint': 'event', 'outcome': 'rejected'},
          cause: error,
        );
        rethrow;
      }
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo.event',
        stacktrace: stackTrace.toString(),
        tags: {
          'category': categorizeError(error),
          'endpoint': 'event',
          'outcome': 'failed',
        },
        cause: error,
      );
      rethrow;
    }
  }

  /// Failures of an online `/event` after which the event waits in the
  /// queue: the server may take it later.
  static const _keepsEventQueued = {
    DeliveryFailureKind.network,
    DeliveryFailureKind.server,
    DeliveryFailureKind.retryAfter,
    DeliveryFailureKind.configuration,
    DeliveryFailureKind.local,
  };

  /// The frozen body with the session identity resolved for this send.
  static Map<String, dynamic> _withUser(
    Map<String, dynamic> frozen,
    User? user,
  ) => {
    ...frozen,
    'user': user?.toJson() ?? <String, dynamic>{},
  };

  static bool _sameIdentity(User? a, User? b) =>
      a?.uid == b?.uid && a?.ses == b?.ses && a?.custom == b?.custom;

  /// Whose the event is.
  ///
  /// While the app has not changed users, the server has the last word: it may
  /// have replaced the stored uid with one of its own, and sending the event
  /// for a user it no longer keeps would strand it. [identityChanged] says a
  /// resetUser or restoreUserId ran between the moment the event was raised
  /// and the moment its session resolved — then the resolved identity is
  /// somebody else's, and the event stays with the user it was raised for,
  /// taking over a session id only from that same person.
  static User? _eventOwner(User? known, User? resolved, {required bool identityChanged}) {
    if (!identityChanged || !_hasUserIdentity(known)) return resolved;
    final ses = resolved?.ses;
    if (known!.ses != null || ses == null) return known;
    if (resolved!.uid != known.uid || resolved.custom != known.custom) { return known; }
    return User(uid: known.uid, custom: known.custom, ses: ses, attributes: known.attributes);
  }

  Future<CampaignIdsResponse> visit({
    User? customUser,
    required PageContext pageContext,
    required Options options,
  }) async {
    final apiKey = GravitySDK.instance.apiKey;
    final section = GravitySDK.instance.section;
    final address = _api.baseUrl;
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(customUser),
      // Generation before the user snapshot: if a reset lands between the
      // two, the stale user must carry a stale generation so saveUser skips
      // it.
      _sessionManager.generation,
    );

    try {
      final user = await _resolveSessionUser(customUser, ownership);
      final context = await _mixPageContextAttributes(pageContext);
      final response = await _api.visit(user, context, options,
        apiKey: apiKey, section: section, address: address);

      await _finalizeSession(
        customUser,
        response.serverUser,
        ownership.completer,
        ownership.generation,
      );
      return response;
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo.visit',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'visit'},
        cause: error,
      );
      rethrow;
    }
  }

  Future<ContentResponse> getContentByCampaignId({
    required String campaignId,
    User? customUser,
    required PageContext pageContext,
    required Options options,
    required ContentSettings contentSetting,
    List<RtRule>? rules,
  }) async {
    // Generation before the user snapshot: if a reset lands between the two,
    // the stale user must carry a stale generation so saveUser skips it.
    final capturedGen = _sessionManager.generation;
    // No gate is taken here: the batcher this request is handed to waits for
    // the very same gate, so owning it would deadlock. A cold owner failing
    // meanwhile is still not this call's failure.
    final finalUser = await _ensureUser(customUser, toleratesForeignFailure: true);
    final finalPageContext = await _mixPageContextAttributes(pageContext);

    final requestData = {
      'campaignId': campaignId,
      'user': finalUser,
      'isSessionUser': customUser == null,
      'gen': capturedGen,
      'context': finalPageContext,
      'options': options,
      'contentSettings': contentSetting,
      'rules': ?rules,
    };

    final response = await _chooseBatcher.schedule(requestData);

    await _sessionManager.saveUser(customUser, response.serverUser, capturedGen);
    return requestedCampaignFirst(response, campaignId);
  }

  Future<ContentResponse> getContentBySelector({
    required String selector,
    User? customUser,
    required PageContext pageContext,
    required Options options,
    required ContentSettings contentSetting,
    List<RtRule>? rules,
  }) async {
    // Generation before the user snapshot: if a reset lands between the two,
    // the stale user must carry a stale generation so saveUser skips it.
    final capturedGen = _sessionManager.generation;
    // No gate is taken here: the batcher this request is handed to waits for
    // the very same gate, so owning it would deadlock. A cold owner failing
    // meanwhile is still not this call's failure.
    final finalUser = await _ensureUser(customUser, toleratesForeignFailure: true);
    final finalPageContext = await _mixPageContextAttributes(pageContext);

    final requestData = {
      'selector': selector,
      'user': finalUser,
      'isSessionUser': customUser == null,
      'gen': capturedGen,
      'context': finalPageContext,
      'options': options,
      'contentSettings': contentSetting,
      'rules': ?rules,
    };

    final response = await _chooseBatcher.schedule(requestData);

    await _sessionManager.saveUser(customUser, response.serverUser, capturedGen);
    return response;
  }

  Future<ContentResponse> getContentByGroup({
    required String group,
    User? customUser,
    required PageContext pageContext,
    required Options options,
    required ContentSettings contentSetting,
    List<RtRule>? rules,
  }) async {
    // This one goes to the network on its own, so it takes the session gate
    // like visit and event do: two calls right after a resetUser() would
    // otherwise each open a session and the device would end up with two.
    // The gate has to be taken before the first await, page context included.
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(customUser),
      // Generation before the user snapshot: if a reset lands between the
      // two, the stale user must carry a stale generation so saveUser skips
      // it.
      _sessionManager.generation,
    );

    try {
      final finalPageContext = await _mixPageContextAttributes(pageContext);
      final finalUser = await _resolveSessionUser(customUser, ownership);

      final response = await _api.chooseByGroup(
        group: group,
        user: finalUser,
        context: finalPageContext,
        options: options,
        contentSettings: contentSetting,
        rules: rules,
      );

      await _finalizeSession(customUser, response.serverUser, ownership.completer, ownership.generation);
      return response;
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo.getContentByGroup',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'choose'},
        cause: error,
      );
      rethrow;
    }
  }

  /// Stable across process restarts; user/session generations remain separate
  /// in the presentation gate. Hash the scope to avoid duplicating user IDs
  /// in storage; tracking URLs themselves retain the required server identity.
  static String impressionScope(String section, User? user) => _fingerprint(
    jsonEncode([
      section,
      user?.custom != null
          ? 'custom:${user!.custom}'
          : 'uid:${user?.uid ?? ''}',
    ]),
  );

  static String _fingerprint(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  bool hasPendingImpression(String scope, String campaignId) => outbox.snapshot.any(
    (entry) =>
        entry.isModalImpression &&
        entry.body?['scope'] == scope &&
        entry.body?['campaignId'] == campaignId &&
        entry.ageAt(Clock.now()) < InAppPresentationGate.pendingDeliveryProtection,
  );

  Future<bool> queueModalImpression({
    required List<String> urls,
    required String scope,
    required String campaignId,
    required User? user,
    required String section,
    required String apiKey,
    String? reservationToken,
    VoidCallback? onEnqueued,
  }) async {
    if (urls.isEmpty) return false;
    triggerEventUrlsObserver?.call(List.unmodifiable(urls));
    return outbox.deliverModal(
      OutboxEntry(
        id: const Uuid().v4(),
        kind: OutboxKind.engagement,
        createdAt: Clock.now().toUtc(),
        url: urls.first,
        body: {
          'modalImpression': true,
          'scope': scope,
          'campaignId': campaignId,
          'reservationToken': reservationToken,
          'apiKeyFingerprint': _fingerprint(apiKey),
          'urls': List<String>.of(urls),
        },
      ),
      onEnqueued: onEnqueued,
    );
  }

  Future<void> triggerEventUrls(
    List<String> urls, {
    void Function(String url)? onDelivered,
  }) async {
    triggerEventUrlsObserver?.call(List.unmodifiable(urls));

    for (final url in urls) {
      try {
        await _api.triggerEventUrl(url);
        onDelivered?.call(url);
      } catch (e, stackTrace) {
        ErrorReporter.instance.report(
          message: ErrorReporter.messageForError(e),
          level: 'warning',
          section: 'GravityRepo.triggerEventUrls',
          stacktrace: stackTrace.toString(),
          extra: {'url': url},
          tags: {'category': 'tracking'},
          cause: e,
        );
      }
    }
  }

  Future<PageContext> _mixPageContextAttributes(PageContext pageContext) async {
    final packageInfo = await PackageInfo.fromPlatform();
    final version = packageInfo.version;
    final buildNumber = packageInfo.buildNumber;

    final attributes = Map<String, Object>.from(pageContext.attributes);

    attributes['app_version'] = '$version+$buildNumber';
    attributes['sdk_version'] = packageVersion;
    attributes['app_platform'] = Platform.isIOS ? 'iOS' : Platform.operatingSystem;

    return pageContext.copyWith(attributes: attributes);
  }

  Completer<void>? _startSessionInitializationIfFirst(User? customUser) {
    final isFirstRequest = customUser == null && !_sessionManager.hasSession && !_sessionManager.isInitializing;
    if (isFirstRequest) {
      return _sessionManager.beginSessionInitialization();
    }
    return null;
  }

  /// Resolves the identity a request must carry while keeping exactly one
  /// owner of the session gate.
  ///
  /// [ownership] is updated in place — including when this throws — so the
  /// caller's catch and its _finalizeSession always act on the gate held at
  /// that moment and never on the one it started with.
  ///
  /// [keepsItsIdentity] is for a request already bound to the user it was
  /// raised for: once a reset or restore replaces that user, it goes out as
  /// them, so it lets go of the gate and takes no part in electing the owner
  /// of the new session — its answer will not be kept, and its failure is not
  /// the new session's.
  Future<User?> _resolveSessionUser(
    User? customUser,
    _SessionOwnership ownership, {
    bool keepsItsIdentity = false,
  }) async {
    var user = await _getUserForRequest(customUser, ownership.completer);
    if (customUser != null) return user;

    while (true) {
      if (ownership.generation != _sessionManager.generation) {
        // A reset or restore while we awaited leaves both snapshots stale.
        // The gate we hold covers a session nobody will open now: complete it
        // and drop ownership, or the election below is skipped and this
        // request goes out session-less beside the new owner.
        _releaseSessionOwnership(ownership);
        ownership.generation = _sessionManager.generation;
        if (keepsItsIdentity) return user;
        // The gated read is required — a direct Prefs read could race the
        // reset's queued uid removal — and safe: the stored gate is not ours.
        user = await _sessionManager.getUser(null, toleratesForeignFailure: true);
        continue;
      }
      if (ownership.completer == null && !_sessionManager.hasSession) {
        // The gate we parked behind may have been a reset's or restore's own,
        // which covers only the uid write: nobody owns the session request
        // once it lifts. Elect the owner again (see _adoptSessionOwnership).
        final adopted = await _adoptSessionOwnership();
        ownership.completer = adopted.completer;
        ownership.generation = adopted.generation;
        user = adopted.user;
        // The adoption reads storage after taking its generation, so a reset
        // inside that read is only visible from here.
        continue;
      }
      return user;
    }
  }

  void _releaseSessionOwnership(_SessionOwnership ownership) {
    final completer = ownership.completer;
    if (completer == null) return;
    ownership.completer = null;
    _sessionManager.completeSessionInitialization(completer);
  }

  /// Re-runs the owner election for an anonymous request that woke up
  /// without a session: it takes the gate itself when nobody holds it, or
  /// parks behind the holder and checks again, as _executeChooseBatch does.
  /// Without this, every request that waited out a reset or restore would go
  /// out without a session and each bring back its own.
  Future<({Completer<void>? completer, int generation, User? user})> _adoptSessionOwnership() async {
    while (!_sessionManager.hasSession) {
      if (!_sessionManager.isInitializing) {
        final completer = _sessionManager.beginSessionInitialization();
        final generation = _sessionManager.generation;
        try {
          final user = await _getUserForRequest(null, completer);
          return (completer: completer, generation: generation, user: user);
        } catch (error, stackTrace) {
          // The gate is ours from beginSessionInitialization on: a failed
          // snapshot must release it, or every anonymous request parks forever.
          _sessionManager.failSessionInitialization(completer, error, stackTrace);
          rethrow;
        }
      }
      try {
        await _sessionManager.getUser(null);
      } catch (_) {
        // The owner we parked behind failed: that is its own call's error to
        // report, not ours. Loop to park behind whoever takes over, or take
        // the gate ourselves when nobody does.
      }
    }
    final generation = _sessionManager.generation;
    return (
      completer: null,
      generation: generation,
      user: await _sessionManager.getUser(null, toleratesForeignFailure: true),
    );
  }

  Future<User?> _getUserForRequest(
    User? customUser,
    Completer<void>? sessionCompleter,
  ) async {
    if (sessionCompleter != null) {
      if (customUser != null) {
        return customUser;
      }

      return await _sessionManager.getUserAfterIdentityUpdates(readStoredUserId: storedUserIdReadOverride);
    } else {
      // Not the owner: a failure of the initialization we park behind belongs
      // to its own call. Surviving it is what lets us elect a new owner and
      // get a session of our own instead of failing along with it.
      return await _ensureUser(customUser, toleratesForeignFailure: true);
    }
  }

  Future<void> _finalizeSession(
    User? customUser,
    User? serverUser,
    Completer<void>? sessionCompleter,
    int capturedGeneration,
  ) async {
    await _sessionManager.saveUser(customUser, serverUser, capturedGeneration);

    if (sessionCompleter != null) {
      _sessionManager.completeSessionInitialization(sessionCompleter);
    }
  }

  void _handleSessionFailure(
    Completer<void>? sessionCompleter,
    Object error,
    StackTrace stackTrace,
  ) {
    if (sessionCompleter != null) {
      _sessionManager.failSessionInitialization(
        sessionCompleter,
        error,
        stackTrace,
      );
    }
  }

  Future<User?> _ensureUser(User? customUser, {bool toleratesForeignFailure = false}) async {
    if (customUser != null) {
      return customUser;
    }

    return await _sessionManager.getUser(null, toleratesForeignFailure: toleratesForeignFailure);
  }

  Future<List<ContentResponse>> _executeChooseBatch(
    List<Map<String, dynamic>> requests,
  ) async {
    if (requests.isEmpty) {
      return [];
    }

    final isSessionUser = requests.any((r) => r['isSessionUser'] == true);

    // Park behind any in-flight session initialization instead of racing it
    // with another anonymous call; re-check after every wake-up — a failed
    // owner may have been replaced.
    User? adoptedUser;
    if (isSessionUser) {
      while (_sessionManager.sessionId == null && _sessionManager.isInitializing) {
        try {
          await _sessionManager.getUser(null);
        } catch (_) {
          // Failed initializer: loop to park behind its successor, if any.
        }
      }
      adoptedUser = _sessionManager.getCachedUser();
    }

    // Each request's generation was captured with its user snapshot: a reset
    // inside the batch window must void the saves below. max() is safe — a
    // mixed-generation group implies an anonymous shared user, so what gets
    // adopted is a fresh identity, never a resurrected one. Computed before
    // the gate: a throw here must not leave the gate pending forever.
    final capturedGen = requests.map((r) => r['gen'] as int).reduce((a, b) => a > b ? a : b);
    // Only a cold session-user batch owns the gate: warm and custom-user
    // batches must not stall or poison unrelated waiters.
    final completer = isSessionUser && _sessionManager.sessionId == null
        ? _sessionManager.beginSessionInitialization()
        : null;

    try {
      // The response echoes only selector/campaignId per campaign, so equal
      // identifiers cannot be demuxed from one call: the k-th occurrence of
      // an identifier goes to wave k, each wave being its own HTTP call.
      final seen = <String, int>{};
      final waves = <List<int>>[];
      for (var i = 0; i < requests.length; i++) {
        final id = chooseTypedIdentifier(requests[i]);
        final wave = seen[id] ?? 0;
        seen[id] = wave + 1;
        if (wave == waves.length) {
          waves.add(<int>[]);
        }
        waves[wave].add(i);
      }

      final results = List<ContentResponse?>.filled(requests.length, null);

      Future<void> runWave(List<int> indices, {User? userOverride}) async {
        final waveRequests = <Map<String, dynamic>>[
          for (final i in indices)
            if (userOverride == null) requests[i] else {...requests[i], 'user': userOverride},
        ];
        final waveResponses = waveRequests.length == 1
            ? [await _executeSingleChoose(waveRequests.first)]
            : await _executeBatchedChoose(waveRequests);
        for (var k = 0; k < indices.length; k++) {
          results[indices[k]] = waveResponses[k];
        }
      }

      if (waves.length > 1 && isSessionUser && _sessionManager.sessionId == null) {
        // Cold start: run wave 0 alone and adopt its session, so the other
        // waves don't each open their own.
        await runWave(waves.first, userOverride: adoptedUser);
        await _sessionManager.saveUser(
          null,
          results[waves.first.first]!.serverUser,
          capturedGen,
        );
        if (completer != null) {
          // The session is usable now; don't hold parked waiters through the
          // remaining waves.
          _sessionManager.completeSessionInitialization(completer);
        }
        final sessionUser = _sessionManager.getCachedUser() ?? adoptedUser;
        await Future.wait([
          for (final indices in waves.skip(1)) runWave(indices, userOverride: sessionUser),
        ]);
      } else {
        await Future.wait([
          for (final indices in waves) runWave(indices, userOverride: adoptedUser),
        ]);
      }

      if (isSessionUser) {
        // Adopt before releasing the gate, or a woken waiter would still see
        // no session and fire another anonymous call.
        await _sessionManager.saveUser(null, results.first!.serverUser, capturedGen);
      }
      if (completer != null) {
        _sessionManager.completeSessionInitialization(completer);
      }
      return [for (final result in results) result!];
    } catch (error, stackTrace) {
      if (completer != null) {
        _sessionManager.failSessionInitialization(completer, error, stackTrace);
      }
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo._executeChooseBatch',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'choose'},
        cause: error,
      );
      rethrow;
    }
  }

  Future<ContentResponse> _executeSingleChoose(Map<String, dynamic> req) async {
    final user = req['user'] as User?;
    final context = req['context'] as PageContext;
    final options = req['options'] as Options;
    final contentSettings = req['contentSettings'] as ContentSettings;
    final rules = req['rules'] as List<RtRule>?;

    if (req.containsKey('selector')) {
      return await _api.chooseBySelector(
        selector: req['selector'] as String,
        user: user,
        context: context,
        options: options,
        contentSettings: contentSettings,
        rules: rules,
      );
    } else {
      return await _api.chooseByCampaignId(
        campaignId: req['campaignId'] as String,
        user: user,
        context: context,
        options: options,
        contentSettings: contentSettings,
        rules: rules,
      );
    }
  }

  Future<List<ContentResponse>> _executeBatchedChoose(
    List<Map<String, dynamic>> requests,
  ) async {
    final firstReq = requests.first;
    assert(
      requests.every((r) => chooseGroupKey(r) == chooseGroupKey(firstReq)),
      'Merged /choose requests must share one envelope (user, ctx, options)',
    );
    final user = firstReq['user'] as User?;
    final options = firstReq['options'] as Options;
    final context = firstReq['context'] as PageContext;

    final dataArray = requests.map((req) {
      final data = <String, dynamic>{
        'option': (req['contentSettings'] as ContentSettings).toJson(),
      };

      if (req.containsKey('selector')) {
        data['selector'] = req['selector'];
      } else {
        data['campaignId'] = req['campaignId'];
      }

      final rules = req['rules'] as List<RtRule>?;
      if (rules != null) {
        data['rules'] = rules.map((r) => r.toJson()).toList();
      }

      return data;
    }).toList();

    final batchResponse = await _api.chooseBatch(
      dataArray: dataArray,
      user: user,
      context: context,
      options: options,
    );

    final campaignsBySelector = <String, dynamic>{};
    // For campaignId demux, direct answers (no selector echoed) take
    // precedence; selector-echoed campaigns are only a fallback. Every
    // payload entry is indexed — the requested id is not necessarily first.
    final campaignsByCampaignId = <String, dynamic>{};
    final fallbackByCampaignId = <String, dynamic>{};

    for (final campaign in batchResponse.data) {
      if (campaign.selector != null) {
        campaignsBySelector.putIfAbsent(campaign.selector!, () => campaign);
        for (final variation in campaign.payload) {
          fallbackByCampaignId.putIfAbsent(
            variation.campaignId,
            () => campaign,
          );
        }
      } else {
        for (final variation in campaign.payload) {
          campaignsByCampaignId.putIfAbsent(
            variation.campaignId,
            () => campaign,
          );
        }
      }
    }

    final results = <ContentResponse>[];
    for (final req in requests) {
      final selector = req['selector'] as String?;
      final campaignId = req['campaignId'] as String?;

      final matchingCampaign = selector != null
          ? campaignsBySelector[selector]
          : campaignId != null
          ? campaignsByCampaignId[campaignId] ?? fallbackByCampaignId[campaignId]
          : null;

      if (matchingCampaign != null) {
        results.add(
          batchResponse.withData([matchingCampaign]),
        );
      } else {
        results.add(batchResponse.withData(const []));
      }
    }

    return results;
  }

  Future<GravityDataResponse<ContentResponse>> getContentBySelectorWithDetails({
    required String selector,
    User? customUser,
    required PageContext pageContext,
    required Options options,
    required ContentSettings contentSetting,
    List<RtRule>? rules,
  }) async {
    // Own network call, own session gate — see getContentByGroup.
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(customUser),
      // Generation before the user snapshot: if a reset lands between the
      // two, the stale user must carry a stale generation so saveUser skips
      // it.
      _sessionManager.generation,
    );

    try {
      final finalPageContext = await _mixPageContextAttributes(pageContext);
      final finalUser = await _resolveSessionUser(customUser, ownership);

      final (content, json) = await _api.chooseBySelectorWithDetails(
        selector: selector,
        user: finalUser,
        context: finalPageContext,
        options: options,
        contentSettings: contentSetting,
        rules: rules,
      );

      await _finalizeSession(customUser, content.serverUser, ownership.completer, ownership.generation);

      return GravityDataResponse(data: content, json: json);
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo.getContentBySelectorWithDetails',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'choose'},
        cause: error,
      );
      rethrow;
    }
  }

  Future<GravityDataResponse<ContentResponse>> getContentByCampaignIdWithDetails({
    required String campaignId,
    User? customUser,
    required PageContext pageContext,
    required Options options,
    required ContentSettings contentSetting,
    List<RtRule>? rules,
  }) async {
    // Own network call, own session gate — see getContentByGroup.
    final ownership = _SessionOwnership(
      _startSessionInitializationIfFirst(customUser),
      // Generation before the user snapshot: if a reset lands between the
      // two, the stale user must carry a stale generation so saveUser skips
      // it.
      _sessionManager.generation,
    );

    try {
      final finalPageContext = await _mixPageContextAttributes(pageContext);
      final finalUser = await _resolveSessionUser(customUser, ownership);

      final (content, json) = await _api.chooseByCampaignIdWithDetails(
        campaignId: campaignId,
        user: finalUser,
        context: finalPageContext,
        options: options,
        contentSettings: contentSetting,
        rules: rules,
      );

      await _finalizeSession(customUser, content.serverUser, ownership.completer, ownership.generation);

      return GravityDataResponse(data: requestedCampaignFirst(content, campaignId), json: json);
    } catch (error, stackTrace) {
      _handleSessionFailure(ownership.completer, error, stackTrace);
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: errorLevel(error),
        section: 'GravityRepo.getContentByCampaignIdWithDetails',
        stacktrace: stackTrace.toString(),
        tags: {'category': categorizeError(error), 'endpoint': 'choose'},
        cause: error,
      );
      rethrow;
    }
  }
}
