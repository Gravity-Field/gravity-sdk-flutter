import 'dart:async';
import 'package:flutter/foundation.dart' show internal;
import 'package:collection/collection.dart' show mergeSort;
import 'utils/in_app_presentation_gate.dart';
import 'utils/modal_impression.dart';
import 'utils/in_app_dismissal.dart';
import 'utils/in_app_route.dart';
import 'utils/content_renderability.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:gravity_sdk/src/models/internal/delivery_type.dart';
import 'package:gravity_sdk/src/models/internal/template_system_name.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/product_events_service.dart';

import 'data/api/content_ids_response.dart';
import 'data/api/content_response.dart';
import 'data/session/session_manager.dart';
import 'forms/form_session.dart';
import 'models/external/gravity_data_response.dart';
import 'models/external/log_level.dart';
import 'models/external/rt_rule.dart';
import 'models/actions/on_click.dart';
import 'models/external/campaign.dart';
import 'models/external/in_app_preparation.dart';
import 'models/external/content_engagement.dart';
import 'models/external/content_settings.dart';
import 'models/external/notification_permission_status.dart';
import 'models/external/offline_queue_settings.dart';
import 'models/external/options.dart';
import 'models/external/page_context.dart';
import 'models/external/product_engagement.dart';
import 'models/external/tracking_event.dart';
import 'models/external/trigger_event.dart';
import 'models/external/ui_settings.dart';
import 'models/external/user.dart';
import 'models/internal/campaign_content.dart';
import 'models/internal/item_card.dart';
import 'models/internal/slot.dart';
import 'models/internal/tooltip_config.dart';
import 'repos/gravity_repo.dart';
import 'settings/product_widget_builder.dart';
import 'ui/anchor/anchor_registry.dart';
import 'ui/delivery_methods/bottom_sheet/bottom_sheet_content.dart';
import 'ui/delivery_methods/full_screen/full_screen_content.dart';
import 'ui/delivery_methods/modal/modal_content.dart';
import 'utils/content_events_service.dart';
import 'data/error_reporting/error_helpers.dart';
import 'data/error_reporting/error_reporter.dart';
import 'utils/identity_version.dart';
import 'utils/logger.dart';
import 'utils/step_resolver.dart';
import 'utils/snackbar_duration.dart';
import 'utils/campaign_content_binding.dart';

typedef GravityEventCallback = void Function(TrackingEvent event);

/// Callback invoked with the campaign content GravityDataResponse.
/// Intended for use in headless mode.
typedef GravityContentCallback =
    void Function(GravityDataResponse<ContentResponse> response);

/// Decides which products of a loaded campaign are kept; false removes the product.
/// Called synchronously for every product while a response is parsed.
typedef ProductFilter = bool Function(Slot slot);

class GravitySDK {
  //init fields
  String apiKey = '';
  String section = '';
  ProductWidgetBuilder? productWidgetBuilder;
  GravityEventCallback? gravityEventCallback;
  GravityContentCallback? gravityContentCallback;
  ProductFilter? productFilter;
  UISettings? uiSettings;

  //other fields
  User? _user;
  final _presentationGate = InAppPresentationGate.instance;
  ContentSettings contentSettings = ContentSettings();
  Options options = Options();
  String? _proxyUrl;
  String? get proxyUrl => _proxyUrl;
  set proxyUrl(String? value) {
    if (value == _proxyUrl) return;
    _proxyUrl = value;
    // A new route may fix a refused configuration. Before initialize()
    // there is nothing to wake and the repo must stay unconstructed.
    if (apiKey.isNotEmpty) GravityRepo.instance.outbox.onConfigurationChanged();
  }

  bool isFetchContentOnTrack = true;

  /// Offline `/event` queue settings. Assigning invalid settings throws
  /// [ArgumentError] and keeps the previous value.
  OfflineQueueSettings get offlineQueue => _offlineQueue;
  set offlineQueue(OfflineQueueSettings value) {
    value.validate();
    _applyOfflineQueue(value);
  }

  OfflineQueueSettings _offlineQueue = const OfflineQueueSettings();

  /// Whether SDK error reports are sent to sdk-sentry. Defaults to true;
  /// may be set before initialize and survives repeated initialization.
  /// Local logs remain available when reporting is disabled.
  /// Disabling before reporting spends no rate-limit budget. An attempt
  /// admitted while enabled still counts toward 10/min if disabled while
  /// resolving identity; its type is released without sending the report.
  bool get errorReportingEnabled => ErrorReporter.enabled;
  set errorReportingEnabled(bool value) => ErrorReporter.enabled = value;

  /// How long a `/visit` or `/event` response stays worth acting on. Campaigns
  /// from responses that took longer are not resolved (the screen has most
  /// likely changed). Also bounds the transient retry of `/visit`, `/event`
  /// and `/choose`.
  Duration get staleContentTimeout => _staleContentTimeout;
  set staleContentTimeout(Duration value) {
    _staleContentTimeout = value.isNegative ? Duration.zero : value;
  }

  Duration _staleContentTimeout = const Duration(seconds: 10);

  NotificationPermissionStatus notificationPermissionStatus =
      NotificationPermissionStatus.unknown;
  bool _isPresentationLocked = false;
  void Function(bool locked)? _presentationLockListener;

  InAppPreparation? _inAppPreparation;
  bool Function()? _preparing;
  bool _preparingStep = false;

  GravitySDK._() {
    IdentityVersion.addListener(() => _preparing = null);
  }

  bool _isInApp(CampaignContent content) => const [
    DeliveryMethod.modal,
    DeliveryMethod.bottomSheet,
    DeliveryMethod.fullScreen,
    DeliveryMethod.snackBar,
    DeliveryMethod.tooltip,
  ].contains(content.deliveryMethod);

  Future<CampaignContent?> _prepareInApp(
    BuildContext context,
    CampaignContent content,
    Campaign campaign, {
    bool Function()? isCurrent,
    bool step = false,
    bool delayed = false,
    VoidCallback? onPresentationLocked,
    VoidCallback? onUnavailable,
    bool Function(CampaignContent)? isSuitable,
  }) async {
    final preparation = _inAppPreparation;
    if (preparation == null || !_isInApp(content)) return content;
    final tooltip = content.deliveryMethod == DeliveryMethod.tooltip && !step;
    // A delayed campaign meets other in-apps, the lock and the screen when its time comes.
    final takesSlot = !tooltip && !delayed;
    bool current() => context.mounted && isCurrent?.call() != false;
    bool locked() => !step && !delayed && _isPresentationLocked;
    bool occupied(CampaignContent candidate) =>
        !step &&
        !delayed &&
        candidate.deliveryMethod != DeliveryMethod.tooltip &&
        (ModalImpression.hasLivePresentation ||
            (candidate.deliveryMethod == DeliveryMethod.snackBar &&
                SnackBarContent.isShowing));
    // The step a user chose goes before a campaign still in preparation.
    if (!current() ||
        (takesSlot &&
            _preparing?.call() == true &&
            (!step || _preparingStep)) ||
        locked() ||
        occupied(content)) {
      if (current() && locked()) onPresentationLocked?.call();
      talker.info(
        'In-app preparation refused ${step ? "step" : "candidate"} ${content.contentId}',
      );
      return null;
    }
    final token = current;
    if (takesSlot) {
      _preparing = token;
      _preparingStep = step;
    }
    final identity = IdentityVersion.current;
    final invalidated = Completer<void>();
    void changed() {
      if (!invalidated.isCompleted) invalidated.complete();
    }

    IdentityVersion.addListener(changed);
    try {
      final result = await preparation.prepare(
        content,
        campaign,
        invalidated: invalidated.future,
      );
      final owned =
          current() &&
          identity == IdentityVersion.current &&
          (!takesSlot || identical(_preparing, token));
      final available =
          result != null &&
          _isInApp(result) &&
          isSuitable?.call(result) != false &&
          !(step && result.deliveryMethod == DeliveryMethod.tooltip) &&
          isContentRenderable(
            result,
            hasProductBuilder: productWidgetBuilder != null,
          );
      if (owned && result != null && locked()) onPresentationLocked?.call();
      if (owned && !available) onUnavailable?.call();
      if (!owned || !available || locked() || occupied(result)) {
        talker.info(
          'In-app preparation refused ${step ? "step" : "candidate"} ${content.contentId}',
        );
        return null;
      }
      return bindPreparedContent(result, content);
    } finally {
      IdentityVersion.removeListener(changed);
      if (identical(_preparing, token)) _preparing = null;
    }
  }

  Future<CampaignContent?> Function(CampaignContent, Campaign, CampaignId)?
  _candidatePreparation(
    BuildContext context,
    _PresentationTicket ticket,
    PresentationRequest request,
    PresentationReservation? Function() reservation,
    void Function(CampaignContent?) accept,
    Stopwatch preparationTime,
  ) {
    if (_inAppPreparation == null) return null;
    return (content, campaign, campaignId) async {
      final held = reservation();
      final delayed = campaignId.delayTime > 0;
      if (held != null) _presentationGate.hold(held);
      preparationTime.start();
      try {
        final prepared = await _prepareInApp(
          context,
          content,
          campaign,
          delayed: delayed,
          isSuitable: (prepared) => !_requiresPlacement(prepared, campaign),
          isCurrent: () =>
              (delayed || ticket.isSameScreen(context)) &&
              _presentationGate.isCurrent(request) &&
              held != null &&
              _presentationGate.owns(held),
        );
        accept(prepared);
        return prepared;
      } finally {
        preparationTime.stop();
      }
    };
  }

  static final GravitySDK instance = GravitySDK._();

