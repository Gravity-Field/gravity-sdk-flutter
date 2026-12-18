import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/rendering.dart' show RenderOffstage;
import '../../utils/logger.dart';
import '../../utils/identity_version.dart';

abstract class AnchorOverlayHost {
  void insertOverlay(Object token, WidgetBuilder builder);
  void removeOverlay(Object token);
  void refreshOverlay(Object token);
  void trackOverlay(Object token);
}

class AnchorData {
  final GlobalKey key;
  final LayerLink layerLink;
  bool active = true;
  int? requestedIdentity;
  int? userClosedIdentity;
  int? candidateOnlyIdentity;
  final WeakReference<AnchorOverlayHost>? _overlayHost;
  AnchorOverlayHost? get overlayHost => _overlayHost?.target;

  AnchorData({
    required this.key,
    required this.layerLink,
    AnchorOverlayHost? overlayHost,
  }) : _overlayHost = overlayHost == null ? null : WeakReference(overlayHost);
}

class AnchorRegistry {
  AnchorRegistry._();
  static final AnchorRegistry instance = AnchorRegistry._();

  final Map<String, List<AnchorData>> _anchors = {};
  final _silent = <String>{};
  final _requests = <String, Map<(AnchorData, int), int>>{};
  final _presentations =
      <String, Map<Object, (AnchorData, int, bool Function()?)>>{};
  final _waitingResponses = <String, Map<Object, (int, bool Function()?)>>{};
  final _visibilityListeners = <VoidCallback>{};
  Expando<_ScaffoldBars> _barCache = Expando();
  final _scheduledBarLookups = <ScaffoldState>{};
  void addVisibilityListener(VoidCallback listener) =>
      _visibilityListeners.add(listener);
  void removeVisibilityListener(VoidCallback listener) =>
      _visibilityListeners.remove(listener);
  void notifyVisibilityChanged() {
    for (final listener in List.of(_visibilityListeners)) {
      listener();
    }
  }

  void retainWaitingResponse(
    String selector,
    Object token,
    int identity, {
    bool Function()? isValid,
  }) {
    (_waitingResponses[selector] ??= {})[token] = (identity, isValid);
  }

  void releaseWaitingResponse(String selector, Object token) {
    final claim = _waitingResponses[selector]?[token];
    final invalid = claim?.$1 == IdentityVersion.current && claim?.$2?.call() == false;
    _waitingResponses[selector]?.remove(token);
    if (_waitingResponses[selector]?.isEmpty == true) {
      _waitingResponses.remove(selector);
    }
    if (invalid) _rearmIdleCandidates(selector, IdentityVersion.current);
  }

  final _deferred = <String, Map<AnchorData, VoidCallback>>{};

  void deferRequest(String selector, AnchorData owner, VoidCallback request) {
    if (!contains(selector, owner)) return;
    if (_deferred[selector]?.containsKey(owner) != true &&
        LoggerManager.instance.isInitialized) {
      talker.info(
        'Presentation is locked, deferred anchor request for selector $selector',
      );
    }
    (_deferred[selector] ??= {})[owner] = request;
  }

  void resumeDeferredRequests({String? selector}) {
    for (final entry in List.of(_deferred.entries)) {
      if (selector != null && entry.key != selector) continue;
      for (final owner in _anchors[entry.key] ?? <AnchorData>[]) {
        final request = entry.value[owner];
        if (request == null || !isVisible(owner)) continue;
        // Several ready registrations with one selector share one /choose.
        _deferred.remove(entry.key);
        request();
        break;
      }
    }
  }

  void closedSilently(String selector) => _silent.add(selector);
  bool wasClosedSilently(String selector) => _silent.contains(selector);
  bool takeSilentReturn(String selector) => _silent.remove(selector);
  bool claimAutomaticRequest(
    String selector,
    AnchorData owner,
    int identity, {
    bool retrySilent = false,
  }) {
    var invalidated = false;
    _waitingResponses[selector]?.removeWhere((_, claim) {
      final invalid = claim.$1 == identity && claim.$2?.call() == false;
      invalidated = invalidated || invalid;
      return invalid;
    });
    _presentations[selector]?.removeWhere((_, claim) {
      final invalid = claim.$2 == identity && claim.$3?.call() == false;
      invalidated = invalidated || invalid;
      return invalid;
    });
    if (invalidated) _rearmIdleCandidates(selector, identity);
    if (owner.userClosedIdentity == identity) return false;
    if (retrySilent) owner.candidateOnlyIdentity = null;
    if (owner.candidateOnlyIdentity == identity) return false;
    if (_isBusy(selector, identity)) {
      owner.candidateOnlyIdentity = identity;
      return false;
    }
    noteRequest(selector, owner, identity);
    return true;
  }

