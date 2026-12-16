/// Active SDK presentations only; host routes and inline widgets never register.
class InAppDismissal {
  static final instance = InAppDismissal();
  final _presentations = <String, InAppDismissalHandle>{};

  InAppDismissalHandle register({
    required String contentId,
    required bool Function() isOpen,
    required Future<bool> Function() close,
  }) {
    final handle = InAppDismissalHandle(contentId, isOpen, close);
    _presentations[contentId] = handle;
    return handle;
  }

  void remove(InAppDismissalHandle handle) {
    if (identical(_presentations[handle.contentId], handle)) {
      _presentations.remove(handle.contentId);
    }
  }

  Future<bool> dismiss(String contentId) async {
    final handle = _presentations[contentId];
    if (handle == null || handle.closing || !handle.isOpen()) return false;
    handle.closing = true;
    return handle.close();
  }
}

class InAppDismissalHandle {
  InAppDismissalHandle(this.contentId, this.isOpen, this.close);
  final String contentId;
  final bool Function() isOpen;
  final Future<bool> Function() close;
  bool closing = false;
}
