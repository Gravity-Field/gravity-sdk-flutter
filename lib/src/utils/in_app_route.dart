import 'package:flutter/widgets.dart';

/// Associates dismissal with the route containing the SDK surface.
class InAppRoute {
  static final _closing = Expando<bool>();

  static void register(BuildContext context) {
    final route = ModalRoute.of(context);
    if (route != null) _closing[route] ??= false;
  }

  static bool isOwned(BuildContext context) {
    final route = ModalRoute.of(context);
    return route != null && _closing[route] != null;
  }

  static bool canAct(BuildContext context) {
    if (!context.mounted) return false;
    final route = ModalRoute.of(context);
    return route != null &&
        _closing[route] == false &&
        route.isCurrent &&
        route.isActive &&
        route.animation?.status != AnimationStatus.reverse;
  }

  static void close(BuildContext context) {
    if (!context.mounted) return;
    final route = ModalRoute.of(context);
    if (route == null ||
        _closing[route] != false ||
        !route.isActive ||
        route.isFirst ||
        route.animation?.status == AnimationStatus.reverse) {
      return;
    }
    _closing[route] = true;
    if (route.isCurrent && !route.willHandlePopInternally) {
      route.navigator?.pop();
    } else {
      route.navigator?.removeRoute(route);
    }
  }
}