  bool _isBusy(String selector, int identity) {
    final busyRequest =
        _requests[selector]?.keys.any(
          (key) => key.$2 == identity && contains(selector, key.$1),
        ) ==
        true;
    final busyPresentation =
        _presentations[selector]?.values.any(
          (key) =>
              key.$2 == identity &&
              key.$3?.call() != false &&
              contains(selector, key.$1),
        ) ==
        true;
    return busyRequest ||
        busyPresentation ||
        _waitingResponses[selector]?.values.any(
              (waiting) =>
                  waiting.$1 == identity && waiting.$2?.call() != false,
            ) ==
            true;
  }

  void _rearmIdleCandidates(String selector, int identity) {
    if (_isBusy(selector, identity)) return;
    for (final owner in _anchors[selector] ?? <AnchorData>[]) {
      if (owner.candidateOnlyIdentity == identity) {
        owner.candidateOnlyIdentity = null;
      }
    }
  }

  void noteRequest(String selector, AnchorData owner, int identity) {
    final requests = _requests[selector] ??= {};
    final key = (owner, identity);
    requests[key] = (requests[key] ?? 0) + 1;
  }

  void abandonRequest(String selector, AnchorData owner, int identity) {
    final requests = _requests[selector];
    final key = (owner, identity);
    final count = requests?[key] ?? 0;
    if (count > 1) {
      requests![key] = count - 1;
    } else {
      requests?.remove(key);
    }
    if (requests?.isEmpty == true) _requests.remove(selector);
  }

  void retainPresentation(
    String selector,
    Object token,
    AnchorData? owner,
    int identity, {
    bool Function()? isValid,
  }) {
    if (owner != null) {
      (_presentations[selector] ??= {})[token] = (owner, identity, isValid);
    }
  }

  void releasePresentation(String selector, Object token) {
    final claim = _presentations[selector]?[token];
    _presentations[selector]?.remove(token);
    if (_presentations[selector]?.isEmpty == true) {
      _presentations.remove(selector);
    }
    if (claim?.$2 == IdentityVersion.current && claim?.$3?.call() == false) {
      _rearmIdleCandidates(selector, IdentityVersion.current);
    }
  }

  /// Includes a bound response awaiting its first stable frame and a hidden
  /// presentation. Identity listeners ask before the old opening is retired.
  bool isPresenting(AnchorData owner) => _presentations.values.any(
    (presentations) =>
        presentations.values.any((value) => identical(value.$1, owner)),
  );

  bool contains(String selector, AnchorData? owner) =>
      _anchors[selector]?.contains(owner) == true;

  AnchorData register(
    String selector,
    GlobalKey key,
    LayerLink layerLink, {
    AnchorOverlayHost? overlayHost,
  }) {
    final data = AnchorData(
      key: key,
      layerLink: layerLink,
      overlayHost: overlayHost,
    );
    if (_isBusy(selector, IdentityVersion.current)) {
      data.candidateOnlyIdentity = IdentityVersion.current;
    }
    (_anchors[selector] ??= []).add(data);
    return data;
  }

  void unregister(String selector, {AnchorData? owner}) {
    if (owner == null) {
      _anchors.remove(selector);
      _presentations.remove(selector);
      _deferred.remove(selector);
    } else {
      _anchors[selector]?.remove(owner);
      _requests[selector]?.removeWhere((key, _) => identical(key.$1, owner));
      _presentations[selector]?.removeWhere(
        (_, value) => identical(value.$1, owner),
      );
      _deferred[selector]?.remove(owner);
      if (_deferred[selector]?.isEmpty == true) _deferred.remove(selector);
      if (_anchors[selector]?.isEmpty == true) _anchors.remove(selector);
    }
    if (!_anchors.containsKey(selector)) _requests.remove(selector);
    scheduleMicrotask(notifyVisibilityChanged);
  }

