import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/outbox/backoff.dart';

void main() {
  test('network schedule is 5s, 15s, 45s, 2m, 5m, 15m', () {
    expect(Backoff.networkSchedule, const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 45),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
    ]);
  });

  test('server schedule is 5s, 15s, 45s, 2m, 5m, 15m, 30m with a 30m cap', () {
    expect(Backoff.serverSchedule, const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 45),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 30),
    ]);
    expect(Backoff.serverCap, const Duration(minutes: 30));
  });

  test(
    'random 0.5 yields the base delay; levels beyond the schedule cap at 15m',
    () {
      expect(Backoff.delayFor(0, random: 0.5), const Duration(seconds: 5));
      expect(Backoff.delayFor(3, random: 0.5), const Duration(minutes: 2));
      expect(Backoff.delayFor(5, random: 0.5), const Duration(minutes: 15));
      expect(Backoff.delayFor(42, random: 0.5), const Duration(minutes: 15));
    },
  );

  test('server delays reach 30m and the cap holds after jitter', () {
    expect(
      Backoff.delayFor(6, random: 0.5, schedule: Backoff.serverSchedule, cap: Backoff.serverCap),
      const Duration(minutes: 30),
    );
    expect(
      Backoff.delayFor(42, random: 0.999999, schedule: Backoff.serverSchedule, cap: Backoff.serverCap),
      const Duration(minutes: 30),
    );
    expect(
      Backoff.delayFor(42, random: 0.0, schedule: Backoff.serverSchedule, cap: Backoff.serverCap),
      const Duration(minutes: 24),
    );
  });

  test('configuration schedule is 1m, 2m, 5m, 15m, 30m, 1h with a 1h cap that holds after jitter', () {
    expect(Backoff.configurationSchedule, const [
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 30),
      Duration(hours: 1),
    ]);
    expect(Backoff.configurationCap, const Duration(hours: 1));
    expect(
      Backoff.delayFor(42, random: 0.999999, schedule: Backoff.configurationSchedule, cap: Backoff.configurationCap),
      const Duration(hours: 1),
    );
  });

  test('jitter stays within ±20%', () {
    expect(Backoff.delayFor(0, random: 0.0), const Duration(seconds: 4));
    final upper = Backoff.delayFor(0, random: 0.999999);
    expect(upper, greaterThan(const Duration(seconds: 5)));
    expect(upper, lessThanOrEqualTo(const Duration(seconds: 6)));
  });

  test('negative level is treated as 0', () {
    expect(Backoff.delayFor(-3, random: 0.5), const Duration(seconds: 5));
  });
}
