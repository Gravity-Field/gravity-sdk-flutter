import 'dart:async';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../../../gravity_sdk.dart';
import '../../../models/actions/action.dart';
import '../../../models/actions/on_click.dart';
import '../../../models/external/campaign.dart';
import '../../../models/external/page_context.dart';
import '../../../models/external/tracking_event.dart';
import '../../../models/internal/campaign_content.dart';
import '../../../models/internal/tooltip_config.dart';
import '../../../utils/content_events_service.dart';
import '../../../utils/identity_version.dart';
import '../../../utils/in_app_dismissal.dart';
import '../../../utils/modal_impression.dart';
import '../../../utils/on_click_handler.dart';
import '../../../utils/logger.dart';
import '../../anchor/anchor_registry.dart';
import '../../widgets/gravity_elements_column.dart';
import 'tooltip_content.dart';

class TooltipOverlay {
  static _TooltipOpening? _current, _pending;
  static final _queue = <_TooltipOpening>[];
  static final _waiting = <_WaitingForAnchor>{};
  static final _retiring = <_TooltipOpening>{};
  static void _syncQueueListener() {
    if (_queue.isEmpty) {
      ModalImpression.removePresentationListener(_next);
    } else {
      ModalImpression.addPresentationListener(_next);
    }
  }

  static void _enqueue(_TooltipOpening opening, {bool first = false}) {
    opening.waited = true;
    opening.impression.protectWhileWaiting();
    IdentityVersion.addListener(opening._identityChanged);
    if (first) {
      _queue.insert(0, opening);
    } else {
      _queue.add(opening);
    }
    _syncQueueListener();
  }

  static final _monotonic = Stopwatch()..start();
  @visibleForTesting
  static Duration Function() monotonicNow = () => _monotonic.elapsed;
  @visibleForTesting
  static bool Function()? frameIsVisible;
  static void show({
    required BuildContext context,
    required CampaignContent content,
    required Campaign campaign,
    required TooltipConfig config,
    required String selector,
    ModalImpression? impression,
    PageContext? pageContext,
    VoidCallback? onPresentationLocked,
    AnchorData? requestOwner,
  }) => _show(
    context: context,
    content: content,
    campaign: campaign,
    config: config,
    selector: selector,
    impression: impression,
    pageContext: pageContext,
    onPresentationLocked: onPresentationLocked,
    requestOwner: requestOwner,
    budget: _PendingBudget(),
  );

  static void _show({
    required BuildContext context,
    required CampaignContent content,
    required Campaign campaign,
    required TooltipConfig config,
    required String selector,
    ModalImpression? impression,
    PageContext? pageContext,
    VoidCallback? onPresentationLocked,
    AnchorData? requestOwner,
    required _PendingBudget budget,
  }) {
    if (impression?.valid == false) {
      impression?.closed();
      return;
    }
    if (GravitySDK.instance.isPresentationLocked) {
      logPresentationLockSkip(
        campaign.payload.firstOrNull?.campaignId ?? content.contentId,
      );
      onPresentationLocked?.call();
      impression?.closed();
      return;
    }
    final renderable = TooltipContent.renderableElements(content).isNotEmpty;
    if (!renderable) {
      impression?.closed();
      return;
    }
    impression ??= ContentEventsService.instance.createModalImpression(
      content: content,
      campaign: campaign,
    );
    if (!impression.valid) {
      impression.closed();
      return;
    }
    void redeliver() => _show(
      context: context,
      content: content,
      campaign: campaign,
      config: config,
      selector: selector,
      impression: impression,
      pageContext: pageContext,
      onPresentationLocked: onPresentationLocked,
      requestOwner: requestOwner,
      budget: budget,
    );
    final registration = AnchorRegistry.instance.bindingOwner(
      selector,
      requestOwner,
      IdentityVersion.current,
    );
    if (registration == null) {
      final waiting = _WaitingForAnchor(
        selector,
        impression,
        redeliver,
        budget,
      );
      _waiting.add(waiting);
      waiting.start();
      return;
    }
    final opening = _TooltipOpening(
      registration.key.currentContext ?? context,
      content,
      campaign,
      config,
      selector,
      impression,
      pageContext,
      onPresentationLocked,
      registration,
      budget,
      redeliver,
    );
    final active = _current ?? _pending;
    if (active != null ? active.selector != selector : _queue.isNotEmpty) {
      _enqueue(opening);
    } else {
      if (active != null) active.close(replaced: true);
      _pending = opening;
      opening.insert();
    }
  }

