import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/api/gravity_interceptor.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CancelledAdapter implements HttpClientAdapter {
  final bool timeout;
  _CancelledAdapter(this.timeout);
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    throw DioException.requestCancelled(
      requestOptions: options,
      reason: timeout
          ? DioException.receiveTimeout(
              timeout: const Duration(seconds: 5),
              requestOptions: options,
            )
          : 'host cancelled SECRET',
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final reports = <Map<String, dynamic>>[];
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await SessionManager.instance.restoreUserId('diagnostic-device');
    ErrorReporter.disableNetworkForTests = true;
  });
  setUp(() {
    reports.clear();
    ErrorReporter.sendOverride = reports.add;
  });
  tearDown(() {
    ErrorReporter.sendOverride = null;
  });
  for (final timeout in [true, false]) {
    test(
      'diagnostics classify ${timeout ? 'deadline cancellation as receiveTimeout' : 'host cancellation as cancel'}',
      () async {
        final client = Dio()..httpClientAdapter = _CancelledAdapter(timeout);
        client.interceptors.add(GravityInterceptor());
        try {
          await expectLater(
            client.get(
              'http://127.0.0.1/${timeout ? 'timeout' : 'cancel'}?token=SECRET',
            ),
            throwsA(
              isA<DioException>().having(
                (e) => e.type,
                'transport type',
                DioExceptionType.cancel,
              ),
            ),
          );
          if (timeout) {
            expect(
              reports,
              isEmpty,
              reason: 'main suppresses transient network diagnostics',
            );
            return;
          }
          expect(reports, hasLength(1));
          expect(
            reports.single['extra']['dioType'],
            timeout ? 'receiveTimeout' : 'cancel',
          );
          expect(
            reports.single['message'],
            contains('[${timeout ? 'receiveTimeout' : 'cancel'}]'),
          );
          expect(reports.single.toString(), isNot(contains('SECRET')));
        } finally {
          client.close(force: true);
        }
      },
    );
  }
}
