import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/api/gravity_interceptor.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records what the interceptor hands on instead of completing a chain.
class _Passed extends ErrorInterceptorHandler {
  final errors = <DioException>[];

  @override
  void next(DioException error) => errors.add(error);
}

void main() {
  late List<String> sections;
  late List<Map<String, dynamic>> payloads;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.restoreUserId('interceptor-uid');
    sections = [];
    payloads = [];
    ErrorReporter.observer = (section, payload) {
      sections.add(section);
      payloads.add(payload);
    };
  });
  tearDown(() => ErrorReporter.observer = null);

  DioException failure(String url, {Map<String, dynamic>? extra}) {
    final request = RequestOptions(path: url, method: 'POST', extra: extra);
    return DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: 500),
      type: DioExceptionType.badResponse,
    );
  }

  ErrorInterceptorHandler handler() => _Passed();

  test('the section names only the path, never the scheme, host or port', () {
    final error = failure('http://127.0.0.1:8080/v2/visit?uid=secret');
    GravityInterceptor().onError(error, handler());
    expect(sections, ['Api./v2/visit']);
    expect(ErrorReporter.wasReported(error), isTrue);
  });

  test('a request whose caller reports its failure is left to the caller', () {
    final error = failure('http://127.0.0.1:8080/v2/visit', extra: {Api.callerReportsKey: true});
    GravityInterceptor().onError(error, handler());
    expect(sections, isEmpty);
    expect(ErrorReporter.wasReported(error), isFalse);
  });

  test('a URL that cannot be parsed neither throws from onError nor loses the report', () {
    final error = failure('http://[::1/v2/visit');
    expect(() => error.requestOptions.uri, throwsFormatException);
    final passed = _Passed();
    expect(() => GravityInterceptor().onError(error, passed), returnsNormally);
    expect(passed.errors, [same(error)], reason: 'the request still fails with its own error');
    expect(sections, hasLength(1));
    expect(payloads.single['message'], contains('-> 500'));
  });

  test('reportDioError survives a URL that cannot be parsed', () {
    final error = failure('http://[::1/v2/choose');
    expect(
      () => ErrorReporter.instance.reportDioError(error: error, section: 'Api.unknown'),
      returnsNormally,
    );
    expect(sections, ['Api.unknown']);
  });
}
