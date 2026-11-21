/// Single time source for the SDK. Tests override [now] to control time.
class Clock {
  Clock._();

  static DateTime Function() now = DateTime.now;
}

/// The earliest wall-clock time taken as real. A device without a clock
/// battery (TV boxes, cheap tablets) boots at 1970 or 2000 and keeps that
/// date until the network sets it: a time read before then is no time to
/// stamp, clamp or measure against.
final minPlausibleWallClock = DateTime.utc(2026, 1, 1);

/// Whether [time] is past [minPlausibleWallClock], i.e. the clock that gave
/// it was set.
bool isPlausibleWallClock(DateTime time) => !time.isBefore(minPlausibleWallClock);