  static void _next() {
    if (_current != null ||
        _pending != null ||
        _retiring.isNotEmpty ||
        _queue.isEmpty) {
      return;
    }
    final next = _queue.removeAt(0);
    _pending = next;
    next.insert();
    _syncQueueListener();
  }

  static void dismiss({bool legacyStep = false}) {
    for (final waiting in List.of(_waiting)) {
      waiting.finish();
    }
    _pending?.close(silent: true);
    _current?.close(legacyStep: legacyStep);
  }

  static bool get isShowing =>
      _current?.attached == true && _current?.visible == true;

  @visibleForTesting
  static Map<String, Object?> get debugDecisionState {
    final opening = _current ?? _pending;
    final budget =
        _waiting.firstOrNull?.budget ??
        opening?.budget ??
        _queue.firstOrNull?.budget;
    return {
      'attached': _current?.attached == true,
      'registration': opening?.registration,
      'attachedContents': [
        if (_current?.attached == true) _current!.content.contentId,
      ],
      'queue': _queue.map((o) => o.content.contentId).toList(),
      'pendingBudgetRemainingMs': budget?.remaining.inMilliseconds,
    };
  }
}

class _TooltipOpening extends PopEntry<Object?> {
  _TooltipOpening(
    this.host,
    this.content,
    this.campaign,
    this.config,
    this.selector,
    ModalImpression? supplied,
    this.pageContext,
    this.onPresentationLocked,
    this.registration,
    this.budget,
    this.redeliver,
  ) : identity = IdentityVersion.current,
      route = ModalRoute.of(host),
      impression =
          supplied ??
          ContentEventsService.instance.createModalImpression(
            content: content,
            campaign: campaign,
          ) {
    AnchorRegistry.instance.retainPresentation(
      selector,
      this,
      registration,
      identity,
      isValid: () => impression.valid,
    );
    AnchorRegistry.instance.addVisibilityListener(_anchorChanged);
  }

  void _anchorChanged() {
    // Unregistration can happen during the host's build/disposal. Retire the
    // slot after that frame's synchronous widget work, even if it never built.
    scheduleMicrotask(() {
      if (closing || current) return;
      if (attached) {
        close(silent: true);
      } else {
        _returnToPending();
      }
    });
  }
  final _PendingBudget budget;
  final VoidCallback redeliver;
  bool _returning = false;
  final BuildContext host;
  final CampaignContent content;
  final Campaign campaign;
  final TooltipConfig config;
  final String selector;
  final PageContext? pageContext;
  final VoidCallback? onPresentationLocked;
  final int identity;
  final AnchorData? registration;
  final ModalRoute<dynamic>? route;
  late final List<ModalRoute<dynamic>> _backRoutes = _routesForBack();
  List<ModalRoute<dynamic>> _routesForBack() {
    final routes = <ModalRoute<dynamic>>[?route];
    var navigator = route?.navigator;
    while (navigator != null) {
      final parent = ModalRoute.of(navigator.context);
      if (parent == null || routes.contains(parent)) break;
      routes.add(parent);
      navigator = parent.navigator;
    }
    return routes;
  }