  Future<void> initialize({
    required String apiKey,
    required String section,
    ProductWidgetBuilder? productWidgetBuilder,
    GravityEventCallback? gravityEventCallback,
    GravityContentCallback? gravityContentCallback,
    InAppPreparation? inAppPreparation,
    ProductFilter? productFilter,
    UISettings? uiSettings,
    LogLevel logLevel = LogLevel.info,
  }) async {
    offlineQueue.validate();
    final queueChanged =
        !_initializedOnce || apiKey != this.apiKey || section != this.section;
    _initializedOnce = true;
    this.apiKey = apiKey;
    this.section = section;
    this.productWidgetBuilder = productWidgetBuilder;
    this.gravityEventCallback = gravityEventCallback;
    this.gravityContentCallback = gravityContentCallback;
    _inAppPreparation = inAppPreparation;
    this.productFilter = productFilter;
    this.uiSettings = uiSettings;

    LoggerManager.instance.configure(logLevel);
    IdentityVersion.bump(reloadInline: queueChanged);

    final outbox = GravityRepo.instance.outbox;
    await outbox.start();
    // A new key or section may be what the server was waiting for, and
    // entries of a key that came back are due again. The same ones again
    // change nothing for the server: a pause it caused keeps its time and
    // step.
    if (queueChanged) {
      outbox.onConfigurationChanged();
    } else {
      outbox.poke();
    }
  }

  /// Whether [initialize] ran before in this process.
  bool _initializedOnce = false;

  void setOptions({
    Options? options,
    ContentSettings? contentSettings,
    String? proxyUrl,
    bool? isFetchContentOnTrack,
    OfflineQueueSettings? offlineQueue,
    bool? errorReportingEnabled,
    Duration? staleContentTimeout,
  }) {
    offlineQueue?.validate();
    if (errorReportingEnabled != null) {
      this.errorReportingEnabled = errorReportingEnabled;
    }
    if (options != null) {
      this.options = options;
    }
    if (contentSettings != null) {
      this.contentSettings = contentSettings;
    }
    if (isFetchContentOnTrack != null) {
      this.isFetchContentOnTrack = isFetchContentOnTrack;
    }
    if (offlineQueue != null) {
      // Already validated above, before any option changed.
      _applyOfflineQueue(offlineQueue);
    }
    if (staleContentTimeout != null) {
      this.staleContentTimeout = staleContentTimeout;
    }
    if (proxyUrl != null) {
      this.proxyUrl = proxyUrl;
    }
  }

  /// Stores validated [value] and wakes the queue when it was just enabled.
  void _applyOfflineQueue(OfflineQueueSettings value) {
    final wasEnabled = _offlineQueue.enabled;
    _offlineQueue = value;
    // Before initialize() there is nothing to wake: start() looks at the
    // disk anyway, and touching the repo this early would build Api
    // before the logger is configured.
    if (value.enabled && !wasEnabled && apiKey.isNotEmpty) {
      GravityRepo.instance.outbox.onSettingsChanged();
    }
  }

  /// Reports restored connectivity when the host has its own network monitor.
  /// No monitor or plugin is required. Coalesces repeated notifications and
  /// preserves queue pauses caused by server errors. Before initialize(), no-op.
  void notifyNetworkAvailable() {
    if (apiKey.isEmpty || section.isEmpty) return;
    GravityRepo.instance.outbox.notifyNetworkAvailable();
  }

  /// Forces queued delivery now, ending a pause after a network failure, a
  /// server error or a configuration error (401, 403, 404, 407, 3xx); the
  /// growing pause after repeated server errors keeps its step. A pause the
  /// server asked for with `Retry-After` is respected: no event is sent and
  /// the call completes at once. For network restoration use
  /// [notifyNetworkAvailable], which preserves server-error pauses.
  /// Completes when empty or blocked by a failure. Queued events go out at
  /// most 5 per second, so a full queue of 500 takes about 100 s. While the
  /// app is in the background the call sends at most one queued event and
  /// completes; the rest goes out once the app is back in the foreground.
  /// In an engine that does not own the queue (several FlutterEngines in one
  /// process), the call only wakes the engine that owns it.
  ///
  /// With [offlineQueue] disabled, only mandatory modal WRIMP is drained.
  /// A queued event without identity waits for the session initialisation that
  /// is already in flight, so the call can take as long as the network
  /// timeouts of that request allow.
  Future<void> flushQueue() {
    _checkIsInitialized();
    return GravityRepo.instance.outbox.flush();
  }

  /// Number of events of the current api key and section waiting in the
  /// offline queue. A modal WRIMP waiting for delivery is not counted: it is
  /// not part of what [clearQueue] drops.
  Future<int> get pendingDeliveries {
    _checkIsInitialized();
    return GravityRepo.instance.outbox.pendingCount;
  }

  /// Drops every event waiting in the offline queue, for good, whatever api
  /// key and section it was queued under. Meant for cases where the queued
  /// data must not stay on the device or must not be delivered later (a
  /// privacy-driven sign-out, a shared device, a switch of environment).
  /// [resetUser] does not do this: events that happened before a sign-out
  /// are still delivered for the user who raised them.
  ///
  /// A pause after a server error (408, 429, 5xx) or one the server asked
  /// for with `Retry-After` is not ended: an event raised after the call
  /// waits for it too. A pause after a network or configuration error is.
  ///
  /// Works while [offlineQueue] is disabled. Throws when storage refused to
  /// remove the events (they may still be on disk) and when called before
  /// [initialize]. A request already on the wire finishes on its own
  /// and is not re-queued; an event still waiting for its session is
  /// dropped without being sent.
  ///
  /// A modal WRIMP waiting for delivery stays, with its own retry: it keeps
  /// the campaign from being shown again until the server confirms the
  /// impression or 24 hours pass.
  Future<void> clearQueue() {
    _checkIsInitialized();
    return GravityRepo.instance.outbox.clear();
  }

  /// True when [startedAt] is older than [staleContentTimeout] (plus
  /// [extra], the campaign's own delay, when checking after it).
  bool _isStale(DateTime startedAt, {Duration extra = Duration.zero}) =>
      Clock.now().difference(startedAt) > staleContentTimeout + extra;

  /// The custom user every request carries, as set via [setUser].
  User? get user => _user;

  /// Replacing the user with a different one (another custom id or session)
  /// also drops the in-app content still loading for the previous one: it is
  /// not shown once it arrives.
  set user(User? value) {
    final previous = _user;
    _user = value;
    if (previous?.custom != value?.custom ||
        previous?.ses != value?.ses ||
        previous?.uid != value?.uid) {
      final userChanged = previous?.custom != value?.custom || previous?.uid != value?.uid;
      if (userChanged) {
        SessionManager.instance.endQueuedAnonymousOwnership();
      }
      // A new session of the same user keeps the loaded inline content.
      IdentityVersion.bump(reloadInline: userChanged);
    }
  }

  void setUser(String userId, String sessionId) {
    user = User(custom: userId, ses: sessionId);
  }

  /// Drops the session and the custom user, and removes the stored uid.
  /// Throws when the device refused to remove it: the session is gone from
  /// memory, but the uid may still be on disk and the app decides whether to
  /// ask again.
  Future<void> resetUser() async {
    user = null;
    // The anonymous session changes too, so this is a new user even when no
    // custom one was set.
    IdentityVersion.bump();
    await SessionManager.instance.resetSession();
  }

  /// The uid the server assigned to this device's anonymous session, or null
  /// before the first successful request. Waits for a session initialisation
  /// in flight. Always the server uid: a custom id passed to [setUser] is
  /// not returned here. Available before [initialize].
  Future<String?> getUserId() => SessionManager.instance.loadUserId();

  /// Called with the server uid when it becomes known to this process or
  /// changes: after the first successful request of a cold start, after
  /// [resetUser] (with null) and after [restoreUserId]. A server answer that
  /// echoes the current uid does not fire it. Pass null to remove the
  /// listener. Available before [initialize].
  void setUserIdListener(void Function(String? uid)? listener) {
    SessionManager.instance.onUserIdChanged = listener;
  }

  /// Restores the user the server previously assigned [uid] to (obtained
  /// earlier from [getUserId]), e.g. after a reinstall. Drops the current
  /// session and any custom user set via [setUser]; the next request carries
  /// [uid] and the server recognises that user again, with their history and
  /// segments (an unknown uid is ignored by the server, which then assigns a
  /// new one). Surrounding whitespace is trimmed before storing and sending.
  /// Throws [ArgumentError] for an empty or whitespace-only [uid] without
  /// changing identity, and a [StateError] (or the platform's own error, when
  /// the write threw) when the device refused to store [uid]: the session and
  /// the custom user are dropped by then, while the stored uid is left as it
  /// was, so the next request goes on with whatever uid the device already
  /// had — the previous one, or none at all. Available before [initialize].
  Future<void> restoreUserId(String uid) async {
    final restored = uid.trim();
    if (restored.isEmpty) {
      throw ArgumentError.value(
        uid,
        'uid',
        'must not be empty or whitespace-only',
      );
    }
    user = null;
    IdentityVersion.bump();
    await SessionManager.instance.restoreUserId(restored);
  }

  void setNotificationPermissionStatus(NotificationPermissionStatus status) {
    notificationPermissionStatus = status;
  }

  /// Whether in-app campaign presentation is currently locked.
  bool get isPresentationLocked => _isPresentationLocked;

  /// Temporarily prevents the SDK from auto-presenting in-app campaign
  /// content from [trackView], [triggerEvent] and [fetchAnchorContent]
  /// (including GravityAnchor), e.g. while the app is
  /// showing its own dialog, onboarding or paywall.
  ///
  /// While locked, trackView/triggerEvent content is loaded but not shown.
  /// Anchor /choose requests wait until unlock and at least 50% visibility.
  /// Modal WRIMP and
  /// its frequency cap are recorded only if window content actually appears. Already
  /// presented content is not dismissed, and the other presentation paths are
  /// not gated: step navigation of open content and the noShow/getContentBy* APIs.
  ///
  /// The lock is in-memory only and resets on process restart; persist and
  /// restore it in the app if it must survive restarts. Safe to call
  /// repeatedly.
  void lockPresentation() {
    _isPresentationLocked = true;
    _logPresentationLock(
      'Presentation lock called, presentation is now locked',
    );
    _presentationLockListener?.call(true);
  }

