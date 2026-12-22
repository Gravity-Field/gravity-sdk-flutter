import 'dart:async';
import 'package:flutter/widgets.dart';

import 'in_app_dismissal.dart';

/// Associates dismissal with the route containing the SDK surface.
class InAppRoute {
  static final _closing = Expando<bool>();

  static void register(BuildContext context, String contentId) {
    final route = ModalRoute.of(context);
    if (route == null || _closing[route] != null) return;
    _closing[route] = false;
    final handle = InAppDismissal.instance.register(
      contentId: contentId,
      isOpen: () => _canClose(route),
      close: () async {
        final navigator = route.navigator!;
        // ignore: deprecated_member_use
        final tickers = TickerMode.getNotifier(navigator.context);
        final hidden = Completer<void>();
        void changed() {
          if (!tickers.value && !hidden.isCompleted) hidden.complete();
        }
        tickers.addListener(changed);
        try {
          _close(route);
          changed();
          await Future.any([route.completed, hidden.future]);
          return true;
        } finally {
          tickers.removeListener(changed);
        }
      },
    );
    // Completes however the route goes away, host removal included.
    route.completed.whenComplete(() => InAppDismissal.instance.remove(handle));
  }

  static bool isOwned(BuildContext context) {
    final route = ModalRoute.of(context);
    return route != null && _closing[route] != null;
  }

  /// A toast route of the app lies above the window without covering it.
  static bool canAct(BuildContext context) {
    if (!context.mounted) return false;
    final route = ModalRoute.of(context);
    return route != null &&
        _closing[route] == false &&
        route.isActive &&
        route.animation?.status != AnimationStatus.reverse;
  }

  static void close(BuildContext context) {
    if (!context.mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && _canClose(route)) _close(route);
  }

  static bool _canClose(ModalRoute<dynamic> route) =>
      _closing[route] == false &&
      route.isActive &&
      !route.isFirst &&
      route.animation?.status != AnimationStatus.reverse;

  static void _close(ModalRoute<dynamic> route) {
    _closing[route] = true;
    final navigator = route.navigator!;
    // A popped route leaves only after its animation, which never ends while
    // the whole navigator is covered.
    if (route.isCurrent &&
        !route.willHandlePopInternally &&
        animationsRun(navigator.context)) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }
}
