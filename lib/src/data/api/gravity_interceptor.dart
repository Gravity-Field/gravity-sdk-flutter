import 'package:dio/dio.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/gravity_sdk.dart';

class GravityInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final apiKey = GravitySDK.instance.apiKey;
    options.headers.putIfAbsent('Authorization', () => 'Bearer $apiKey');
    super.onRequest(options, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    // A failed /event is reported by GravityRepo.event unless it went to
    // the queue; failures of deferred requests are summarised by the outbox
    // dispatcher (drop summaries and per-incident reports), not one by one.
    if (err.requestOptions.extra[Api.queueReportsKey] == true) {
      return super.onError(err, handler);
    }
    ErrorReporter.instance.reportDioError(
      error: err,
      section: 'Api.${err.requestOptions.path}',
    );
    super.onError(err, handler);
  }
}