  /// Allows in-app campaign presentation again for subsequent [trackView] and
  /// [triggerEvent] calls. Their skipped content is not replayed. A pending
  /// anchor requests once when it is still registered and at least 50% visible.
  /// Safe to call repeatedly.
  void unlockPresentation() {
    _isPresentationLocked = false;
    _logPresentationLock(
      'Presentation unlock called, presentation is now unlocked',
    );
    _presentationLockListener?.call(false);
    if (!_isPresentationLocked) {
      AnchorRegistry.instance.resumeDeferredRequests();
    }
  }

  /// Sets a listener invoked with the new lock state on every
  /// [lockPresentation] and [unlockPresentation] call. Pass `null` to remove
  /// the current listener.
  void setPresentationLockListener(void Function(bool locked)? listener) {
    _presentationLockListener = listener;
  }

  // Lock/unlock are allowed before initialize(), where the logger is not
  // configured yet and accessing it would throw.
  void _logPresentationLock(String message) {
    if (LoggerManager.instance.isInitialized) {
      talker.info(message);
    }
  }

  // The skip log line is a cross-SDK contract: it must stay identical to the
  // iOS/Android SDKs and between trackView and triggerEvent.
  bool _skipIfPresentationLocked(String campaignId) {
    if (!_isPresentationLocked) return false;
    logPresentationLockSkip(campaignId);
    return true;
  }

  // Like the lock, the skip is silent for the app: one log line, no error
  // report — nothing went wrong, the moment has passed.
  bool _skipIfNoLongerRelevant(
    _PresentationTicket ticket,
    BuildContext context,
    String campaignId,
  ) {
    final reason = ticket.staleReason(context);
    if (reason == null) return false;
    if (LoggerManager.instance.isInitialized) {
      talker.info('Content for campaign $campaignId is not shown: $reason');
    }
    return true;
  }

  Future<void> trackView({
    required BuildContext context,
    required PageContext pageContext,
  }) async {
    _checkIsInitialized();
    PresentationReservation? reservation;
    var handedOff = false;
    CampaignContent? preparedRoot;
    final preparationTime = Stopwatch();
    final request = _presentationGate.beginRequest(
      pageContext.location,
      IdentityVersion.current,
      newScreen: true,
    );
    try {
      final startedAt = Clock.now();
      // Before the first await: what the user sees now is what the content
      // is being loaded for.
      final ticket = _PresentationTicket.take(context);
      final response = await GravityRepo.instance.visit(
        customUser: user,
        pageContext: pageContext,
        options: options,
      );

      if (response.campaigns.isEmpty ||
          !context.mounted ||
          _isStale(startedAt)) {
        return;
      }

      final resolved = await _resolveHighestPriority<ContentResponse>(
        campaigns: response.campaigns,
        pageContext: pageContext,
        fetchContent: (id, ctx) async {
          if (reservation != null) _presentationGate.cancel(reservation!);
          await GravityRepo.instance.outbox.load();
          final scope = GravityRepo.impressionScope(
            section,
            user ??
                SessionManager.instance.getCachedUser() ??
                SessionManager.instance.observedUser,
          );
          reservation = _presentationGate.reserve(
            scope,
            id,
            request,
            deliveryPending: GravityRepo.instance.hasPendingImpression(
              scope,
              id,
            ),
          );
          if (reservation == null) {
            return ContentResponse(user: user ?? const User());
          }
          return _getContentByCampaignId(
            campaignId: id, pageContext: ctx, requireRootForLoad: true,
          );
        },
        extractCampaigns: (result) => result.data,
        section: 'GravitySDK.trackView',
        requireRenderableElements: true,
        prepareCandidate: _candidatePreparation(
          context,
          ticket,
          request,
          () => reservation,
          (content) => preparedRoot = content,
          preparationTime,
        ),
        isCurrent: () => ticket.isSameUser,
        canContinueFromEmpty: () =>
            context.mounted &&
            ticket.isSameScreen(context) &&
            _presentationGate.isCurrent(request),
      );
      if (resolved == null) return;

      final (result, campaignIdObj) = resolved;

      if (campaignIdObj.delayTime > 0) {
        await Future.delayed(Duration(milliseconds: campaignIdObj.delayTime));
      }

      if (!context.mounted ||
          _isStale(
            startedAt,
            extra:
                Duration(milliseconds: campaignIdObj.delayTime) +
                preparationTime.elapsed,
          )) {
        return;
      }

      if (reservation == null || !_presentationGate.owns(reservation!)) return;
      if (_skipIfNoLongerRelevant(ticket, context, campaignIdObj.campaignId)) {
        return;
      }

      if (_skipIfPresentationLocked(campaignIdObj.campaignId)) return;

      final campaign = result.data.first;
      final root =
          preparedRoot ??
          resolveRootContent(
            campaign.payload.firstOrNull?.contents ?? const [],
          );
      if (root == null) return;
      final emptyOnPurpose =
          isEmptyOnPurpose(root, campaign) &&
          campaign.payload.first.campaignId == campaignIdObj.campaignId;
      final tracksAppearance =
          emptyOnPurpose ||
          root.deliveryMethod == DeliveryMethod.modal ||
          root.deliveryMethod == DeliveryMethod.bottomSheet ||
          root.deliveryMethod == DeliveryMethod.fullScreen ||
          root.deliveryMethod == DeliveryMethod.snackBar ||
          root.deliveryMethod == DeliveryMethod.tooltip;
      final impression = tracksAppearance
          ? ContentEventsService.instance.createModalImpression(
              content: root,
              campaign: campaign,
              reservation: reservation,
              isValid: () =>
                  ticket.isSameUser && _presentationGate.owns(reservation!),
              notifiesApp: !emptyOnPurpose,
            )
          : null;
      handedOff = tracksAppearance;
      _showBackendContent(
        context,
        root,
        campaign,
        selector: campaign.selector,
        anchorOwner: campaign.selector == null ? null : AnchorRegistry.instance.requestOwner(campaign.selector!, context),
        pageContext: pageContext,
        impression: impression,
        emptyOnPurpose: emptyOnPurpose,
      );
    } catch (e, stackTrace) {
      _reportError(e, stackTrace, section: 'GravitySDK.trackView');
    } finally {
      if (!handedOff && reservation != null) {
        _presentationGate.cancel(reservation!);
      }
    }
  }

  void _deferAnchorRequest(
    BuildContext context,
    String selector,
    PageContext? pageContext,
    AnchorData? owner,
  ) {
    if (owner == null) return;
    AnchorRegistry.instance.deferRequest(selector, owner, () {
      if (context.mounted) {
        fetchAnchorContent(
          context: context,
          selector: selector,
          pageContext: pageContext,
        );
      }
    });
  }

