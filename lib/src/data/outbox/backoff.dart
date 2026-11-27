/// Pause schedules between outbox drain attempts.
class Backoff {
  Backoff._();

  /// After a network failure: the request never reached the server.
  static const List<Duration> networkSchedule = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  /// After a server failure (408, 5xx, 429 without `Retry-After`) or a local
  /// exception: the server is given more room to recover.
  static const List<Duration> serverSchedule = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 15),
    Duration(minutes: 30),
  ];

  /// Longest server pause, jitter included.
  static const Duration serverCap = Duration(minutes: 30);

  /// After 401, 403, 404, 407 or a redirect on `/event`, until another
  /// event's delivery shows that a repeatedly refused entry can be dropped.
  static const List<Duration> configurationSchedule = [
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 15),
    Duration(minutes: 30),
    Duration(hours: 1),
  ];

  /// Longest configuration pause, jitter included.
  static const Duration configurationCap = Duration(hours: 1);

  /// How long another `/event` delivery is evidence of a working setup.
  static const Duration evidenceWindow = Duration(minutes: 10);

  /// Delay for the given 0-based [level] of [schedule], capped at its last
  /// entry, with ±20% jitter driven by [random] in `[0, 1)`, then capped at
  /// [cap] when given.
  static Duration delayFor(
    int level, {
    required double random,
    List<Duration> schedule = networkSchedule,
    Duration? cap,
  }) {
    final base = schedule[level.clamp(0, schedule.length - 1)];
    final factor = 0.8 + 0.4 * random;
    final delay = Duration(microseconds: (base.inMicroseconds * factor).round());
    return cap != null && delay > cap ? cap : delay;
  }
}
