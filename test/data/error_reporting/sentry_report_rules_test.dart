import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  var now = DateTime(2050);
  late List<Map<String, dynamic>> sent;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.restoreUserId('rules-server');
    now = now.add(const Duration(minutes: 5));
    Clock.now = () => now;
    sent = [];
    ErrorReporter.sendOverride = sent.add;
  });
  tearDown(() {
    ErrorReporter.sendOverride = null;
    Clock.now = DateTime.now;
  });

  void report(String message, {String section = 'GravityRepo.visit'}) =>
      ErrorReporter.instance.report(message: message, level: 'error', section: section);

  test('sentry rule 3: N identical failures produce at most one report per launch', () {
    for (var i = 0; i < 5; i++) {
      report('Timeout after ${5000 + i} ms on 7f3a9c2e1b$i');
    }
    expect(sent, hasLength(1));
  });

  test('sentry rule 3: ids and numbers do not split a type', () {
    report('Session 3f2b9c1d-0a4e-4b8f-9c3d-1e2f3a4b5c6d expired');
    report('Session 9a8b7c6d-1111-4222-8333-444455556666 expired');
    report('Session 0123abcd-ABCD-4ef0-9abc-def012345678 expired');
    expect(sent, hasLength(1));
  });

  test('sentry rule 3: different sections are different types', () {
    report('Same failure', section: 'A');
    report('Same failure', section: 'B');
    expect(sent, hasLength(2));
    expect([for (final p in sent) (p['tags'] as Map)['section']], ['A', 'B']);
  });

  test('sentry rule 3: a failed delivery frees the fingerprint', () {
    var attempts = 0;
    ErrorReporter.sendOverride = (payload) {
      attempts++;
      if (attempts == 1) throw StateError('sdk-sentry unreachable');
      sent.add(payload);
    };
    report('Delivery failed once');
    report('Delivery failed once');
    expect(attempts, 2);
    expect(sent, hasLength(1));
    report('Delivery failed once');
    expect(attempts, 2, reason: 'the delivered type stays suppressed');
  });

  DioException sentryAnswer(int status) {
    final request = RequestOptions(path: 'https://sdk-sentry.gravityfield.ai/error');
    return DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: status),
      type: DioExceptionType.badResponse,
    );
  }

  test('sentry rule 3: a 400 from sdk-sentry is final for the launch', () {
    var attempts = 0;
    ErrorReporter.sendOverride = (_) {
      attempts++;
      throw sentryAnswer(400);
    };
    report('Rejected report');
    report('Rejected report');
    expect(attempts, 1);
  });

  test('sentry rule 3: a 503 from sdk-sentry lets the same type be sent again', () {
    var attempts = 0;
    ErrorReporter.sendOverride = (payload) {
      attempts++;
      if (attempts == 1) throw sentryAnswer(503);
      sent.add(payload);
    };
    report('Retried report');
    report('Retried report');
    expect(attempts, 2);
    expect(sent, hasLength(1));
  });

  test('sentry rule 3: an HTTP status class splits types, its digits do not', () {
    const request = 'DioException [badResponse] POST https://api.gravityfield.ai/event';
    report('$request -> 503');
    report('$request -> 502');
    report('$request -> 400');
    expect([for (final p in sent) p['message']], ['$request -> 503', '$request -> 400']);
  });

  test('sentry rule 3: an hour later the same type is still suppressed in this launch', () {
    report('Config pause 401');
    now = now.add(const Duration(hours: 1));
    report('Config pause 403');
    expect(sent, hasLength(1));
  });

  test('fingerprintFor normalizes digits and hex ids', () {
    expect(
      ErrorReporter.fingerprintFor(
        'Api.http://127.0.0.1:5555/event',
        'DioException [badResponse] POST http://127.0.0.1:5555/event -> 503',
      ),
      'Api.http://#.#.#.#:#/event|DioException [badResponse] POST http://#.#.#.#:#/event -> 5xx',
    );
    expect(ErrorReporter.fingerprintFor('s', 'id 3f2b9c1d-0a4e-4b8f-9c3d-1e2f3a4b5c6d'), 's|id <id>');
    expect(ErrorReporter.fingerprintFor('s', 'GET /x -> 400'), 's|GET /x -> 4xx');
    expect(ErrorReporter.fingerprintFor('s', 'GET /x -> no response'), 's|GET /x -> no response');
  });
}