  Future<void> fetchAnchorContent({
    required BuildContext context,
    required String selector,
    PageContext? pageContext,
  }) async {
    _checkIsInitialized();
    final anchorOwner = AnchorRegistry.instance.requestOwner(selector, context);
    if (_isPresentationLocked) {
      _deferAnchorRequest(context, selector, pageContext, anchorOwner);
      return;
    }
    final requestIdentity = IdentityVersion.current;
    anchorOwner?.requestedIdentity = requestIdentity;
    if (anchorOwner != null) {
      AnchorRegistry.instance.noteRequest(
        selector,
        anchorOwner,
        IdentityVersion.current,
      );
    }
    final screenContext = ModalRoute.of(context)?.subtreeContext;
    final ticket = _PresentationTicket.take(context);
    final request = _presentationGate.currentRequest(IdentityVersion.current);
    PresentationReservation? reservation;
    var handedOff = false;
    try {
      final effectivePageContext =
          pageContext ??
          PageContext(type: ContextType.other, data: [], location: '');

      final response = await GravityRepo.instance.getContentBySelector(
        selector: selector,
        customUser: user,
        pageContext: effectivePageContext,
        options: options,
        contentSetting: contentSettings,
      );

      BuildContext? currentContext() => context.mounted
          ? context
          : AnchorRegistry.instance
                    .bindingOwner(selector, anchorOwner, requestIdentity)
                    ?.key
                    .currentContext ??
                (screenContext?.mounted == true ? screenContext : null);
      var deliveryContext = currentContext();
      if (deliveryContext == null || !deliveryContext.mounted) return;
      if (!context.mounted && !ticket._topsUnchanged(deliveryContext)) return;

      // Unlike trackView and triggerEvent, which the app calls again on its
      // next screen or event, an anchor asks once for as long as it stays
      // mounted: if only the user changed, ask again for the new one, or
      // their tooltip would never come.
      if (_shouldAskAgainForNewUser(ticket, deliveryContext)) {
        return await fetchAnchorContent(
          context: deliveryContext,
          selector: selector,
          pageContext: pageContext,
        );
      }

      final campaign = response.data.firstOrNull;
      if (campaign == null) return;
      var content = resolveRootContent(
        campaign.payload.firstOrNull?.contents ?? const [],
      );
      if (content == null) return;
      if ((_inAppPreparation == null || !_isInApp(content)) &&
          !isContentRenderable(
            content,
            hasProductBuilder: productWidgetBuilder != null,
          )) {
        return;
      }
      final tooltipResponse = content.deliveryMethod == DeliveryMethod.tooltip;
      if ((!ticket.isSameUser || !tooltipResponse) &&
          _skipIfNoLongerRelevant(
            ticket,
            deliveryContext,
            campaign.payload.firstOrNull?.campaignId ?? selector,
          )) {
        return;
      }
      if (_skipIfPresentationLocked(
            campaign.payload.firstOrNull?.campaignId ?? selector,
      )) {
        _deferAnchorRequest(
          deliveryContext,
          selector,
          pageContext,
          anchorOwner,
        );
        return;
      }

      final tracksAppearance =
          content.deliveryMethod == DeliveryMethod.modal ||
          content.deliveryMethod == DeliveryMethod.bottomSheet ||
          content.deliveryMethod == DeliveryMethod.fullScreen ||
          content.deliveryMethod == DeliveryMethod.snackBar ||
          content.deliveryMethod == DeliveryMethod.tooltip;
      ModalImpression? impression;
      if (tracksAppearance) {
        await GravityRepo.instance.outbox.load();
        if (!deliveryContext.mounted ||
            !ticket.isSameUser ||
            (!tooltipResponse && !ticket.isSameScreen(deliveryContext))) {
          return;
        }
        if (_skipIfPresentationLocked(
            campaign.payload.firstOrNull?.campaignId ?? selector,
        )) {
          _deferAnchorRequest(
            deliveryContext,
            selector,
            pageContext,
            anchorOwner,
          );
          return;
        }
        final scope = GravityRepo.impressionScope(
          section,
          user ??
              SessionManager.instance.getCachedUser() ??
              SessionManager.instance.observedUser ?? response.user,
        );
        final id = campaign.payload.first.campaignId;
        reservation = _presentationGate.reserve(
          scope,
          id,
          request,
          deliveryPending: GravityRepo.instance.hasPendingImpression(scope, id),
        );
        if (reservation == null) return;
        if (_inAppPreparation != null) {
          for (final variation in campaign.payload) {
            for (final loaded in variation.contents) {
              ContentEventsService.instance.sendContentLoaded(
                content: loaded,
                campaign: campaign,
              );
            }
          }
          _presentationGate.hold(reservation);
          final requestContext = deliveryContext;
          content = await _prepareInApp(
            tooltipResponse && screenContext?.mounted == true ? screenContext! : requestContext,
            content,
            campaign,
            onPresentationLocked: () => _deferAnchorRequest(requestContext, selector, pageContext, anchorOwner),
            isCurrent: () =>
                ticket.isSameUser &&
                _presentationGate.owns(reservation!) &&
                (tooltipResponse || ticket.isSameScreen(requestContext)),
          );
          deliveryContext = currentContext();
          if (content == null || deliveryContext == null || !deliveryContext.mounted) return;
          if (content.deliveryMethod != DeliveryMethod.tooltip && !ticket.isSameScreen(deliveryContext)) return;
        }
        impression = ContentEventsService.instance.createModalImpression(
          content: content,
          campaign: campaign,
          reservation: reservation,
          isValid: () =>
                  ticket.isSameUser && _presentationGate.owns(reservation!),
        );
        handedOff = true;
      }
      if (!deliveryContext.mounted) return;
      _showBackendContent(
        deliveryContext,
        content,
        campaign,
        selector: selector,
        anchorOwner: anchorOwner,
        pageContext: effectivePageContext,
        impression: impression,
        isAnchorRequest: true,
      );
    } catch (e, stackTrace) {
      // The request was made for a user who is gone by now; its failure says
      // nothing about the content of the current one.
      if (context.mounted && _shouldAskAgainForNewUser(ticket, context)) {
        return fetchAnchorContent(
          context: context,
          selector: selector,
          pageContext: pageContext,
        );
      }
      _reportError(e, stackTrace, section: 'GravitySDK.fetchAnchorContent');
    } finally {
      if (anchorOwner != null) {
        AnchorRegistry.instance.abandonRequest(
          selector,
          anchorOwner,
          requestIdentity,
        );
      }
      if (!handedOff && reservation != null) {
        _presentationGate.cancel(reservation);
      }
    }
  }

  bool _shouldAskAgainForNewUser(
    _PresentationTicket ticket,
    BuildContext context,
  ) => context.mounted && !ticket.isSameUser && ticket.isSameScreen(context);

  Future<void> triggerEvent({
    required BuildContext context,
    required List<TriggerEvent> events,
    required PageContext pageContext,
  }) async {
    _checkIsInitialized();
    PresentationReservation? reservation;
    var handedOff = false;
    CampaignContent? preparedRoot;
    final preparationTime = Stopwatch();
    final request = _presentationGate.beginRequest(
      pageContext.location,
      IdentityVersion.current,
      newScreen: false,
    );
    try {
      final startedAt = Clock.now();
      // Before the first await: what the user sees now is what the content
      // is being loaded for.
      final ticket = _PresentationTicket.take(context);
      final response = await GravityRepo.instance.event(
        events: events,
        customUser: user,
        pageContext: pageContext,
        options: options,
      );

      if (response.campaigns.isEmpty ||
          !context.mounted ||
          _isStale(startedAt)) {
        return;
      }

      final resolved = await _resolveHighestPriority<ContentResponse>(
        campaigns: response.campaigns,
        pageContext: pageContext,
        fetchContent: (id, ctx) async {
          if (reservation != null) _presentationGate.cancel(reservation!);
          await GravityRepo.instance.outbox.load();
          final scope = GravityRepo.impressionScope(
            section,
            user ??
                SessionManager.instance.getCachedUser() ??
                SessionManager.instance.observedUser,
          );
          reservation = _presentationGate.reserve(
            scope,
            id,
            request,
            deliveryPending: GravityRepo.instance.hasPendingImpression(
              scope,
              id,
            ),
          );
          if (reservation == null) {
            return ContentResponse(user: user ?? const User());
          }
          return _getContentByCampaignId(
            campaignId: id, pageContext: ctx, requireRootForLoad: true,
          );
        },
        extractCampaigns: (result) => result.data,
        section: 'GravitySDK.triggerEvent',
        requireRenderableElements: true,
        prepareCandidate: _candidatePreparation(
          context,
          ticket,
          request,
          () => reservation,
          (content) => preparedRoot = content,
          preparationTime,
        ),
        isCurrent: () => ticket.isSameUser,
        canContinueFromEmpty: () =>
            context.mounted &&
            ticket.isSameScreen(context) &&
            _presentationGate.isCurrent(request),
      );
      if (resolved == null) return;

      final (result, campaignIdObj) = resolved;

      if (campaignIdObj.delayTime > 0) {
        await Future.delayed(Duration(milliseconds: campaignIdObj.delayTime));
      }

      if (!context.mounted ||
          _isStale(
            startedAt,
            extra:
                Duration(milliseconds: campaignIdObj.delayTime) +
                preparationTime.elapsed,
          )) {
        return;
      }

      if (reservation == null || !_presentationGate.owns(reservation!)) return;
      if (_skipIfNoLongerRelevant(ticket, context, campaignIdObj.campaignId)) {
        return;
      }

      if (_skipIfPresentationLocked(campaignIdObj.campaignId)) return;

      final campaign = result.data.first;
      final root =
          preparedRoot ??
          resolveRootContent(
            campaign.payload.firstOrNull?.contents ?? const [],
          );
      if (root == null) return;
      final emptyOnPurpose =
          isEmptyOnPurpose(root, campaign) &&
          campaign.payload.first.campaignId == campaignIdObj.campaignId;
      final tracksAppearance =
          emptyOnPurpose ||
          root.deliveryMethod == DeliveryMethod.modal ||
          root.deliveryMethod == DeliveryMethod.bottomSheet ||
          root.deliveryMethod == DeliveryMethod.fullScreen ||
          root.deliveryMethod == DeliveryMethod.snackBar ||
          root.deliveryMethod == DeliveryMethod.tooltip;
      final impression = tracksAppearance
          ? ContentEventsService.instance.createModalImpression(
              content: root,
              campaign: campaign,
              reservation: reservation,
              isValid: () =>
                  ticket.isSameUser && _presentationGate.owns(reservation!),
              notifiesApp: !emptyOnPurpose,
            )
          : null;
      handedOff = tracksAppearance;
      _showBackendContent(
        context,
        root,
        campaign,
        selector: campaign.selector,
        anchorOwner: campaign.selector == null ? null : AnchorRegistry.instance.requestOwner(campaign.selector!, context),
        pageContext: pageContext,
        impression: impression,
        emptyOnPurpose: emptyOnPurpose,
      );
    } catch (e, stackTrace) {
      _reportError(e, stackTrace, section: 'GravitySDK.triggerEvent');
    } finally {
      if (!handedOff && reservation != null) {
        _presentationGate.cancel(reservation!);
      }
    }
  }

  void sendContentEngagement(ContentEngagement engagement) {
    _checkIsInitialized();
    switch (engagement) {
      case ContentImpressionEngagement():
        ContentEventsService.instance.sendContentImpression(
          content: engagement.content,
          campaign: engagement.campaign,
          callbackTrackingEvent: false,
        );
      case ContentVisibleImpressionEngagement():
        ContentEventsService.instance.sendContentVisibleImpression(
          content: engagement.content,
          campaign: engagement.campaign,
          callbackTrackingEvent: false,
        );
      case ContentClickEngagement():
        ContentEventsService.instance.sendContentClick(
          content: engagement.content,
          campaign: engagement.campaign,
        );
      case ContentCloseEngagement():
        ContentEventsService.instance.sendContentClosed(
          content: engagement.content,
          campaign: engagement.campaign,
          callbackTrackingEvent: false,
        );
    }
  }

  Future<void> triggerTrackingUrl(String url) async {
    _checkIsInitialized();
    await GravityRepo.instance.triggerEventUrls([url]);
  }

