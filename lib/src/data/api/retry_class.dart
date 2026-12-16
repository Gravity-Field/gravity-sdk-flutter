import 'dart:io';

import 'package:dio/dio.dart';

/// How a failed request is treated by the transient retry and the outbox.
enum RetryClass {
  /// Network unavailable or unstable. Retry; attempt counters stay untouched.
  transient,

  /// The server saw the request but could not serve it (408/429/5xx).
  /// Retry; attempt counters grow.
  server,

  /// Retrying cannot help: other 4xx, parse errors, cancellations,
  /// non-network exceptions.
  permanent,
}

/// Only connection setup failures prove an event body was not delivered.
/// Send/receive timeouts and failures after connecting belong to the outbox:
/// the server may already have accepted the event.
bool canRetryEventBeforeConnection(Object error) {
  if (error is SocketException || error is TlsException) return true;
  if (error is! DioException) return false;
  if (error.requestOptions.extra[requestBodyStartedKey] == true) return false;
  return error.error is TlsException ||
      error.type == DioExceptionType.connectionTimeout ||
      error.type == DioExceptionType.connectionError;
}

/// Dio can use connectionError even after a connected socket has sent its body.
const requestBodyStartedKey = 'gravity.requestBodyStarted';

RetryClass classifyError(Object error) {
  if (error is SocketException) return RetryClass.transient;
  if (error is! DioException) return RetryClass.permanent;

  switch (error.type) {
    case DioExceptionType.connectionError:
    case DioExceptionType.connectionTimeout:
    case DioExceptionType.sendTimeout:
    case DioExceptionType.receiveTimeout:
      return RetryClass.transient;
    case DioExceptionType.badResponse:
      final status = error.response?.statusCode;
      if (status == null) return RetryClass.permanent;
      if (status == 408 || status == 429 || status >= 500) {
        return RetryClass.server;
      }
      return RetryClass.permanent;
    case DioExceptionType.cancel:
    case DioExceptionType.badCertificate:
      return RetryClass.permanent;
    case DioExceptionType.unknown:
      // A dropped connection surfaces as `unknown` wrapping an I/O error:
      // a SocketException, or an HttpException such as "connection closed
      // before full header was received" when the server vanished after
      // reading the body.
      return error.error is IOException
          ? RetryClass.transient
          : RetryClass.permanent;
    // Newer dio versions add exception types (e.g. `transformTimeout` in
    // 5.10.0). Treat anything unknown as non-retryable so the SDK keeps
    // compiling against every dio 5.x. On older dio the analyzer sees every
    // case covered, hence the ignore.
    // ignore: unreachable_switch_default
    default:
      return RetryClass.permanent;
  }
}
