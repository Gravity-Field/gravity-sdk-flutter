import 'package:flutter/widgets.dart';

/// False on a covered screen, where a closing animation would never end.
bool animationsRun(BuildContext context) =>
    // Its replacement is missing from the minimum supported Flutter.
    // ignore: deprecated_member_use
    TickerMode.getNotifier(context).value;

/// Active SDK presentations only; host routes and inline widgets never register.
class InAppDismissal {
  static final instance = InAppDismissal();
  final _presentations = <String, InAppDismissalHandle>{};

  InAppDismissalHandle register({
    required String contentId,
    required bool Function() isOpen,
    required Future<bool> Function() close,
    VoidCallback? onReplace,
  }) {
    final handle = InAppDismissalHandle(contentId, isOpen, close, onReplace: onReplace);
    _presentations[contentId] = handle;
    return handle;
  }

  void remove(InAppDismissalHandle handle) {
    if (identical(_presentations[handle.contentId], handle)) {
      _presentations.remove(handle.contentId);
    }
  }

  VoidCallback? replacementFor(String contentId) => _presentations[contentId]?.onReplace;

  /// Keeps the window past its display time until the returned callback runs.
  VoidCallback? hold(String contentId) => _presentations[contentId]?._hold();

  bool isOpen(String contentId) {
    final handle = _presentations[contentId];
    return handle != null && !handle.closing && handle.isOpen();
  }

  Future<bool> dismiss(String contentId) async {
    final handle = _presentations[contentId];
    if (handle == null || handle.closing || !handle.isOpen()) return false;
    handle.closing = true;
    return handle.close();
  }
}

class InAppDismissalHandle {
  InAppDismissalHandle(this.contentId, this.isOpen, this.close, {this.onReplace});
  final VoidCallback? onReplace;
  final String contentId;
  final bool Function() isOpen;
  final Future<bool> Function() close;
  bool closing = false;
  int _holds = 0;
  VoidCallback? _expired;

  VoidCallback _hold() {
    _holds++;
    return () {
      if (--_holds > 0) return;
      final expired = _expired;
      _expired = null;
      expired?.call();
    };
  }

  /// The end of the display time is not a refusal: a step being prepared still opens.
  void expire(VoidCallback close) => _holds > 0 ? _expired = close : close();
}