  void Function(TrackingEvent)? get callback =>
      GravitySDK.instance.gravityEventCallback;
  final ModalImpression impression;
  final Completer<void> _removed = Completer<void>();
  OverlayEntry? entry;
  bool _portal = false, _surfaceBuilt = false;
  InAppDismissalHandle? handle;
  Timer? timer;
  Duration? _remaining;
  Duration? _timerStarted;
  bool visible = true;
  bool waited = false;
  bool attached = false,
      closing = false,
      _physicalDone = false,
      _notifyingBack = false;
  int? attachment;
  Rect? rect;
  final _outsidePointers = <int, Offset>{};
  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(false);
  bool get current =>
      !closing &&
      host.mounted &&
      identity == IdentityVersion.current &&
      AnchorRegistry.instance.contains(selector, registration) &&
      registration != null;
  void insert() {
    if (!impression.valid) {
      close(silent: true);
      return;
    }
    if (!current || !AnchorRegistry.instance.isVisible(registration!)) {
      if (identity == IdentityVersion.current) {
        _returnToPending();
      } else {
        close(silent: true);
      }
      return;
    }
    if (GravitySDK.instance.isPresentationLocked) {
      logPresentationLockSkip(
        campaign.payload.firstOrNull?.campaignId ?? content.contentId,
      );
      onPresentationLocked?.call();
      close(silent: true);
      return;
    }
    if (!impression.claimPresentation(
      campaign.payload.first.campaignId,
      Navigator.of(host),
    )) {
      if (waited) {
        if (identical(TooltipOverlay._pending, this)) {
          TooltipOverlay._pending = null;
        }
        TooltipOverlay._enqueue(this, first: true);
        return;
      }
      close(silent: true);
      return;
    }
    IdentityVersion.addListener(_identityChanged);
    Widget builder(BuildContext context) {
      _surfaceBuilt = true;
      return Stack(
        fit: StackFit.expand,
        children: [
          if (attached && visible && config.effectiveShowBackdrop)
            Listener(
              behavior: HitTestBehavior.opaque,
              child: ColoredBox(color: config.effectiveBackdropColor),
            ),
          TooltipContent(
            content: content,
            campaign: campaign,
            config: config,
            selector: selector,
            isCurrent: () => current,
            registration: registration,
            onVisibility: _visibility,
            onBounds: (value) => rect = value,
            onAttached: _attach,
            onRemoved: _physicallyRemoved,
            onDismiss: _dismiss,
            onAnchorUnavailable: _returnToPending,
            onAction: _action,
          ),
        ],
      );
    }

    final portal = registration?.overlayHost;
    if (portal != null) {
      _portal = true;
      portal.insertOverlay(this, builder);
    } else {
      entry = OverlayEntry(builder: builder);
      Overlay.of(host).insert(entry!);
    }
  }

  void _identityChanged() {
    if (identity != IdentityVersion.current) close(silent: true);
  }

