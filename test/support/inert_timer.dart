import 'dart:async';

import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';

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

/// For [OutboxDispatcher.paceTimerFactory]: the queue's pacing wait is
/// over in the next microtask, while pauses keep the test's own timers.
/// Tests that drain several entries with one flush need it: with a timer
/// that never fires the drain would wait for the pace forever.
Timer immediatePaceTimer(Duration delay, void Function() callback) {
  final timer = _ImmediateTimer();
  scheduleMicrotask(() {
    if (!timer._active) return;
    timer._active = false;
    callback();
  });
  return timer;
}

class _ImmediateTimer implements Timer {
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;
}