  AnchorData? requestOwner(String selector, BuildContext context) {
    for (final owner in _anchors[selector] ?? <AnchorData>[]) {
      var within = identical(owner.key.currentContext, context);
      owner.key.currentContext?.visitAncestorElements((element) {
        if (identical(element, context)) within = true;
        return !within;
      });
      if (within) return owner;
    }
    return getAnchorData(selector);
  }

  AnchorData? bindingOwner(
    String selector,
    AnchorData? requester,
    int identity,
  ) {
    bool eligible(AnchorData owner) =>
        contains(selector, owner) &&
        owner.userClosedIdentity != identity &&
        isVisible(owner);
    if (requester != null && eligible(requester)) return requester;
    for (final owner in _anchors[selector] ?? <AnchorData>[]) {
      if (eligible(owner)) return owner;
    }
    return null;
  }

  AnchorData? getAnchorData(String selector) {
    final registrations = _anchors[selector];
    if (registrations == null) return null;
    for (final data in registrations) {
      if (isVisible(data)) return data;
    }
    return registrations.firstOrNull;
  }

  Rect? rectOf(
    AnchorData? data, {
    RenderBox? relativeTo,
    bool clipped = false,
  }) {
    final object = data?.key.currentContext?.findRenderObject();
    if (object is! RenderBox || !object.attached || !object.hasSize) {
      return null;
    }
    Rect rect = MatrixUtils.transformRect(
      object.getTransformTo(relativeTo),
      Offset.zero & object.size,
    );
    if (!rect.isFinite) return null;
    if (clipped) {
      RenderObject child = object;
      RenderObject? parent = child.parent;
      while (parent != null && parent != relativeTo) {
        if (parent is RenderOffstage && parent.offstage) return Rect.zero;
        final clip = parent.describeApproximatePaintClip(child);
        if (clip != null) {
          rect = rect.intersect(
            MatrixUtils.transformRect(parent.getTransformTo(relativeTo), clip),
          );
        }
        child = parent;
        parent = child.parent;
      }
      final area = visibleAreaFor(data!, relativeTo: relativeTo);
      if (area != null) rect = rect.intersect(area);
    }
    return rect;
  }

  @visibleForTesting
  int debugBarTreeWalks = 0;

