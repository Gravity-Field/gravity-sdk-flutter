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

  /// A safety net, not the reporter: every request [Api] makes carries
  /// [Api.callerReportsKey], because the layer that awaits it (GravityRepo,
  /// the outbox dispatcher) knows what the failure means and reports it
  /// once. A request without that key has nobody above it to report it, so
  /// it is reported here, and the mark [ErrorReporter.report] puts on the
  /// error keeps any layer that does catch it from reporting it again.
  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    // A deadline cancels the socket with a timeout as its reason. Keep the
    // timeout classification for diagnostics and Dio's cancellation flow.
    final cause = err.error;
    final reported =
        err.type == DioExceptionType.cancel &&
            cause is DioException &&
            cause.type == DioExceptionType.receiveTimeout
        ? cause
        : err;
    if (err.requestOptions.extra[Api.callerReportsKey] != true) {
      try {
        ErrorReporter.instance.reportDioError(error: reported, section: sectionFor(err.requestOptions));
      } catch (_) {
        // Diagnostics must never change what the request answers.
      }
    }
    super.onError(err, handler);
  }

  /// `Api.` and the path alone: the URL is the full address, and its scheme,
  /// host and port would split one endpoint into a report type per proxy.
  static String sectionFor(RequestOptions request) {
    try {
      return 'Api.${request.uri.path}';
    } catch (_) {
      return 'Api.<invalid url>';
    }
  }
}