  void sendProductEngagement(ProductEngagement engagement) {
    _checkIsInitialized();

    switch (engagement) {
      case ProductClickEngagement():
        ProductEventsService.instance.sendProductClick(
          slot: engagement.slot,
          content: engagement.content,
          campaign: engagement.campaign,
          callbackTrackingEvent: false,
        );

      case ProductVisibleImpressionEngagement():
        ProductEventsService.instance.sendProductVisibleImpression(
          slot: engagement.slot,
          content: engagement.content,
          campaign: engagement.campaign,
          callbackTrackingEvent: false,
        );
    }
  }

  /// Fetches content by selector.
  ///
  /// If the user identity changes or [initialize] is called again while
  /// loading, returns an empty response without sending content-loaded
  /// notifications. Request errors still throw.
  Future<ContentResponse> getContentBySelector({
    required String selector,
    required PageContext pageContext,
    List<RtRule>? rules,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;

    final content = await GravityRepo.instance.getContentBySelector(
      selector: selector,
      customUser: user,
      pageContext: pageContext,
      options: options,
      contentSetting: contentSettings,
      rules: rules,
    );

    if (identityVersion != IdentityVersion.current) {
      return ContentResponse(user: const User());
    }

    for (final campaign in content.data) {
      for (final payload in campaign.payload) {
        for (final content in payload.contents) {
          ContentEventsService.instance.sendContentLoaded(
            content: content,
            campaign: campaign,
          );
        }
      }
    }

    return content;
  }

  /// Fetches content by campaign ID.
  ///
  /// If the user identity changes or [initialize] is called again while
  /// loading, returns an empty response without sending content-loaded
  /// notifications. Request errors still throw.
  Future<ContentResponse> getContentByCampaignId({
    required String campaignId,
    required PageContext pageContext,
    List<RtRule>? rules,
  }) => _getContentByCampaignId(
    campaignId: campaignId, pageContext: pageContext, rules: rules,
  );

  Future<ContentResponse> _getContentByCampaignId({
    required String campaignId,
    required PageContext pageContext,
    List<RtRule>? rules,
    bool requireRootForLoad = false,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;

    final content = await GravityRepo.instance.getContentByCampaignId(
      campaignId: campaignId,
      customUser: user,
      pageContext: pageContext,
      options: options,
      contentSetting: contentSettings,
      rules: rules,
    );

    if (identityVersion != IdentityVersion.current) {
      return ContentResponse(user: const User());
    }

    // Automatic selection skips the entire candidate when its selected
    // variation has no root. Manual and headless loads keep their own policy.
    if (requireRootForLoad) {
      final campaign = content.data.firstOrNull;
      final root = resolveRootContent(
        campaign?.payload.firstOrNull?.contents ?? const [],
      );
      if (root == null || _requiresPlacement(root, campaign!)) return content;
    }

    final hasRequestedVariation = content.data.any(
      (campaign) =>
          campaign.payload.any((payload) => payload.campaignId == campaignId),
    );
    for (final campaign in content.data) {
      for (final payload in campaign.payload) {
        if (hasRequestedVariation && payload.campaignId != campaignId) continue;
        for (final content in payload.contents) {
          ContentEventsService.instance.sendContentLoaded(
            content: content,
            campaign: campaign,
          );
        }
      }
    }

    return content;
  }

  /// Fetches content by group.
  ///
  /// If the user identity changes or [initialize] is called again while
  /// loading, returns an empty response without sending content-loaded
  /// notifications. Request errors still throw.
  Future<ContentResponse> getContentByGroup({
    required String group,
    required PageContext pageContext,
    List<RtRule>? rules,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;

    final content = await GravityRepo.instance.getContentByGroup(
      group: group,
      customUser: user,
      pageContext: pageContext,
      options: options,
      contentSetting: contentSettings,
      rules: rules,
    );

    if (identityVersion != IdentityVersion.current) {
      return ContentResponse(user: const User());
    }

    for (final campaign in content.data) {
      for (final payload in campaign.payload) {
        for (final content in payload.contents) {
          ContentEventsService.instance.sendContentLoaded(
            content: content,
            campaign: campaign,
          );
        }
      }
    }

    return content;
  }

  /// Fetches content by selector and returns the model and raw JSON.
  ///
  /// If the user identity changes or [initialize] is called again while
  /// loading, returns an empty model and JSON without content-loaded
  /// notifications or [gravityContentCallback].
  /// Request errors still throw.
  Future<GravityDataResponse<ContentResponse>> getContentBySelectorWithDetails({
    required String selector,
    required PageContext pageContext,
    List<RtRule>? rules,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;

    final response = await GravityRepo.instance.getContentBySelectorWithDetails(
      selector: selector,
      customUser: user,
      pageContext: pageContext,
      options: options,
      contentSetting: contentSettings,
      rules: rules,
    );

    if (identityVersion != IdentityVersion.current) {
      return GravityDataResponse(
        data: ContentResponse(user: const User()),
        json: <String, dynamic>{
          'user': <String, dynamic>{},
          'data': <dynamic>[],
        },
      );
    }

    for (final campaign in response.data.data) {
      for (final payload in campaign.payload) {
        for (final content in payload.contents) {
          ContentEventsService.instance.sendContentLoaded(
            content: content,
            campaign: campaign,
          );
        }
      }
    }

    gravityContentCallback?.call(response);

    return response;
  }

  /// Fetches content by campaign ID and returns the model and raw JSON.
  ///
  /// If the user identity changes or [initialize] is called again while
  /// loading, returns an empty model and JSON without content-loaded
  /// notifications or [gravityContentCallback].
  /// Request errors still throw.
  Future<GravityDataResponse<ContentResponse>>
  getContentByCampaignIdWithDetails({
    required String campaignId,
    required PageContext pageContext,
    List<RtRule>? rules,
  }) => _getContentByCampaignIdWithDetails(
    campaignId: campaignId, pageContext: pageContext, rules: rules,
  );

  Future<GravityDataResponse<ContentResponse>>
  _getContentByCampaignIdWithDetails({
    required String campaignId,
    required PageContext pageContext,
    List<RtRule>? rules,
    bool notifyContentLoaded = true,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;

    final response = await GravityRepo.instance
        .getContentByCampaignIdWithDetails(
          campaignId: campaignId,
          customUser: user,
          pageContext: pageContext,
          options: options,
          contentSetting: contentSettings,
          rules: rules,
        );

    if (identityVersion != IdentityVersion.current) {
      return GravityDataResponse(
        data: ContentResponse(user: const User()),
        json: <String, dynamic>{
          'user': <String, dynamic>{},
          'data': <dynamic>[],
        },
      );
    }

    if (notifyContentLoaded) _notifyContentLoadedWithDetails(response, campaignId: campaignId);
    return response;
  }

  void _notifyContentLoadedWithDetails(
    GravityDataResponse<ContentResponse> response, {
    String? campaignId,
  }) {
    final hasRequestedVariation =
        campaignId != null &&
        response.data.data.any(
          (campaign) => campaign.payload.any(
            (payload) => payload.campaignId == campaignId,
          ),
        );
    for (final campaign in response.data.data) {
      for (final payload in campaign.payload) {
        if (hasRequestedVariation && payload.campaignId != campaignId) continue;
        for (final content in payload.contents) {
          ContentEventsService.instance.sendContentLoaded(
            content: content,
            campaign: campaign,
          );
        }
      }
    }

    gravityContentCallback?.call(response);
  }

  /// Tracks a screen view and, if a campaign is triggered,
  /// fetches and returns its content as raw JSON.
  ///
  /// Returns GravityDataResponse or `null` if no campaign was triggered or
  /// the user identity changed or [initialize] was called again while
  /// tracking or loading content. Obsolete results do not send content-loaded
  /// notifications or invoke the callback.
  /// Turning [isFetchContentOnTrack] off before or during loading also returns
  /// `null` without content-loaded notifications or invoking the callback.
  /// Also invokes [gravityContentCallback] on success with the same response.
  ///
  /// Returns as soon as the content is loaded and does not wait for the
  /// campaign delay. [GravityDataResponse.delayTime] carries the chosen
  /// campaign's delay in milliseconds (`0` if none); the app is responsible
  /// for waiting it before showing the content.
  Future<GravityDataResponse<ContentResponse>?> trackViewNoShow({
    required PageContext pageContext,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;
    try {
      final startedAt = Clock.now();
      final response = await GravityRepo.instance.visit(
        customUser: user,
        pageContext: pageContext,
        options: options,
      );

      if (identityVersion != IdentityVersion.current ||
          response.campaigns.isEmpty ||
          !isFetchContentOnTrack ||
          _isStale(startedAt)) {
        return null;
      }

      return await _resolveHighestPriorityNoShow(
        campaigns: response.campaigns,
        pageContext: pageContext,
        identityVersion: identityVersion,
        startedAt: startedAt,
      );
    } catch (e, stackTrace) {
      _reportError(e, stackTrace, section: 'GravitySDK.trackViewNoShow');
      return null;
    }
  }

  /// Sends an event and, if a campaign is triggered,
  /// fetches and returns its content as raw JSON.
  ///
  /// Returns GravityDataResponse or `null` if no campaign was triggered or
  /// the user identity changed or [initialize] was called again while
  /// tracking or loading content. Obsolete results do not send content-loaded
  /// notifications or invoke the callback.
  /// Turning [isFetchContentOnTrack] off before or during loading also returns
  /// `null` without content-loaded notifications or invoking the callback.
  /// Also invokes [gravityContentCallback] on success with the same response.
  ///
  /// Returns as soon as the content is loaded and does not wait for the
  /// campaign delay. [GravityDataResponse.delayTime] carries the chosen
  /// campaign's delay in milliseconds (`0` if none); the app is responsible
  /// for waiting it before showing the content.
  Future<GravityDataResponse<ContentResponse>?> triggerEventNoShow({
    required List<TriggerEvent> events,
    required PageContext pageContext,
  }) async {
    _checkIsInitialized();
    final identityVersion = IdentityVersion.current;
    try {
      final startedAt = Clock.now();
      final response = await GravityRepo.instance.event(
        events: events,
        customUser: user,
        pageContext: pageContext,
        options: options,
      );

      if (identityVersion != IdentityVersion.current ||
          response.campaigns.isEmpty ||
          !isFetchContentOnTrack ||
          _isStale(startedAt)) {
        return null;
      }

      return await _resolveHighestPriorityNoShow(
        campaigns: response.campaigns,
        pageContext: pageContext,
        identityVersion: identityVersion,
        startedAt: startedAt,
      );
    } catch (e, stackTrace) {
      _reportError(e, stackTrace, section: 'GravitySDK.triggerEventNoShow');
      return null;
    }
  }

  bool _requiresPlacement(CampaignContent content, Campaign campaign) =>
      content.deliveryMethod == DeliveryMethod.inline ||
      (content.deliveryMethod == DeliveryMethod.tooltip && campaign.selector == null);

  /// Sorts [campaigns] by priority (descending) and iterates through them,
  /// calling [fetchContent] for each until one returns a campaign with
  /// non-empty content. Returns the fetch result paired with the matching
  /// [CampaignId], or `null` if no campaign yielded content.
  Future<(T, CampaignId)?> _resolveHighestPriority<T>({
    required List<CampaignId> campaigns,
    required PageContext pageContext,
    required Future<T> Function(String campaignId, PageContext pageContext)
    fetchContent,
    required List<Campaign> Function(T result) extractCampaigns,
    required String section,
    bool Function()? isCurrent,
    bool Function()? canContinueFromEmpty,
    // NoShow callers render the returned root themselves.
    bool requireRenderableElements = false,
    Future<CampaignContent?> Function(CampaignContent, Campaign, CampaignId)?
    prepareCandidate,
  }) async {
    final sorted = List.of(campaigns);
    mergeSort(sorted, compare: (a, b) => b.priority.compareTo(a.priority));

    for (final campaignId in sorted) {
      if (isCurrent != null && !isCurrent()) return null;
      bool canSkipEmpty() =>
          !requireRenderableElements ||
          ((canContinueFromEmpty?.call() ?? true) &&
              !_skipIfPresentationLocked(campaignId.campaignId));
      try {
        final result = await fetchContent(campaignId.campaignId, pageContext);
        if (isCurrent != null && !isCurrent()) return null;
        final campaign = extractCampaigns(result).firstOrNull;
        if (campaign == null) {
          if (!canSkipEmpty()) return null;
          continue;
        }

        final content = resolveRootContent(
          campaign.payload.firstOrNull?.contents ?? const [],
        );
        if (content == null) {
          if (!canSkipEmpty()) return null;
          continue;
        }
        if (requireRenderableElements && _requiresPlacement(content, campaign)) {
          if (!canSkipEmpty()) return null;
          continue;
        }
        // Uses this opportunity as its window would; the app has nothing to
        // prepare.
        if (requireRenderableElements &&
            isEmptyOnPurpose(content, campaign) &&
            campaign.payload.first.campaignId == campaignId.campaignId) {
          return (result, campaignId);
        }
        if (prepareCandidate != null && _isInApp(content)) {
          final prepared = await prepareCandidate(content, campaign, campaignId);
          if (prepared == null) {
            if (!canSkipEmpty()) return null;
            continue;
          }
        } else if (requireRenderableElements &&
            !isContentRenderable(
              content,
              hasProductBuilder: productWidgetBuilder != null,
            )) {
          if (!canSkipEmpty()) return null;
          continue;
        }

        return (result, campaignId);
      } catch (e, stackTrace) {
        if (isCurrent != null && !isCurrent()) return null;
        _reportError(
          e,
          stackTrace,
          section: section,
          extra: {
            'campaignId': campaignId.campaignId,
            'priority': campaignId.priority,
          },
        );
      }
    }
    return null;
  }

  /// Resolves the highest-priority campaign in headless (NoShow) mode,
  /// returning the detailed response or `null` if no campaign yielded content.
  Future<GravityDataResponse<ContentResponse>?> _resolveHighestPriorityNoShow({
    required List<CampaignId> campaigns,
    required PageContext pageContext,
    required int identityVersion,
    required DateTime startedAt,
  }) async {
    bool isCurrent() =>
        isFetchContentOnTrack &&
        identityVersion == IdentityVersion.current &&
        !_isStale(startedAt);

    final resolved =
        await _resolveHighestPriority<GravityDataResponse<ContentResponse>>(
          campaigns: campaigns,
          pageContext: pageContext,
          fetchContent: (campaignId, ctx) => _getContentByCampaignIdWithDetails(
            campaignId: campaignId,
            pageContext: ctx,
            notifyContentLoaded: false,
          ),
          extractCampaigns: (result) => result.data.data,
          section: 'GravitySDK._resolveHighestPriorityNoShow',
          isCurrent: isCurrent,
        );

    if (resolved == null || !isCurrent()) return null;
    final (detailed, campaign) = resolved;
    final delayTime = campaign.delayTime < 0 ? 0 : campaign.delayTime;
    final response = GravityDataResponse<ContentResponse>(
      data: detailed.data,
      json: detailed.json,
      delayTime: delayTime,
    );
    _notifyContentLoadedWithDetails(response, campaignId: campaign.campaignId);
    return response;
  }

  void _reportError(
    Object error,
    StackTrace stackTrace, {
    required String section,
    Map<String, Object>? extra,
  }) {
    ErrorReporter.instance.report(
      message: ErrorReporter.messageForError(error),
      level: errorLevel(error),
      section: section,
      stacktrace: stackTrace.toString(),
      extra: extra,
      tags: {'category': categorizeError(error)},
      cause: error,
    );
  }

  /// Handles an `open_step` action: finds the content whose `step` matches
  /// [onClick.step], closes the current in-app content per its deliveryMethod
  /// (an inline root is kept), then renders the step with the normal renderer.
  /// Returns a Future only when asynchronous preparation is needed; otherwise
  /// the transition completes synchronously and returns null.
  void openStep({
    required BuildContext context,
    required OnClick onClick,
    required CampaignContent currentContent,
    required Campaign campaign,
    FormSession? session,
    ModalImpression? impression,
    bool formEffect = false,
  }) {
    final pending = _openStep(
      context: context,
      onClick: onClick,
      currentContent: currentContent,
      campaign: campaign,
      session: session,
      impression: impression,
      formEffect: formEffect,
    );
    if (pending != null) {
      unawaited(
        pending.catchError((Object error, StackTrace stack) {
          _reportError(error, stack, section: 'GravitySDK.openStep');
        }),
      );
    }
  }

  Future<void>? _openStep({
    required BuildContext context,
    required OnClick onClick,
    required CampaignContent currentContent,
    required Campaign campaign,
    FormSession? session,
    ModalImpression? impression,
    bool formEffect = false,
    CampaignContent? prepared,
  }) {
    if (!context.mounted) return null;
    session ??= SnackBarContent.sessionOf(context);

    if (const [
          DeliveryMethod.modal,
          DeliveryMethod.bottomSheet,
          DeliveryMethod.fullScreen,
        ].contains(currentContent.deliveryMethod) &&
        InAppRoute.isOwned(context) &&
        !InAppRoute.canAct(context)) {
      return null;
    }

    void unavailableStep(String warning) {
      talker.warning(warning);
      // A submit effect retains its editable form when no destination exists.
      if (!formEffect && onClick.closeOnClick) {
        switch (currentContent.deliveryMethod) {
          case DeliveryMethod.snackBar:
            SnackBarContent.dismiss(context, null);
          case DeliveryMethod.tooltip:
            InAppDismissal.instance.dismiss(currentContent.contentId);
          default:
            _dismissCurrentInApp(context, currentContent);
        }
      }
    }

    final matches = <CampaignContent>[];
    if (onClick.step != null) {
      for (final variation in campaign.payload) {
        for (final content in variation.contents) {
          if (content.step == onClick.step) matches.add(content);
        }
      }
    }

    if (matches.isEmpty) {
      unavailableStep(
        'open_step: step ${onClick.step} not found in campaign contents',
      );
      return null;
    }

    if (matches.length > 1) {
      talker.warning(
        'open_step: multiple contents found for step ${onClick.step}; using the first',
      );
    }

    final stepContent = prepared ?? matches.first;
    if (prepared == null &&
        _inAppPreparation != null &&
        _isInApp(stepContent)) {
      final sourceImpression =
          impression ?? ModalImpressionScope.maybeOf(context);
      final ticket = _PresentationTicket.take(context);
      bool current() =>
          ticket.isSameUser &&
          context.mounted &&
          ticket._topsUnchanged(context) &&
          (currentContent.deliveryMethod != DeliveryMethod.snackBar &&
                  currentContent.deliveryMethod != DeliveryMethod.tooltip ||
              InAppDismissal.instance.isOpen(currentContent.contentId)) &&
          (InAppRoute.isOwned(context)
              ? InAppRoute.canAct(context)
              : sourceImpression?.closedBeforeAppearance != true &&
                    (currentContent.deliveryMethod != DeliveryMethod.snackBar ||
                        SnackBarContent.isShowing) &&
                    (currentContent.deliveryMethod != DeliveryMethod.tooltip ||
                        TooltipOverlay.isShowing));
      final release = InAppDismissal.instance.hold(currentContent.contentId);
      var unavailable = false;
      return _prepareInApp(
        context,
        stepContent,
        campaign,
        step: true,
        onUnavailable: () => unavailable = true,
        isCurrent: current,
      ).then<void>((result) {
        if (!context.mounted || !current()) return;
        if (result == null) {
          if (unavailable) {
            unavailableStep('open_step: step ${onClick.step} was not prepared');
          }
          return;
        }
        _openStep(
          context: context,
          onClick: onClick,
          currentContent: currentContent,
          campaign: campaign,
          session: session,
          impression: sourceImpression,
          formEffect: formEffect,
          prepared: result,
        );
      }).whenComplete(() => release?.call());
    }

    if (stepContent.deliveryMethod == DeliveryMethod.tooltip) {
      unavailableStep(
        'open_step: tooltip step ${onClick.step} is not supported (no anchor selector)',
      );
      return null;
    }

    if (formEffect) {
      final method = stepContent.deliveryMethod;
      final unsupportedMethod =
          method != DeliveryMethod.modal &&
          method != DeliveryMethod.bottomSheet &&
          method != DeliveryMethod.fullScreen &&
          method != DeliveryMethod.snackBar;
      final invalidSnackbar =
          method == DeliveryMethod.snackBar &&
          (stepContent.templateSystemName == null ||
              stepContent.templateSystemName == TemplateSystemName.unknown ||
              stepContent.variables.frameUI == null);
      if (unsupportedMethod || invalidSnackbar) {
        talker.warning(
          'open_step: step ${onClick.step} (${method.name}) cannot be shown '
          'from a form; the form stays open',
        );
        return null;
      }
    }
    if ((stepContent.deliveryMethod == DeliveryMethod.inline &&
            currentContent.deliveryMethod != DeliveryMethod.inline) ||
        !isContentRenderable(
          stepContent,
          hasProductBuilder: productWidgetBuilder != null,
        )) {
      unavailableStep(
        'open_step: step ${onClick.step} (${stepContent.deliveryMethod.name}) '
        'cannot be shown',
      );
      return null;
    }

    final presentationContext = Navigator.of(context).context;
    impression ??= ModalImpressionScope.maybeOf(context);
    if (currentContent.deliveryMethod != DeliveryMethod.snackBar) session?.beginStepTransition();
    impression?.beginStep(
      onUnattachedClose: () {
              if (impression?.closedBeforeAppearance == true) return;
        session?.finish(
          FormCloseReason.dismiss,
          content: currentContent,
          campaign: campaign,
        );
      },
    );
    final replaceSnackbar = currentContent.deliveryMethod == DeliveryMethod.snackBar
        ? InAppDismissal.instance.replacementFor(currentContent.contentId) : null;
    try {
      _dismissCurrentInApp(context, currentContent);
      final accepted = _showBackendContent(
        presentationContext,
        stepContent,
        campaign,
        session: session,
        impression: impression,
        item: currentContent.items
            ?.where((item) => item.id == onClick.itemId)
            .firstOrNull,
      );
      if (accepted) replaceSnackbar?.call();
    } catch (_) {
      impression?.endStepTransition();
      impression?.closed();
      rethrow;
    }
    return null;
  }

  /// Closes the SDK window with this [contentId]: a modal, bottom sheet, full
  /// screen, snackbar or tooltip. The close is tracked once, as when the user
  /// closes the window.
  ///
  /// Completes with `true` after the window and its closing animation are gone,
  /// so the app can navigate right after it. A popped route whose navigator
  /// disables tickers completes immediately; its animation finishes on return.
  /// Completes with `false` when no
  /// window with this [contentId] is shown or it is already closing.
  ///
  /// Inline content, app routes and other SDK windows are not affected.
  Future<bool> dismissInApp(String contentId) {
    _checkIsInitialized();
    return InAppDismissal.instance.dismiss(contentId);
  }

  void _dismissCurrentInApp(
    BuildContext context,
    CampaignContent currentContent,
  ) {
    switch (currentContent.deliveryMethod) {
      case DeliveryMethod.modal:
      case DeliveryMethod.bottomSheet:
      case DeliveryMethod.fullScreen:
        if (InAppRoute.isOwned(context)) {
          InAppRoute.close(context);
        } else {
          // The app drew this content in a route of its own.
          final navigator = Navigator.of(context);
          if (navigator.canPop()) navigator.pop();
        }
      case DeliveryMethod.tooltip:
        TooltipOverlay.dismiss(legacyStep: true);
      case DeliveryMethod.snackBar:
      case DeliveryMethod.inline:
      case DeliveryMethod.json:
      case DeliveryMethod.unknown:
        break;
    }
  }

  bool _showBackendContent(
    BuildContext context,
    CampaignContent content,
    Campaign campaign, {
    String? selector,
    AnchorData? anchorOwner,
    PageContext? pageContext,
    FormSession? session,
    ModalImpression? impression,
    bool isAnchorRequest = false,
    bool emptyOnPurpose = false,
    ContentItem? item,
  }) {
    try {
      if (content.deliveryMethod != DeliveryMethod.tooltip &&
          _preparing?.call() == true) {
        impression?.closed();
        return false;
      }
      impression?.endStepTransition();
      if (!emptyOnPurpose &&
          !isContentRenderable(
            content,
            hasProductBuilder: productWidgetBuilder != null,
          )) {
        impression?.closed();
        return false;
      }
      if (!context.mounted) {
        impression?.closed();
        return false;
      }
      final tracksAppearance =
          emptyOnPurpose ||
          content.deliveryMethod == DeliveryMethod.modal ||
          content.deliveryMethod == DeliveryMethod.bottomSheet ||
          content.deliveryMethod == DeliveryMethod.fullScreen ||
          content.deliveryMethod == DeliveryMethod.snackBar ||
          content.deliveryMethod == DeliveryMethod.tooltip;
      final isNewOpening = impression?.isNewOpening ?? true;
      if (tracksAppearance) {
        impression ??= ContentEventsService.instance.createModalImpression(
          content: content,
          campaign: campaign,
        );
      }
      // One in-app at a time: a new snackbar is skipped while any SDK in-app
      // is open; modal, fullscreen and bottom sheet are guarded below.
      if (isNewOpening &&
          content.deliveryMethod == DeliveryMethod.snackBar &&
          (ModalImpression.hasLivePresentation || SnackBarContent.isShowing)) {
        impression?.closed();
        return false;
      }
      if (tracksAppearance &&
          content.deliveryMethod != DeliveryMethod.snackBar &&
          content.deliveryMethod != DeliveryMethod.tooltip) {
        if (!context.mounted ||
            !impression!.claimPresentation(
              campaign.payload.first.campaignId,
              Navigator.of(
                context,
                rootNavigator: content.deliveryMethod == DeliveryMethod.modal,
              ),
            )) {
          impression?.closed();
          return false;
        }
      }
      if (emptyOnPurpose) {
        // Counted where a window would open; an inactive app counts nothing.
        impression?.appeared();
        impression?.closed();
        return false;
      }
      if (content.deliveryMethod == DeliveryMethod.modal ||
          content.deliveryMethod == DeliveryMethod.bottomSheet ||
          content.deliveryMethod == DeliveryMethod.fullScreen) {
        session ??= _createFormSession(pageContext, campaign, content);
        session.presentStep(content);
      }
      switch (content.deliveryMethod) {
        case DeliveryMethod.modal:
          _showModalContent(
            context,
            content,
            campaign,
            session ?? _createFormSession(pageContext, campaign, content),
            impression,
            item,
          );
          return true;
        case DeliveryMethod.bottomSheet:
          _showBottomSheetContent(
            context,
            content,
            campaign,
            session ?? _createFormSession(pageContext, campaign, content),
            impression,
            item,
          );
          return true;
        case DeliveryMethod.fullScreen:
          _showFullScreenContent(
            context,
            content,
            campaign,
            session ?? _createFormSession(pageContext, campaign, content),
            impression,
            item,
          );
          return true;
        case DeliveryMethod.snackBar:
          return _showSnackBar(context, content, campaign, impression, session);
        case DeliveryMethod.tooltip:
          if (selector != null) {
            _showTooltipContent(
              context,
              content,
              campaign,
              selector,
              impression,
              pageContext,
              anchorOwner,
              isAnchorRequest,
            );
            return true;
          } else {
            impression?.closed();
            return false;
          }
        case DeliveryMethod.json:
        case DeliveryMethod.inline:
        case DeliveryMethod.unknown:
          impression?.closed();
          return false;
      }
    } catch (e, stackTrace) {
      impression?.closed();
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(e),
        level: 'error',
        section: 'GravitySDK._showBackendContent',
        stacktrace: stackTrace.toString(),
        extra: {'deliveryMethod': content.deliveryMethod.name},
        tags: {'category': 'ui'},
        cause: e,
      );
    }
    return false;
  }

  FormSession _createFormSession(
    PageContext? pageContext,
    Campaign campaign,
    CampaignContent content,
  ) {
    return FormSession(
      pageContext:
          pageContext ??
          const PageContext(
            type: ContextType.other,
            data: [],
            location: '',
          ),
      hasFormElements:
          campaignHasFormElements(campaign) || contentHasFormElements(content),
    );
  }

  void _showTooltipContent(
    BuildContext context,
    CampaignContent content,
    Campaign campaign,
    String selector,
    ModalImpression? impression,
    PageContext? pageContext,
    AnchorData? anchorOwner,
    bool isAnchorRequest,
  ) {
    final config = content.variables.tooltipConfig ?? TooltipConfig();

    if (context.mounted) {
      TooltipOverlay.show(
        context: context,
        content: content,
        campaign: campaign,
        config: config,
        selector: selector,
        requestOwner: anchorOwner,
        impression: impression,
        pageContext: pageContext,
        onPresentationLocked: isAnchorRequest ? () {
          fetchAnchorContent(
            context: context,
            selector: selector,
            pageContext: pageContext,
          );
        } : null,
      );
    }
  }

  void _showModalContent(
    BuildContext context,
    CampaignContent content,
    Campaign campaign,
    FormSession session,
    ModalImpression? impression,
    ContentItem? item,
  ) {
    if (context.mounted) {
      final modal = ModalContent(
        content: content,
        campaign: campaign,
        session: session,
        impression: impression,
        item: item,
      );

      showDialog<void>(
        context: context,
        builder: (context) {
          return modal;
        },
      ).then((_) {
        if (!session.consumeStepTransition()) {
          impression?.closed();
              if (impression?.closedBeforeAppearance == true) return;
          session.finish(
            FormCloseReason.dismiss,
            content: content,
            campaign: campaign,
          );
        }
      });
    }
  }

  void _showBottomSheetContent(
    BuildContext context,
    CampaignContent content,
    Campaign campaign,
    FormSession session,
    ModalImpression? impression,
    ContentItem? item,
  ) {
    if (context.mounted) {
      final bottomSheet = BottomSheetContent(
        content: content,
        campaign: campaign,
        session: session,
        impression: impression,
        item: item,
      );

      final frameUi = content.variables.frameUI;
      final container = frameUi?.container;

      showModalBottomSheet<void>(
        backgroundColor: container?.style?.backgroundColor,
        // When the backend configures a handle the SDK renders it itself
        // (see BottomSheetContent), so Material's own handle is switched off
        // even if the host theme enables it via bottomSheetTheme.showDragHandle.
        // With no backend config the host theme keeps deciding, as before.
        showDragHandle: frameUi?.dragHandle != null ? false : null,
        isScrollControlled: true,
        useSafeArea: true,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.only(
            topLeft: Radius.circular(container?.style?.cornerRadius ?? 0),
            topRight: Radius.circular(container?.style?.cornerRadius ?? 0),
          ),
        ),
        context: context,
        builder: (context) {
          return bottomSheet;
        },
      ).whenComplete(() {
        if (!session.consumeStepTransition()) {
          impression?.closed();
              if (impression?.closedBeforeAppearance == true) return;
          session.finish(
            FormCloseReason.dismiss,
            content: content,
            campaign: campaign,
          );
        }
      });
    }
  }

  void _showFullScreenContent(
    BuildContext context,
    CampaignContent content,
    Campaign campaign,
    FormSession session,
    ModalImpression? impression,
    ContentItem? item,
  ) {
    if (context.mounted) {
      final fullScreen = FullScreenContent(
        content: content,
        campaign: campaign,
        session: session,
        impression: impression,
        item: item,
      );
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute(
              builder: (context) {
                return fullScreen;
              },
            ),
          )
          .then((_) {
            if (!session.consumeStepTransition()) {
              impression?.closed();
              if (impression?.closedBeforeAppearance == true) return;
              session.finish(
                FormCloseReason.dismiss,
                content: content,
                campaign: campaign,
              );
            }
          });
    }
  }

  bool _showSnackBar(
    BuildContext context,
    CampaignContent content,
    Campaign campaign,
    ModalImpression? impression,
    FormSession? session,
  ) {
    final template = content.templateSystemName;

    // Like Android and iOS: a snackbar has no defaults without frameUI.
    if (template == null ||
        template == TemplateSystemName.unknown ||
        content.variables.frameUI == null) {
      impression?.closed();
      return false;
    }

    final snackBarContent = SnackBarContent.getSnackBar(
      template: template,
      content: content,
      campaign: campaign,
    );

    if (context.mounted) {
      SnackBarContent.show(
        context: context,
        snackBarContent: snackBarContent,
        impression: impression,
        session: session,
        durationSeconds: effectiveSnackbarDurationSeconds(content),
      );
      return true;
    } else {
      impression?.closed();
    }
    return false;
  }

  void _checkIsInitialized() {
    if (apiKey.isEmpty || section.isEmpty) {
      throw Exception(
        'GravitySDK is not initialized. Call initialize() first.',
      );
    }
  }
}

/// Where a presenting context stood relative to navigation when its content
/// was requested.
enum _Placement {
  /// No Navigator above it: nothing to compare but the user.
  noNavigator,

  /// A Navigator's own context (e.g. `navigatorKey.currentContext`): it
  /// belongs to no route, so only the top of the root Navigator can tell
  /// whether the screen changed.
  navigatorItself,

  /// Inside a route.
  inRoute,
}

/// What the user saw when in-app content was requested: the identity it was
/// requested for and the screen it was requested on. The answer can take
/// seconds (plus the campaign's own delay), and by then the app may have
/// switched users or moved to another screen, which the context being still
/// mounted does not reveal — a covered route stays mounted.
class _PresentationTicket {
  _PresentationTicket._(
    this._identityVersion,
    this._placement,
    this._visibleAtStart,
    this._topsAtStart,
  );

  /// Must run synchronously in the calling frame, before any await. Uses
  /// only lookups that register no dependency on [context], so it is safe
  /// from initState, where hosts commonly start tracking a screen.
  factory _PresentationTicket.take(BuildContext context) {
    final version = IdentityVersion.current;
    if (!context.mounted) {
      return _PresentationTicket._(
        version,
        _Placement.noNavigator,
        false,
        const [],
      );
    }
    final root = Navigator.maybeOf(context, rootNavigator: true);
    if (root == null) {
      return _PresentationTicket._(
        version,
        _Placement.noNavigator,
        false,
        const [],
      );
    }
    final nearest = Navigator.maybeOf(context)!;
    final placement = identical(nearest.context, context)
        ? _Placement.navigatorItself
        : _Placement.inRoute;
    return _PresentationTicket._(
      version,
      placement,
      placement == _Placement.inRoute && _isVisible(context),
      _topsOfChain(context),
    );
  }

  final int _identityVersion;
  final _Placement _placement;
  final bool _visibleAtStart;
  // The top route of every Navigator from the one nearest to the context up
  // to the root one.
  final List<Route<dynamic>?> _topsAtStart;

  /// Whether the user the content was requested for is still the current
  /// one.
  bool get isSameUser => _identityVersion == IdentityVersion.current;

  /// Whether the screen the content was requested on is still in front, as
  /// far as [context] can tell. [context] must be mounted.
  bool isSameScreen(BuildContext context) {
    switch (_placement) {
      case _Placement.noNavigator:
        return true;
      case _Placement.navigatorItself:
        return _topsUnchanged(context);
      case _Placement.inRoute:
        if (_isVisible(context)) return true;
        // A context that was on screen must still be. One that was already
        // covered (the app called from under its own dialog) keeps its
        // chance as long as nothing moved since.
        return !_visibleAtStart && _topsUnchanged(context);
    }
  }

  /// Why content requested under this ticket may no longer be shown through
  /// [context], or null when it still may. [context] must be mounted.
  String? staleReason(BuildContext context) {
    if (!isSameUser) return 'the user changed while it was loading';
    if (!isSameScreen(context)) {
      return 'the screen changed while it was loading';
    }
    return null;
  }

  /// Whether no Navigator between [context] and the root one has changed
  /// its top route: a nested Navigator (a shell's, say) can move on by
  /// itself while the root one stays put, e.g. under a dialog.
  bool _topsUnchanged(BuildContext context) {
    final tops = _topsOfChain(context);
    if (tops.length != _topsAtStart.length) return false;
    for (var i = 0; i < tops.length; i++) {
      if (!identical(tops[i], _topsAtStart[i])) return false;
    }
    return true;
  }

  static List<Route<dynamic>?> _topsOfChain(BuildContext context) {
    final tops = <Route<dynamic>?>[];
    var navigator = Navigator.maybeOf(context);
    while (navigator != null) {
      tops.add(_topRoute(navigator));
      navigator = navigator.context.findAncestorStateOfType<NavigatorState>();
    }
    return tops;
  }

  /// Whether [context] is in the topmost route of its Navigator, and that
  /// Navigator in turn in the topmost route of its own, up to the root one:
  /// the SDK presents through the root Navigator, so a screen pushed there
  /// covers a nested one whose own top route did not change.
  static bool _isVisible(BuildContext context) {
    var current = context;
    var navigator = Navigator.maybeOf(current);
    if (navigator == null || identical(navigator.context, current)) {
      return false;
    }
    while (navigator != null) {
      final top = _topRoute(navigator);
      final page = top is ModalRoute ? top.subtreeContext : null;
      if (page == null || !_isWithin(current, page)) return false;
      current = navigator.context;
      navigator = current.findAncestorStateOfType<NavigatorState>();
    }
    return true;
  }

  /// The topmost route of [navigator] that is not on its way out. Navigator
  /// has no getter for it; popUntil hands the routes to its predicate from
  /// the top down and pops nothing when the first answer is true.
  static Route<dynamic>? _topRoute(NavigatorState navigator) {
    Route<dynamic>? top;
    navigator.popUntil((route) {
      top = route;
      return true;
    });
    return top;
  }

  static bool _isWithin(BuildContext context, BuildContext ancestor) {
    if (identical(context, ancestor)) return true;
    var found = false;
    context.visitAncestorElements((element) {
      found = identical(element, ancestor);
      return !found;
    });
    return found;
  }
}

/// Internal awaitable step transition; the public method remains synchronous.
@internal
extension PreparedInAppSteps on GravitySDK {
  Future<void>? openPreparedStep({
    required BuildContext context,
    required OnClick onClick,
    required CampaignContent currentContent,
    required Campaign campaign,
    FormSession? session,
    ModalImpression? impression,
    bool formEffect = false,
  }) => _openStep(
    context: context,
    onClick: onClick,
    currentContent: currentContent,
    campaign: campaign,
    session: session,
    impression: impression,
    formEffect: formEffect,
  );
}