  void _attach() {
    if (!current || !AnchorRegistry.instance.isVisible(registration!)) {
      _returnToPending();
      return;
    }
    if (!identical(TooltipOverlay._pending, this) ||
        !impression.valid ||
        !impression.active) {
      close(silent: true);
      return;
    }
    if (GravitySDK.instance.isPresentationLocked) {
      logPresentationLockSkip(
        campaign.payload.firstOrNull?.campaignId ?? content.contentId,
      );
      onPresentationLocked?.call();
      close(silent: true);
      return;
    }
    final old = TooltipOverlay._current;
    TooltipOverlay._pending = null;
    TooltipOverlay._current = this;
    attached = true;
    attachment = impression.attach();
    handle = InAppDismissal.instance.register(
      contentId: content.contentId,
      isOpen: () => attached && !closing,
      close: () => close(),
    );
    for (final backRoute in _backRoutes) {
      backRoute.registerPopEntry(this);
    }
    HardwareKeyboard.instance.addHandler(_escape);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_outside);
    if (_portal) {
      registration?.overlayHost?.trackOverlay(this);
    } else {
      entry?.markNeedsBuild();
    }
    ContentEventsService.instance.sendContentImpression(
      content: content,
      campaign: campaign,
    );
    WidgetsBinding.instance.addPostFrameCallback(_firstVisibleFrame);
    if (!closing && config.effectiveAutoDismissSeconds > 0) {
      _remaining = Duration(
        microseconds: (config.effectiveAutoDismissSeconds * 1000000).round(),
      );
      _resumeTimer();
    }
    old?.close(replaced: true);
  }

  void _firstVisibleFrame(Duration _) {
    if (closing || !attached) return;
    if (visible && TooltipOverlay.frameIsVisible?.call() != false) {
      impression.appeared();
    } else {
      WidgetsBinding.instance.addPostFrameCallback(_firstVisibleFrame);
    }
  }

  bool _escape(KeyEvent event) {
    if (visible &&
        attached &&
        !closing &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      close();
      return true;
    }
    return false;
  }

  void _returnToPending() {
    if (attached || closing || _returning) return;
    if (identity != IdentityVersion.current) {
      close(silent: true);
      return;
    }
    _returning = true;
    final waiting = _WaitingForAnchor(
      selector,
      impression,
      redeliver,
      budget,
    );
    TooltipOverlay._waiting.add(waiting);
    waiting.start(ready: false);
    close(silent: true, preserveImpression: true).then((_) => waiting.resume());
  }

  void _dismiss() {
    if (!attached) {
      if (!current || !AnchorRegistry.instance.isVisible(registration!)) {
        _returnToPending();
      } else {
        close(silent: true);
      }
      return;
    }
    final silent =
        !visible || !AnchorRegistry.instance.contains(selector, registration);
    if (silent && identity == IdentityVersion.current) {
      AnchorRegistry.instance.closedSilently(selector);
    }
    close(silent: silent || identity != IdentityVersion.current);
  }

  void _resumeTimer() {
    if (_remaining == null) return;
    _timerStarted = SchedulerBinding.instance.currentSystemFrameTimeStamp;
    timer = Timer(_remaining!, () => handle!.expire(close));
  }

  void _visibility(bool value) {
    if (closing || visible == value) return;
    visible = value;
    canPopNotifier.value = !value;
    if (value) {
      _resumeTimer();
    } else {
      timer?.cancel();
      if (_timerStarted != null && _remaining != null) {
        _remaining =
            _remaining! -
            (SchedulerBinding.instance.currentSystemFrameTimeStamp -
                _timerStarted!);
        if (_remaining!.isNegative) _remaining = Duration.zero;
        _timerStarted = null;
      }
    }
    if (_portal) {
      registration?.overlayHost?.refreshOverlay(this);
    } else {
      entry?.markNeedsBuild();
    }
  }

  void _outside(PointerEvent event) {
    if (closing || !attached || !visible || !host.mounted) {
      return;
    }
    if (event.viewId != View.of(host).viewId) return;
    if (event is PointerCancelEvent) {
      _outsidePointers.remove(event.pointer);
      return;
    }
    if (event is PointerMoveEvent) {
      final start = _outsidePointers[event.pointer];
      if (start != null && (start - event.position).distance > kTouchSlop) {
        _outsidePointers.remove(event.pointer);
      }
      return;
    }
    final box = Overlay.of(host).context.findRenderObject() as RenderBox;
    if (event is PointerDownEvent) {
      if (rect?.contains(box.globalToLocal(event.position)) != true) {
        _outsidePointers[event.pointer] = event.position;
      }
    } else if (event is PointerUpEvent &&
        _outsidePointers.remove(event.pointer) != null &&
        rect?.contains(box.globalToLocal(event.position)) != true &&
        config.effectiveDismissOnTapOutside) {
      close();
    }
  }

  void _action(OnClick action, BuildContext context, bool forceDismiss) {
    if (closing || !attached || identity != IdentityVersion.current) return;
    if (action.action == Action.close) {
      close(explicit: true);
      return;
    }
    OnClickHandler(
      content: content,
      campaign: campaign,
      impression: impression,
    ).handeOnClick(action, context);
    // Tooltips have no active form session; unknown clicks may dismiss them.
    // close() marks closing synchronously, so repeated taps are ignored above.
    if (forceDismiss || shouldAutoCloseOnClick(action)) close();
  }

  Future<bool> close({
    bool silent = false,
    bool explicit = false,
    bool legacyStep = false,
    bool replaced = false,
    bool preserveImpression = false,
  }) async {
    if (closing) return false;
    closing = true;
    if (attached && !silent && !legacyStep && !replaced) {
      registration?.userClosedIdentity = identity;
    }
    AnchorRegistry.instance.releasePresentation(selector, this);
    AnchorRegistry.instance.removeVisibilityListener(_anchorChanged);
    TooltipOverlay._queue.remove(this);
    TooltipOverlay._syncQueueListener();
    if (!_physicalDone && _surfaceBuilt) TooltipOverlay._retiring.add(this);
    if (identical(TooltipOverlay._current, this)) {
      TooltipOverlay._current = null;
    }
    if (identical(TooltipOverlay._pending, this)) {
      TooltipOverlay._pending = null;
    }
    IdentityVersion.removeListener(_identityChanged);
    timer?.cancel();
    if (attached) {
      HardwareKeyboard.instance.removeHandler(_escape);
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_outside);
      {
        if (_notifyingBack) {
          scheduleMicrotask(() {
            for (final backRoute in _backRoutes) {
              backRoute.unregisterPopEntry(this);
            }
          });
        } else {
          for (final backRoute in _backRoutes) {
            backRoute.unregisterPopEntry(this);
          }
        }
      }
    }
    if (handle != null) InAppDismissal.instance.remove(handle!);
    if (!preserveImpression) impression.closed(attachment: attachment);
    if (attached && !silent && !legacyStep) {
      ContentEventsService.instance.sendContentClosed(
        content: content,
        campaign: campaign,
        callbackTrackingEvent: false,
        fallbackToCloseEvent: explicit,
      );
      try {
        callback?.call(ContentCloseEvent(content, campaign));
      } catch (_) {}
    }
    if (_portal) {
      registration?.overlayHost?.removeOverlay(this);
      if (!_surfaceBuilt) _physicallyRemoved();
    } else {
      entry?.remove();
      if (entry?.mounted != true) _physicallyRemoved();
    }
    await _removed.future;
    if (preserveImpression) impression.releaseUnattachedPresentation();
    TooltipOverlay._next();
    return attached;
  }

  void _physicallyRemoved() {
    if (_physicalDone) return;
    _physicalDone = true;
    TooltipOverlay._retiring.remove(this);
    if (!closing && !attached) {
      _returnToPending();
    } else if (!closing) {
      if (identity == IdentityVersion.current) {
        AnchorRegistry.instance.closedSilently(selector);
      }
      close(silent: true);
    }
    if (!_removed.isCompleted) _removed.complete();
    entry?.dispose();
    canPopNotifier.dispose();
  }

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    _notifyingBack = true;
    try {
      if (!didPop) close();
    } finally {
      _notifyingBack = false;
    }
  }
}

