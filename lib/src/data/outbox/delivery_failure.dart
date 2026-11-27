import 'dart:io';

import 'package:dio/dio.dart';
import 'package:gravity_sdk/src/data/api/retry_class.dart';
import 'package:gravity_sdk/src/data/error_reporting/report_policy.dart';

/// How the outbox treats a failed delivery of a queued request.
enum DeliveryFailureKind {
  /// The request did not reach the server, or the client gave up on it
  /// (HTTP 499). TLS failures land here too, with [DeliveryFailure.isTls].
  network,

  /// The server saw the request but could not serve it: 408, 5xx, or
  /// 429/503 without a usable `Retry-After`.
  server,

  /// 429 or 503 with a usable `Retry-After`; wait
  /// [DeliveryFailure.retryAfter].
  retryAfter,

  /// A possible configuration refusal: 401, 403, 404, 407 or a redirect
  /// (3xx). A repeated refusal after another event's delivery can instead
  /// reject that entry alone.
  configuration,

  /// The server refused this request for good: any other 4xx.
  rejected,

  /// Something failed on the device: a non-network exception, a cancelled
  /// request, a response without a status. Retried like [server].
  local,
}

/// A failed delivery, classified by [classifyDeliveryFailure].
class DeliveryFailure {
  const DeliveryFailure(
    this.kind, {
    this.status,
    this.retryAfter,
    this.isTls = false,
    this.isOverload = false,
  });

  final DeliveryFailureKind kind;

  /// The HTTP status, when the server answered.
  final int? status;

  /// Set only for [DeliveryFailureKind.retryAfter], already clamped to
  /// [[minRetryAfter], [maxRetryAfter]].
  final Duration? retryAfter;

  /// The failure is a TLS handshake or certificate failure. Only set for
  /// [DeliveryFailureKind.network]; the caller reports it as a warning.
  final bool isTls;

  /// Shared backpressure (408, 429 without Retry-After, 502/503/504 and
  /// Cloudflare 520–527/530), rather than a possible failure of one event's body.
  final bool isOverload;

  @override
  String toString() =>
      'DeliveryFailure($kind, status: $status, retryAfter: $retryAfter, '
      'isTls: $isTls)';
}

/// Shortest pause a `Retry-After` header can ask for.
const Duration minRetryAfter = Duration(seconds: 1);

/// Longest pause a `Retry-After` header can ask for.
const Duration maxRetryAfter = Duration(hours: 1);

const _overloadStatuses = {408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530};

/// Classifies [error] thrown while delivering a queued request. [now] is the
/// moment the response arrived, used to resolve a `Retry-After` HTTP date.
///
/// The network branch reuses [isTlsFailure] and [classifyError], so the
/// outbox and the error reporter agree on what a network failure is.
///
/// Callers handle outbox control exceptions such as `OutboxNamespaceChanged`
/// before classifying: they are not delivery failures, and here they would
/// count as [DeliveryFailureKind.local].
DeliveryFailure classifyDeliveryFailure(Object error, {required DateTime now}) {
  if (isTlsFailure(error)) {
    return const DeliveryFailure(DeliveryFailureKind.network, isTls: true);
  }
  final retryClass = classifyError(error);
  if (retryClass == RetryClass.transient) {
    return const DeliveryFailure(DeliveryFailureKind.network);
  }
  if (error is! DioException || error.type != DioExceptionType.badResponse) {
    return const DeliveryFailure(DeliveryFailureKind.local);
  }
  final response = error.response;
  final status = response?.statusCode;
  if (status == null) return const DeliveryFailure(DeliveryFailureKind.local);
  if (status == 499) {
    return DeliveryFailure(DeliveryFailureKind.network, status: status);
  }
  if (status == 429 || status == 503) {
    final pause = _firstUsableRetryAfter(response?.headers['retry-after'], now);
    if (pause != null) {
      return DeliveryFailure(
        DeliveryFailureKind.retryAfter,
        status: status,
        retryAfter: pause,
      );
    }
  }
  if (retryClass == RetryClass.server) {
    return DeliveryFailure(
      DeliveryFailureKind.server,
      status: status,
      isOverload: _overloadStatuses.contains(status),
    );
  }
  if (status == 401 ||
      status == 403 ||
      status == 404 ||
      status == 407 ||
      (status >= 300 && status < 400)) {
    return DeliveryFailure(DeliveryFailureKind.configuration, status: status);
  }
  if (status >= 400 && status < 500) {
    return DeliveryFailure(DeliveryFailureKind.rejected, status: status);
  }
  return DeliveryFailure(DeliveryFailureKind.local, status: status);
}

/// A response may repeat `Retry-After`; the first usable value wins, and
/// none usable means no pause. `Headers.value` would throw on repeats.
Duration? _firstUsableRetryAfter(List<String>? values, DateTime now) {
  if (values == null) return null;
  for (final value in values) {
    final pause = parseRetryAfter(value, now);
    if (pause != null) return pause;
  }
  return null;
}

final _delaySeconds = RegExp(r'^\d+$');

/// Parses a `Retry-After` [header]: delay-seconds or an HTTP date. The result
/// is clamped to [[minRetryAfter], [maxRetryAfter]]. Returns null when the
/// header is missing or unusable: not a number or date, negative, or a date
/// that is not in the future. A stale date must not turn every response into
/// a 1 s pause.
Duration? parseRetryAfter(String? header, DateTime now) {
  final value = header?.trim();
  if (value == null || value.isEmpty) return null;
  if (_delaySeconds.hasMatch(value)) {
    final seconds = int.tryParse(value);
    // Too many digits for an int: far beyond the ceiling.
    if (seconds == null) return maxRetryAfter;
    return _clamp(Duration(seconds: seconds));
  }
  final DateTime date;
  try {
    date = HttpDate.parse(value);
  } on Object {
    return null;
  }
  final delay = date.difference(now);
  if (delay <= Duration.zero) return null;
  return _clamp(delay);
}

Duration _clamp(Duration delay) {
  if (delay < minRetryAfter) return minRetryAfter;
  if (delay > maxRetryAfter) return maxRetryAfter;
  return delay;
}
