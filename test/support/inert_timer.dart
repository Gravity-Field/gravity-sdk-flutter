import 'dart:async';

/// A timer that never fires: delivery in these tests is driven by
/// flushQueue(), so a backoff pause only has to exist, not to elapse.
class InertTimer implements Timer {
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;
}