class _PendingBudget {
  Duration _remaining = const Duration(seconds: 10);
  Duration? _started;
  Duration get remaining =>
      _remaining -
      (_started == null
          ? Duration.zero
          : TooltipOverlay.monotonicNow() - _started!);
  void resume() {
    _started ??= TooltipOverlay.monotonicNow();
  }

  void pause() {
    _remaining = remaining;
    _started = null;
  }
}

class _WaitingForAnchor {
  _WaitingForAnchor(this.selector, this.impression, this.deliver, this.budget);
  final String selector;
  final ModalImpression? impression;
  final VoidCallback deliver;
  final _PendingBudget budget;
  final identity = IdentityVersion.current;
  Timer? _deadline, _poll;
  bool _done = false, _ready = true;
  void start({bool ready = true}) {
    _ready = ready;
    impression?.protectWhileWaiting();
    AnchorRegistry.instance.retainWaitingResponse(selector, this, identity, isValid: () => impression?.valid != false);
    AnchorRegistry.instance.addVisibilityListener(check);
    IdentityVersion.addListener(check);
    check();
    if (!_done) {
      _poll = Timer.periodic(const Duration(milliseconds: 100), (_) => check());
    }
  }

  void _expire() {
    _deadline = null;
    if (AnchorRegistry.instance.bindingOwner(selector, null, identity) !=
        null) {
      check();
      return;
    }
    AnchorRegistry.instance.closedSilently(selector);
    finish();
  }

  void resume() {
    _ready = true;
    check();
  }

  void check() {
    if (_done) return;
    if (identity != IdentityVersion.current || impression?.valid == false) {
      finish();
      return;
    }
    if (AnchorRegistry.instance.bindingOwner(selector, null, identity) ==
        null) {
      budget.resume();
      if (budget.remaining <= Duration.zero) {
        _expire();
        return;
      }
      _deadline ??= Timer(budget.remaining, _expire);
      return;
    }
    budget.pause();
    _deadline?.cancel();
    _deadline = null;
    if (!_ready) return;
    finish(delivering: true);
    deliver();
  }

  void finish({bool delivering = false}) {
    if (_done) return;
    _done = true;
    budget.pause();
    _deadline?.cancel();
    _poll?.cancel();
    AnchorRegistry.instance.removeVisibilityListener(check);
    IdentityVersion.removeListener(check);
    AnchorRegistry.instance.releaseWaitingResponse(selector, this);
    TooltipOverlay._waiting.remove(this);
    if (!delivering) impression?.closed();
  }
}
