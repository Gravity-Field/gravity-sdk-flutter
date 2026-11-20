import 'package:dio/dio.dart';

/// The `category` tag of a report caused by [error].
String categorizeError(Object error) {
  if (error is DioException) return 'network';
  if (error is TypeError || error is FormatException) return 'parsing';
  return 'unknown';
}

/// The level of a report caused by [error]: an HTTP error answer is a
/// warning, any other failure an error. The one rule for every layer, the
/// interceptor's [ErrorReporter.reportDioError] included.
String errorLevel(Object error) {
  if (error is DioException) {
    return error.type == DioExceptionType.badResponse ? 'warning' : 'error';
  }
  return 'error';
}
