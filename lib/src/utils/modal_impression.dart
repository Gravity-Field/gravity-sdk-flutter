import 'dart:async';

import 'package:flutter/widgets.dart';
import 'identity_version.dart';
import 'product_impression_ledger.dart';

/// One flag for every detector, close callback and step in one opening.
class ModalImpression {
  final productImpressions = ProductImpressionLedger();
  ModalImpression({
    required this.onVisible,
    this.onUnshownClose,
    this.isValid,
    this.isValidWhileAttached,
    this.onAttached,
    this.onDetached,
    this.onWaiting,
  });
  final Future<void> Function() onVisible;
  final VoidCallback? onUnshownClose;
  final VoidCallback? onAttached;
  final VoidCallback? onDetached;
  final VoidCallback? onWaiting;
  void protectWhileWaiting() {
    if (!_closed) onWaiting?.call();
  }

  static final _presentationListeners = <VoidCallback>{};
  static void addPresentationListener(VoidCallback listener) =>
      _presentationListeners.add(listener);
  static void removePresentationListener(VoidCallback listener) =>
      _presentationListeners.remove(listener);
  final bool Function()? isValid;
  // Attached snackbars outlive screen reservations, but never user changes.
  final bool Function()? isValidWhileAttached;
  final _identity = IdentityVersion.current;
  bool _fired = false;
  bool _closed = false;
  bool _stepTransition = false;
  int _attachment = 0;
  VoidCallback? _confirmExplicitClose;
  VoidCallback? _onUnattachedStepClose;

  // Live route protection is independent of WRIMP persistence and its timeout.
  // One in-app at a time: a step reuses this opening, while any other opening
  // of a modal, fullscreen or bottom sheet is skipped until it closes.
  static final _presentations = <String, ModalImpression>{};
  String? _presentationKey;
  WeakReference<NavigatorState>? _presentationNavigator;

  static void _releaseInvalidUnattachedPresentations() {
    for (final opening in List.of(_presentations.values)) {
      if (opening._attachment == 0 && !opening.valid) opening.closed();
    }
  }

  /// A modal, fullscreen or bottom sheet opened by the SDK is still mounted.
  static bool get hasLivePresentation {
    _releaseInvalidUnattachedPresentations();
    _presentations.removeWhere(
      (_, opening) => opening._presentationNavigator?.target?.mounted != true,
    );
    return _presentations.isNotEmpty;
  }

  bool claimPresentation(String campaignId, NavigatorState navigator) {
    if (_closed) return false;
    _releaseInvalidUnattachedPresentations();
    // A Navigator can be disposed before the route builder ever mounts, so
    // neither ModalAppearance.dispose nor the route's popped future may run.
    _presentations.removeWhere(
      (_, opening) => opening._presentationNavigator?.target?.mounted != true,
    );
    final key = campaignId;
    if (_presentations.values.any((owner) => !identical(owner, this))) {
      return false;
    }
    final previous = _presentationKey;
    if (previous != null &&
        previous != key &&
        identical(_presentations[previous], this)) {
      _presentations.remove(previous);
    }
    _presentationKey = key;
    _presentationNavigator = WeakReference(navigator);
    _presentations[key] = this;
    return true;
  }

  /// Not yet attached to any route or snackbar: a new opening, not a step.
  bool get isNewOpening =>
      _attachment == 0 && _presentationKey == null && !_fired;

  bool get fired => _fired;
  bool get valid =>
      (_attachment > 0 ? isValidWhileAttached ?? isValid : isValid)?.call() !=
      false;

  /// A delivered showing no longer owns its reservation; its steps then need only the same user.
  bool get canContinue =>
      valid || (_fired && _identity == IdentityVersion.current);
  bool get closedBeforeAppearance => _closed && !_fired;
  bool get active =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void appeared() {
    if (_closed || !active || !valid) return;
    _fire();
  }

  void explicitClose() {
    if (!_closed && !_fired && active && valid) _confirmExplicitClose?.call();
  }

  void _fire() {
    if (_fired) return;
    _fired = true; // Synchronous: no callback can race persistence.
    unawaited(onVisible());
  }

  void beginStep({VoidCallback? onUnattachedClose}) {
    _stepTransition = true;
    _onUnattachedStepClose = onUnattachedClose;
  }

  // The old route has been dismissed. Its disposal must not close the new
  // attempt, even if that attempt fails or closes before its first build.
  void endStepTransition() {
    if (!_stepTransition) return;
    _stepTransition = false;
    _confirmExplicitClose = null;
    _attachment++;
  }

  int attach({VoidCallback? confirmClose}) {
    _confirmExplicitClose = confirmClose;
    _stepTransition = false;
    _onUnattachedStepClose = null;
    onAttached?.call();
    return ++_attachment;
  }

  // A tooltip can lose its provisional anchor before its first attachment.
  // Keep the campaign reservation, but let FIFO presentations use the surface.
  void releaseUnattachedPresentation() {
    if (_attachment != 0 || _fired || _closed) return;
    final key = _presentationKey;
    if (key == null || !identical(_presentations[key], this)) return;
    _presentations.remove(key);
    _presentationKey = null;
    _presentationNavigator = null;
    scheduleMicrotask(() {
      for (final listener in List.of(_presentationListeners)) {
        listener();
      }
    });
  }

  void closed({int? attachment}) {
    if (attachment != null && attachment != _attachment) return;
    if (_stepTransition || _closed) return;
    _closed = true;
    final key = _presentationKey;
    var released = false;
    if (key != null && identical(_presentations[key], this)) {
      _presentations.remove(key);
      released = true;
    }
    _confirmExplicitClose = null;
    onDetached?.call();
    if (!_fired) onUnshownClose?.call();
    final onUnattachedClose = _onUnattachedStepClose;
    _onUnattachedStepClose = null;
    onUnattachedClose?.call();
    if (released && _presentationListeners.isNotEmpty) {
      scheduleMicrotask(() {
        for (final listener in List.of(_presentationListeners)) {
          listener();
        }
      });
    }
  }
}

class ModalImpressionScope extends InheritedWidget {
  const ModalImpressionScope({
    super.key,
    required this.impression,
    required super.child,
  });
  final ModalImpression impression;
  static ModalImpression? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ModalImpressionScope>()?.impression;
  @override
  bool updateShouldNotify(ModalImpressionScope oldWidget) =>
      impression != oldWidget.impression;
}