  Rect? visibleAreaFor(AnchorData data, {RenderBox? relativeTo}) {
    final context = data.key.currentContext;
    if (context == null) return null;
    final media = MediaQueryData.fromView(View.of(context));
    var area = Rect.fromLTRB(
      media.padding.left,
      media.padding.top,
      media.size.width - media.padding.right,
      media.size.height -
          (media.viewInsets.bottom > media.padding.bottom
              ? media.viewInsets.bottom
              : media.padding.bottom),
    );
    context.visitAncestorElements((element) {
      if (element is StatefulElement && element.state is ScaffoldState) {
        final scaffold = element.state as ScaffoldState;
        final route = ModalRoute.of(context);
        var cached = _barCache[scaffold];
        if (cached == null || !cached.matches(scaffold, route)) {
          if (SchedulerBinding.instance.schedulerPhase ==
              SchedulerPhase.persistentCallbacks) {
            if (_scheduledBarLookups.add(scaffold)) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                _scheduledBarLookups.remove(scaffold);
                if (!element.mounted) return;
                debugBarTreeWalks++;
                _barCache[scaffold] = _ScaffoldBars(element, scaffold, route);
                notifyVisibilityChanged();
              });
            }
          } else {
            debugBarTreeWalks++;
            cached = _ScaffoldBars(element, scaffold, route);
            _barCache[scaffold] = cached;
          }
        }
        final top = cached?.top.rect;
        final bottom = cached?.bottom.rect;
        if (top != null && top.overlaps(area)) {
          area = Rect.fromLTRB(
            area.left,
            top.bottom.clamp(area.top, area.bottom),
            area.right,
            area.bottom,
          );
        }
        if (bottom != null && bottom.overlaps(area)) {
          area = Rect.fromLTRB(
            area.left,
            area.top,
            area.right,
            bottom.top.clamp(area.top, area.bottom),
          );
        }
      }
      return true;
    });
    if (relativeTo == null) return area;
    return MatrixUtils.transformRect(
      Matrix4.inverted(relativeTo.getTransformTo(null)),
      area,
    );
  }

  bool isVisible(AnchorData data) {
    final context = data.key.currentContext;
    if (!data.active ||
        context == null ||
        ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    final full = rectOf(data);
    final visible = rectOf(data, clipped: true);
    return full != null &&
        visible != null &&
        full.width > 0 &&
        full.height > 0 &&
        visible.width > 0 &&
        visible.height > 0 &&
        visible.width * visible.height >= full.width * full.height * .5;
  }

  LayerLink? getLayerLink(String selector) {
    return getAnchorData(selector)?.layerLink;
  }

  GlobalKey? getKey(String selector) {
    return getAnchorData(selector)?.key;
  }

  RenderBox? getRenderBox(String selector) {
    final key = getAnchorData(selector)?.key;
    final context = key?.currentContext;
    if (context == null) return null;
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox) {
      return renderObject;
    }
    return null;
  }

  Rect? getAnchorRect(String selector, {RenderBox? relativeTo}) {
    final renderBox = getRenderBox(selector);
    if (renderBox == null || !renderBox.attached || !renderBox.hasSize) {
      return null;
    }

    if (relativeTo != null) {
      RenderObject? ancestor = renderBox;
      while (ancestor != null && !identical(ancestor, relativeTo)) {
        ancestor = ancestor.parent;
      }
      if (ancestor == null) return null;
    }
    final position = renderBox.localToGlobal(Offset.zero, ancestor: relativeTo);
    if (!position.dx.isFinite || !position.dy.isFinite) return null;
    final size = renderBox.size;

    return Rect.fromLTWH(position.dx, position.dy, size.width, size.height);
  }

  Size? getAnchorSize(String selector) {
    final renderBox = getRenderBox(selector);
    if (renderBox == null || !renderBox.attached || !renderBox.hasSize) {
      return null;
    }
    return renderBox.size;
  }

  bool hasAnchor(String selector) {
    return _anchors.containsKey(selector);
  }

  void clear() {
    _anchors.clear();
    _silent.clear();
    _requests.clear();
    _presentations.clear();
    _deferred.clear();
    _waitingResponses.clear();
    _barCache = Expando();
    _scheduledBarLookups.clear();
  }
}

class _ScaffoldBars {
  _ScaffoldBars(Element element, ScaffoldState scaffold, this.route)
    : appBar = scaffold.widget.appBar,
      navigationBar = scaffold.widget.bottomNavigationBar,
      current = route?.isCurrent {
    void visit(Element child) {
      if (identical(child.widget, appBar)) {
        top.element = child;
        return;
      }
      if (identical(child.widget, navigationBar)) {
        bottom.element = child;
        return;
      }
      if ((appBar == null || top.element != null) &&
          (navigationBar == null || bottom.element != null)) {
        return;
      }
      child.visitChildElements(visit);
    }

    element.visitChildElements(visit);
  }
  final Widget? appBar, navigationBar;
  final ModalRoute<dynamic>? route;
  final bool? current;
  final top = _BarGeometry(), bottom = _BarGeometry();
  bool matches(ScaffoldState scaffold, ModalRoute<dynamic>? nextRoute) =>
      identical(appBar, scaffold.widget.appBar) &&
      identical(navigationBar, scaffold.widget.bottomNavigationBar) &&
      identical(route, nextRoute) &&
      current == nextRoute?.isCurrent &&
      (appBar == null || top.element?.mounted == true) &&
      (navigationBar == null || bottom.element?.mounted == true);
}

class _BarGeometry {
  Element? element;
  RenderBox? _box;
  Size? _size;
  Matrix4? _transform;
  Rect? _rect;
  Rect? get rect {
    if (element?.mounted != true) return null;
    final box = element!.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    final transform = box.getTransformTo(null);
    if (!identical(_box, box) || _size != box.size || _transform != transform) {
      _box = box;
      _size = box.size;
      _transform = transform;
      _rect = MatrixUtils.transformRect(transform, Offset.zero & box.size);
    }
    return _rect;
  }
}
