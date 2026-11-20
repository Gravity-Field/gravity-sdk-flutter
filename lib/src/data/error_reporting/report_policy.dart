import 'dart:io';

import 'package:dio/dio.dart';
import 'package:gravity_sdk/src/data/api/retry_class.dart';

/// What [ErrorReporter] does with a report caused by a given error.
enum ReportVerdict {
  /// Report as the caller described it.
  send,

  /// Do not report: a network failure (sentry rule 1) or a campaign miss
  /// on `/choose` (sentry rule 2) is not an SDK error.
  skip,

  /// Report one constant TLS warning instead, which the per-launch
  /// fingerprint limit lets through once per launch (sentry rule 1).
  tlsOncePerLaunch,
}

/// Whether [error] is a failed TLS handshake or a rejected certificate,
/// thrown directly or wrapped by dio.
bool isTlsFailure(Object error) {
  if (error is TlsException) return true;
  if (error is! DioException) return false;
  return error.type == DioExceptionType.badCertificate || error.error is TlsException;
}

/// Decides whether a failure caused by [error] is worth a report. TLS is
/// checked first: dio wraps a handshake failure as an I/O error, which
/// [classifyError] would count as a network failure. HTTP 499 means the
/// client went away mid-request, a network failure too.
ReportVerdict reportVerdictFor(Object error) {
  if (isTlsFailure(error)) return ReportVerdict.tlsOncePerLaunch;
  if (classifyError(error) == RetryClass.transient) return ReportVerdict.skip;
  if (error is DioException && error.type == DioExceptionType.badResponse) {
    final status = error.response?.statusCode;
    if (status == 499) return ReportVerdict.skip;
    if (status == 404 && error.requestOptions.uri.path.endsWith('/choose')) {
      return ReportVerdict.skip;
    }
  }
  return ReportVerdict.send;
}
