import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_helpers.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/error_reporting/report_policy.dart';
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

  test('HTTP status wording keeps redirect, client and server classes as distinct report types', () {
    for (final status in ['3xx', '301', '307', '401', '403', '503', '502']) {
      report('Delivery failed: HTTP $status');
    }
    expect(sent.map((p) => p['message']), [
      'Delivery failed: HTTP 3xx',
      'Delivery failed: HTTP 401',
      'Delivery failed: HTTP 503',
    ]);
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
    expect(ErrorReporter.fingerprintFor('s', 'HTTP 401 after 20 ms -> 503'), 's|HTTP 4xx after # ms -> 5xx');
    expect(ErrorReporter.fingerprintFor('s', 'HTTP 3xx -> 3xx'), 's|HTTP 3xx -> 3xx');
  });

  DioException dio(DioExceptionType type, {Object? error, String path = 'https://api.gravityfield.ai/v2/visit'}) =>
      DioException(requestOptions: RequestOptions(path: path), type: type, error: error);

  DioException dioStatus(int status, {String path = 'https://api.gravityfield.ai/v2/visit'}) {
    final request = RequestOptions(path: path);
    return DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: status),
      type: DioExceptionType.badResponse,
    );
  }

  group('reportVerdictFor', () {
    final cases = <String, (Object, ReportVerdict)>{
      'SocketException': (const SocketException('x'), ReportVerdict.skip),
      'connectionError': (dio(DioExceptionType.connectionError), ReportVerdict.skip),
      'connectionTimeout': (dio(DioExceptionType.connectionTimeout), ReportVerdict.skip),
      'sendTimeout': (dio(DioExceptionType.sendTimeout), ReportVerdict.skip),
      'receiveTimeout': (dio(DioExceptionType.receiveTimeout), ReportVerdict.skip),
      'unknown wrapping HttpException': (
        dio(DioExceptionType.unknown, error: const HttpException('Connection closed')),
        ReportVerdict.skip,
      ),
      'HTTP 499': (dioStatus(499), ReportVerdict.skip),
      'HTTP 404 on /v2/choose': (
        dioStatus(404, path: 'https://api.gravityfield.ai/v2/choose'),
        ReportVerdict.skip,
      ),
      'HTTP 404 on /v2/event': (
        dioStatus(404, path: 'https://api.gravityfield.ai/v2/event'),
        ReportVerdict.send,
      ),
      'HTTP 500 on /v2/choose': (
        dioStatus(500, path: 'https://api.gravityfield.ai/v2/choose'),
        ReportVerdict.send,
      ),
      'badCertificate': (dio(DioExceptionType.badCertificate), ReportVerdict.tlsOncePerLaunch),
      'unknown wrapping HandshakeException': (
        dio(DioExceptionType.unknown, error: const HandshakeException('bad')),
        ReportVerdict.tlsOncePerLaunch,
      ),
      'HandshakeException': (const HandshakeException('bad'), ReportVerdict.tlsOncePerLaunch),
      'StateError': (StateError('x'), ReportVerdict.send),
    };
    for (final MapEntry(key: name, value: (error, verdict)) in cases.entries) {
      test('$name -> ${verdict.name}', () => expect(reportVerdictFor(error), verdict));
    }
  });

  test('isTlsFailure recognises TLS directly, wrapped and as badCertificate', () {
    expect(isTlsFailure(const HandshakeException('x')), isTrue);
    expect(isTlsFailure(const TlsException('x')), isTrue);
    expect(isTlsFailure(dio(DioExceptionType.unknown, error: const TlsException('x'))), isTrue);
    expect(isTlsFailure(dio(DioExceptionType.badCertificate)), isTrue);
    expect(isTlsFailure(const SocketException('x')), isFalse);
    expect(isTlsFailure(dio(DioExceptionType.connectionError)), isFalse);
  });

  test('sentry rule 1: network failures are never reported', () {
    for (final e in [
      dio(DioExceptionType.unknown, error: const SocketException('x')),
      dio(DioExceptionType.connectionError),
      dio(DioExceptionType.receiveTimeout),
      dioStatus(499),
    ]) {
      ErrorReporter.instance.reportDioError(error: e, section: 'Api./v2/visit');
    }
    ErrorReporter.instance.report(
      message: 'SocketException: x',
      level: 'error',
      section: 'GravityRepo.visit',
      cause: const SocketException('x'),
    );
    expect(sent, isEmpty);
  });

  test('sentry rule 1: TLS failures send one warning per launch', () {
    for (var i = 0; i < 3; i++) {
      ErrorReporter.instance.reportDioError(
        error: dio(DioExceptionType.badCertificate, path: 'https://api.gravityfield.ai/v2/choose?i=$i'),
        section: 'Api./v2/choose',
      );
    }
    for (var i = 0; i < 2; i++) {
      ErrorReporter.instance.report(
        message: 'handshake $i',
        level: 'error',
        section: 'GravityRepo.visit',
        cause: dio(DioExceptionType.unknown, error: const HandshakeException('bad')),
      );
    }
    final report = sent.single;
    expect(report['message'], 'TLS handshake failed');
    expect(report['level'], 'warning');
    expect(report['tags'], {'category': 'network', 'section': 'Network.tls'});
    expect(report['extra'], {'url': 'https://api.gravityfield.ai/v2/choose', 'dioType': 'badCertificate'});
  });

  test('a policy that throws does not drop the report', () {
    // A 404 makes the policy read requestOptions.uri, which this path breaks.
    final broken = dioStatus(404, path: 'http://[::1/choose');
    expect(() => reportVerdictFor(broken), throwsFormatException);
    expect(
      () => ErrorReporter.instance.report(
        message: 'broken request',
        level: 'warning',
        section: 'GravityRepo._executeChooseBatch',
        cause: broken,
      ),
      returnsNormally,
    );
    expect(sent.single['message'], 'broken request');
  });

  test('sentry rule 2: 404 on /choose is not reported', () {
    ErrorReporter.instance.reportDioError(
      error: dioStatus(404, path: 'https://api.gravityfield.ai/v2/choose'),
      section: 'Api./v2/choose',
    );
    expect(sent, isEmpty);
  });

  test('sentry rule 2: 404 on another endpoint is still reported', () {
    ErrorReporter.instance.reportDioError(
      error: dioStatus(404, path: 'https://api.gravityfield.ai/v2/visit'),
      section: 'Api./v2/visit',
    );
    expect(sent, hasLength(1));
  });

  test('a report without a cause is sent as before', () {
    report('Plain failure');
    expect(sent, hasLength(1));
  });

  group('one failure, one report', () {
    test('an error reported by one layer is not reported again by another', () {
      final error = dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit');
      ErrorReporter.instance.report(message: 'repo', level: 'warning', section: 'GravityRepo.visit', cause: error);
      ErrorReporter.instance.report(message: 'facade', level: 'warning', section: 'GravitySDK.trackView', cause: error);
      expect(sent, hasLength(1));
      expect((sent.single['tags'] as Map)['section'], 'GravityRepo.visit');
    });

    test('the mark holds when the first report was cut by the per-launch limit', () {
      final first = dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit');
      final second = dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit');
      ErrorReporter.instance.report(message: 'repo', level: 'warning', section: 'GravityRepo.visit', cause: first);
      ErrorReporter.instance.report(message: 'repo', level: 'warning', section: 'GravityRepo.visit', cause: second);
      ErrorReporter.instance.report(message: 'facade', level: 'warning', section: 'GravitySDK.trackView', cause: second);
      expect(sent, hasLength(1), reason: 'the type is already known; the facade adds no second one');
    });

    test('a const error cut by the per-minute limit is reported once the window has passed', () {
      ErrorReporter.instance.resetRateLimitForTests();
      for (var i = 0; i < 10; i++) {
        report('Filler', section: 'Filler${String.fromCharCode(65 + i)}');
      }
      const error = FormatException('Modal impression fingerprint missing');
      ErrorReporter.instance.report(message: 'const', level: 'error', section: 'Const.cause', cause: error);
      expect(sent, hasLength(10));

      now = now.add(const Duration(seconds: 61));
      ErrorReporter.instance.report(message: 'const', level: 'error', section: 'Const.cause', cause: error);
      expect(sent, hasLength(11));
      expect((sent.last['tags'] as Map)['section'], 'Const.cause');
    });

    test('a const error whose report was not delivered is reported again', () {
      var attempts = 0;
      ErrorReporter.sendOverride = (payload) {
        attempts++;
        if (attempts == 1) throw StateError('sdk-sentry unreachable');
        sent.add(payload);
      };
      const error = FormatException('Invalid modal impression entry');
      ErrorReporter.instance.report(message: 'const', level: 'error', section: 'Const.undelivered', cause: error);
      ErrorReporter.instance.report(message: 'const', level: 'error', section: 'Const.undelivered', cause: error);
      expect(attempts, 2);
      expect(sent, hasLength(1));
    });

    test('a skipped network failure is not reported by a higher layer either', () {
      final error = dio(DioExceptionType.connectionError);
      ErrorReporter.instance.report(message: 'repo', level: 'error', section: 'GravityRepo.visit', cause: error);
      ErrorReporter.instance.report(message: 'facade', level: 'error', section: 'GravitySDK.trackView', cause: error);
      expect(sent, isEmpty);
      expect(ErrorReporter.wasReported(error), isTrue);
    });

    test('an error marked by a layer that reported it its own way is not reported again', () {
      final error = dioStatus(400, path: 'https://api.gravityfield.ai/v2/event');
      ErrorReporter.markReported(error);
      ErrorReporter.instance.report(message: 'facade', level: 'warning', section: 'GravitySDK.trackView', cause: error);
      expect(sent, isEmpty);
    });

    test('another error of the same kind is still reported', () {
      ErrorReporter.markReported(dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit'));
      ErrorReporter.instance.report(
        message: 'repo',
        level: 'warning',
        section: 'GravityRepo.visit',
        cause: dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit'),
      );
      expect(sent, hasLength(1));
    });

    test('a cause that cannot carry a mark is reported every time it is passed', () {
      expect(() => ErrorReporter.markReported('text'), returnsNormally);
      expect(ErrorReporter.wasReported('text'), isFalse);
      ErrorReporter.instance.report(message: 'a', level: 'error', section: 'A', cause: 'text');
      ErrorReporter.instance.report(message: 'b', level: 'error', section: 'B', cause: 'text');
      expect(sent, hasLength(2));
    });

    test('reports caused by an HTTP failure carry the request in extra, caller keys first', () {
      ErrorReporter.instance.report(
        message: 'repo',
        level: 'warning',
        section: 'GravityRepo.triggerEventUrls',
        extra: {'url': 'https://pixel.example/p?uid=1'},
        cause: dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit?uid=2'),
      );
      expect(sent.single['extra'], {
        'url': 'https://pixel.example/p',
        'httpMethod': 'GET',
        'httpStatus': 500,
        'dioType': 'badResponse',
      });
    });
  });

  test('reportDioError uses the shared error level', () {
    final failures = [
      dioStatus(500, path: 'https://api.gravityfield.ai/v2/visit'),
      dio(DioExceptionType.unknown, error: StateError('x')),
    ];
    for (final (i, e) in failures.indexed) {
      ErrorReporter.instance.reportDioError(error: e, section: 'Api./v2/x$i');
    }
    expect([for (final p in sent) p['level']], [for (final e in failures) errorLevel(e)]);
    expect([for (final p in sent) p['level']], ['warning', 'error']);
  });
}
