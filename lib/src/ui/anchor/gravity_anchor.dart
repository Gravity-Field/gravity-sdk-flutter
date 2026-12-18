import 'package:flutter/material.dart';
import 'package:gravity_sdk/src/gravity_sdk.dart';
import 'package:gravity_sdk/src/models/external/page_context.dart';

import 'anchor_registry.dart';
import '../../utils/identity_version.dart';

typedef GravityAnchorBuilder =
    Widget Function(BuildContext context, VoidCallback onReady);

/// A wrapper widget that marks UI elements as anchor points
/// for Tooltip campaigns.
///
/// Usage example:
/// ```dart
/// GravityAnchor(
///   selector: "btnSaveProfile",
///   builder: (context, onReady) {
///     return MyWidget(
///       onLoaded: onReady,
///     );
///   },
/// )
/// ```
class GravityAnchor extends StatefulWidget {
  final String selector;
  final GravityAnchorBuilder builder;
  final PageContext? pageContext;

  const GravityAnchor({
    super.key,
    required this.selector,
    required this.builder,
    this.pageContext,
  });

  @override
  State<GravityAnchor> createState() => _GravityAnchorState();
}

class _GravityAnchorState extends State<GravityAnchor>
    implements AnchorOverlayHost {
  final _overlays = ValueNotifier<List<_AnchorSlot>>([]);
  bool _active = true;
  final GlobalKey _anchorKey = GlobalKey();
  final LayerLink _layerLink = LayerLink();
  bool _hasRequestedContent = false;
  bool _identityRearmedWhilePresenting = false;
  bool _ready = false;
  AnchorData? _fetchingRegistration, _scheduledRegistration;
  bool get _fetching => identical(_fetchingRegistration, _registration);
  late AnchorData _registration;
  ScrollPosition? _scrollPosition;
  Animation<double>? _routeAnimation, _secondaryAnimation;
  void _routeAnimationChanged(AnimationStatus _) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
  }

  bool _wasCurrent = true, _screenReturn = false;

  void _changed() {
    if (!mounted || !_active) return;
    AnchorRegistry.instance.notifyVisibilityChanged();
    if (!GravitySDK.instance.isPresentationLocked) {
      AnchorRegistry.instance.resumeDeferredRequests(selector: widget.selector);
    }
    if (_overlays.value.isNotEmpty) _overlays.value = List.of(_overlays.value);
    if (_screenReturn &&
        _ready &&
        AnchorRegistry.instance.isVisible(_registration) &&
        (_identityRearmedWhilePresenting ||
            AnchorRegistry.instance.wasClosedSilently(widget.selector))) {
      _hasRequestedContent = false;
      _onReady();
    }
    if (_ready &&
        !_hasRequestedContent &&
        !_identityRearmedWhilePresenting &&
        AnchorRegistry.instance.isVisible(_registration)) {
      _onReady();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (!identical(_routeAnimation, route?.animation)) {
      _routeAnimation?.removeStatusListener(_routeAnimationChanged);
      _routeAnimation = route?.animation;
      _routeAnimation?.addStatusListener(_routeAnimationChanged);
    }
    if (!identical(_secondaryAnimation, route?.secondaryAnimation)) {
      _secondaryAnimation?.removeStatusListener(_routeAnimationChanged);
      _secondaryAnimation = route?.secondaryAnimation;
      _secondaryAnimation?.addStatusListener(_routeAnimationChanged);
    }
    final position = Scrollable.maybeOf(context)?.position;
    if (!identical(position, _scrollPosition)) {
      _scrollPosition?.removeListener(_changed);
      _scrollPosition = position;
      position?.addListener(_changed);
    }
  }

  void _identityChanged() {
    if (!mounted || !_active || !_ready) return;
    _hasRequestedContent = false;
    _registration.candidateOnlyIdentity = null;
    _registration.userClosedIdentity = null;
    _registration.requestedIdentity = null;
    _identityRearmedWhilePresenting = AnchorRegistry.instance.isPresenting(
      _registration,
    );
    if (_identityRearmedWhilePresenting) {
      // The old opening is retired silently by its own identity listener.
      // This instance's marker is consumed only by a subsequent D8 return.
      _screenReturn = false;
      return;
    }
    if (!_fetching &&
        !identical(_scheduledRegistration, _registration) &&
        ModalRoute.of(context)?.isCurrent != false) {
      _onReady();
    }
  }

  @override
  void initState() {
    super.initState();
    _registration = AnchorRegistry.instance.register(
      widget.selector,
      _anchorKey,
      _layerLink,
      overlayHost: this,
    );
    IdentityVersion.addListener(_identityChanged);
  }

  @override
  void didUpdateWidget(GravityAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selector != widget.selector) {
      AnchorRegistry.instance.unregister(
        oldWidget.selector,
        owner: _registration,
      );
      _registration = AnchorRegistry.instance.register(
        widget.selector,
        _anchorKey,
        _layerLink,
        overlayHost: this,
      );
      _ready = false;
      _hasRequestedContent = false;
      _identityRearmedWhilePresenting = false;
    }
  }

  @override
  void dispose() {
    _routeAnimation?.removeStatusListener(_routeAnimationChanged);
    _secondaryAnimation?.removeStatusListener(_routeAnimationChanged);
    IdentityVersion.removeListener(_identityChanged);
    _scrollPosition?.removeListener(_changed);
    AnchorRegistry.instance.unregister(widget.selector, owner: _registration);
    _overlays.dispose();
    super.dispose();
  }

  void _onReady() {
    if (!mounted || !_active) return;
    _ready = true;
    if (_identityRearmedWhilePresenting) {
      if (!_screenReturn || !AnchorRegistry.instance.isVisible(_registration)) {
        return;
      }
      _identityRearmedWhilePresenting = false;
    }
    if (_hasRequestedContent ||
        _fetching ||
        identical(_scheduledRegistration, _registration)) {
      return;
    }
    if (GravitySDK.instance.isPresentationLocked) {
      _hasRequestedContent = true;
      AnchorRegistry.instance.deferRequest(
        widget.selector,
        _registration,
        () {
          _hasRequestedContent = false;
          _onReady();
        },
      );
      return;
    }
    if (!AnchorRegistry.instance.claimAutomaticRequest(
      widget.selector,
      _registration,
      IdentityVersion.current,
      retrySilent:
          _screenReturn &&
          AnchorRegistry.instance.wasClosedSilently(widget.selector),
    )) {
      _hasRequestedContent =
          _registration.candidateOnlyIdentity != IdentityVersion.current;
      if (_hasRequestedContent) {
        _registration.requestedIdentity = IdentityVersion.current;
      }
      return;
    }
    _hasRequestedContent = true;
    AnchorRegistry.instance.takeSilentReturn(widget.selector);
    _screenReturn = false;
    final registration = _registration;
    final requestIdentity = IdentityVersion.current;
    final selector = widget.selector;
    _scheduledRegistration = registration;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (identical(_scheduledRegistration, registration)) {
        _scheduledRegistration = null;
      }
      if (!mounted ||
          !_active ||
          !identical(registration, _registration) ||
          ModalRoute.of(context)?.isCurrent == false) {
        if (mounted && identical(registration, _registration)) {
          _hasRequestedContent = false;
        }
        AnchorRegistry.instance.abandonRequest(
          selector,
          registration,
          requestIdentity,
        );
        return;
      }
      _fetchingRegistration = registration;
      registration.requestedIdentity = IdentityVersion.current;
      try {
        await GravitySDK.instance.fetchAnchorContent(
          context: context,
          selector: selector,
          pageContext: widget.pageContext,
        );
      } finally {
        AnchorRegistry.instance.abandonRequest(
          selector,
          registration,
          requestIdentity,
        );
        if (identical(_fetchingRegistration, registration)) {
          _fetchingRegistration = null;
        }
        if (mounted && identical(registration, _registration)) {
          _hasRequestedContent =
              registration.requestedIdentity == IdentityVersion.current;
          if (!_hasRequestedContent &&
              !_identityRearmedWhilePresenting &&
              ModalRoute.of(context)?.isCurrent != false) {
            _onReady();
          }
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void deactivate() {
    _registration.active = false;
    _active = false;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _registration.active = true;
    _active = true;
    _screenReturn = true;
  }

  @override
  void insertOverlay(Object token, WidgetBuilder builder) {
    if (mounted && _active) {
      _overlays.value = [..._overlays.value, _AnchorSlot(token, builder)];
    }
  }

  @override
  void removeOverlay(Object token) {
    if (mounted && _active) {
      _overlays.value = _overlays.value
          .where((s) => !identical(s.token, token))
          .toList();
    }
  }

  @override
  void refreshOverlay(Object token) {
    if (mounted && _active) _overlays.value = List.of(_overlays.value);
  }

  @override
  void trackOverlay(Object token) {
    refreshOverlay(token);
  }

  @override
  Widget build(BuildContext context) {
    final current = ModalRoute.isCurrentOf(context) != false;
    if (!_wasCurrent && current) _screenReturn = true;
    _wasCurrent = current;
    WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
    return ValueListenableBuilder<List<_AnchorSlot>>(
      valueListenable: _overlays,
      child: CompositedTransformTarget(
        link: _layerLink,
        child: KeyedSubtree(
          key: _anchorKey,
          child: widget.builder(context, _onReady),
        ),
      ),
      builder: (context, slots, child) => Stack(
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          child!,
          for (final slot in slots)
            Positioned.fill(
              key: ObjectKey(slot.token),
              child: _AnchorPortal(slot: slot),
            ),
        ],
      ),
    );
  }
}

class _AnchorSlot {
  _AnchorSlot(this.token, this.builder);
  final Object token;
  final WidgetBuilder builder;
}

class _AnchorPortal extends StatefulWidget {
  const _AnchorPortal({required this.slot});
  final _AnchorSlot slot;
  @override
  State<_AnchorPortal> createState() => _AnchorPortalState();
}

class _AnchorPortalState extends State<_AnchorPortal> {
  final _controller = OverlayPortalController();
  @override
  void initState() {
    super.initState();
    _controller.show();
  }

  @override
  Widget build(BuildContext context) => OverlayPortal.overlayChildLayoutBuilder(
    controller: _controller,
    overlayChildBuilder: (context, info) => widget.slot.builder(context),
    child: const SizedBox.expand(),
  );
}
