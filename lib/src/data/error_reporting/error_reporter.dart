import 'dart:async';
import 'dart:io';

import 'diagnostic_url_sanitizer.dart';
import 'error_helpers.dart';
import 'report_policy.dart';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/external/user.dart';
import 'package:gravity_sdk/src/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/version.dart';

class ErrorReporter {
  ErrorReporter._();

  static final ErrorReporter instance = ErrorReporter._();

  /// Process-wide reporting setting, independent of SDK initialization.
  static bool enabled = true;

  /// Unit/widget suites disable live transport and use the send override
  /// when they need to inspect payloads or control delivery completion.
  @visibleForTesting
  static bool disableNetworkForTests = false;

  /// Receives every report that passed the rate limit, whether or not it is
  /// sent. Failures the SDK swallows on purpose are only observable here.
  @visibleForTesting
  static void Function(String section, Map<String, dynamic> payload)? observer;

  /// Takes the place of the network send, so a test can see which reports
  /// would really go out. An optional Future controls successful completion.
  /// Checked before [disableNetworkForTests].
  @visibleForTesting
  static FutureOr<void> Function(Map<String, dynamic> payload)? sendOverride;

  @visibleForTesting
  static Future<String?> Function()? readStoredUserIdForTests;

  static const String _endpoint = 'https://sdk-sentry.gravityfield.ai/error';

  /// Sends reports over HTTP to this address instead of sdk-sentry, so a test
  /// can run the real transport against a loopback server. Only used while
  /// [disableNetworkForTests] is off and there is no [sendOverride].
  @visibleForTesting
  static String? endpointForTests;
  static const int _maxErrorsPerMinute = 10;
  static const Duration _window = Duration(seconds: 60);
  static const int _maxMessageLength = 1000;
  static const int _maxStacktraceLength = 5000;

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
      sendTimeout: const Duration(seconds: 5),
    ),
  );

  final List<DateTime> _recentTimestamps = [];
  // Admitted reports whose delivery has not finished yet. Hung deliveries
  // keep their slot after their timestamps leave the window.
  int _inFlight = 0;
  // Report types admitted in this process (sentry rule 3). A type leaves only
  // when its delivery fails in a way worth retrying, so an undelivered report
  // may be sent again.
  final Set<String> _launchFingerprints = {};
  static const _identityTimeout = Duration(seconds: 3);
  Future<User>? _identityRead;
  int? _identityReadGeneration;
  Future<String>? _deviceRead;

  Future<User> _readIdentity() {
    final generation = SessionManager.instance.generation;
    if (_identityRead != null && _identityReadGeneration == generation) return _identityRead!;
    final original = SessionManager.instance.getUserAfterIdentityUpdates(
      readStoredUserId: readStoredUserIdForTests,
    );
    late final Future<User> attempt;
    attempt = original.timeout(_identityTimeout, onTimeout: () => const User()).catchError((Object error) {
      if (identical(_identityRead, attempt)) _identityRead = null;
      return const User();
    });
    _identityRead = attempt;
    _identityReadGeneration = generation;
    // Timeouts do not cancel platform reads. Share their bounded result rather
    // than enqueue another FIFO read per report; a late valid result recovers.
    original.then((user) {
      if (generation == SessionManager.instance.generation && identical(_identityRead, attempt)) {
        _identityRead = Future.value(user);
      }
    }, onError: (Object error) {
      if (identical(_identityRead, attempt)) _identityRead = null;
    }).ignore();
    return attempt;
  }

  Future<String> _readDeviceId() {
    final cached = _nonEmpty(DeviceUtils.instance.deviceIdCache);
    if (cached != null) return Future.value(cached);
    if (_deviceRead != null) return _deviceRead!;
    final original = DeviceUtils.instance.getDeviceId();
    late final Future<String> attempt;
    attempt = original.timeout(_identityTimeout, onTimeout: () => 'no-uid').catchError((Object error) {
      if (identical(_deviceRead, attempt)) _deviceRead = null;
      return 'no-uid';
    });
    _deviceRead = attempt;
    original.then((_) {}, onError: (Object error) {
      if (identical(_deviceRead, attempt)) _deviceRead = null;
    }).ignore();
    return attempt;
  }

  /// Errors already handed to [report] as a `cause`, or marked by a layer
  /// that reported them its own way ([markReported]).
  static final Expando<bool> _reported = Expando<bool>('gravity.reported');

  /// Records that [error] has been reported, so no other layer reports the
  /// same failure again (one failure, one report). [report] does this for
  /// every `cause` it is given; a layer that reports a failure without
  /// passing it as the cause (an outbox drop summary) calls this before it
  /// rethrows. The mark sits on the error object, so it travels with a
  /// rethrow but never covers another failure of the same kind. A value
  /// that cannot carry a mark (a string, a number, a record) is ignored.
  /// [report] marks a cause only once its report was admitted (or its type
  /// already went out this launch, or the policy skips it), and takes the
  /// mark back when that report is not delivered: a `const` error, which is
  /// the same object on every throw, must not go silent for the launch
  /// because its first report was cut by the per-minute limit or lost.
  static void markReported(Object error) {
    try {
      _reported[error] = true;
    } catch (_) {}
  }

  static void _unmark(Object error) {
    try {
      _reported[error] = null;
    } catch (_) {}
  }

  /// Whether [error] has already been reported by some layer; see
  /// [markReported].
  static bool wasReported(Object? error) {
    if (error == null) return false;
    try {
      return _reported[error] ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Sends at most one report per type ([fingerprintFor]) per launch: a type
  /// already admitted in this process is dropped before the rate limit. Admits
  /// at most ten attempts per minute and at most ten deliveries in flight.
  /// An attempt that fails with a network error, 408, 429 or 5xx spends budget
  /// but releases its type, so it may be retried; any other answer, 4xx
  /// included, keeps the type for the rest of the launch. Whatever the caller
  /// passes, every http(s) URL in the report loses its query, fragment and
  /// credentials before anything else sees it: those are where user ids,
  /// tokens and tracking parameters travel.
  ///
  /// [cause] is the error being reported, if any. [reportVerdictFor] decides
  /// what happens to it: network failures, HTTP 499 and 404 on `/choose` are
  /// not reported, and a TLS failure becomes one constant warning per launch.
  /// A [cause] that was already reported, by this layer or another one, is
  /// not reported again ([wasReported]). Otherwise it is marked as reported
  /// here when the policy skips it, when its type already went out this
  /// launch, or when the report is admitted; a report cut by the per-minute
  /// limit leaves it unmarked, and one whose delivery fails unmarks it.
  /// Reporting disabled at entry marks the cause and returns before policy,
  /// limits or identity lookup; nothing is buffered for later.
  /// A [cause] that is an HTTP failure adds the request (url, method, status,
  /// dio type) to `extra`, under the keys the caller passed.
  /// [onDelivered] runs only after a successful transport or test send;
  /// skipped, rate-limited and refused reports leave it uncalled.
  void report({
    required String message,
    required String level,
    required String section,
    String? stacktrace,
    Map<String, dynamic>? extra,
    Map<String, String>? tags,
    Object? cause,
    VoidCallback? onDelivered,
  }) {
    if (!enabled) {
      if (cause != null) markReported(cause);
      return;
    }
    // One failure, one report: the lowest layer that knows the context
    // reports it, and every layer above it that catches it again stays quiet.
    if (cause != null && wasReported(cause)) return;
    // No transport or test sink can consume this report. Avoid platform work
    // and timeout timers in a widget zone that is about to be disposed.
    if (disableNetworkForTests && sendOverride == null && observer == null) {
      if (cause != null) markReported(cause);
      return;
    }
    final details = cause is DioException ? {..._requestExtra(cause), ...?extra} : extra;
    final verdict = _verdictFor(cause);
    // A failure the policy handles is accounted for whatever happens next.
    if (cause != null && verdict != ReportVerdict.send) markReported(cause);
    switch (verdict) {
      case ReportVerdict.send:
        break;
      case ReportVerdict.skip:
        return;
      case ReportVerdict.tlsOncePerLaunch:
        // A constant type: the per-launch limit lets one through.
        return report(
          message: 'TLS handshake failed',
          level: 'warning',
          section: 'Network.tls',
          extra: _tlsExtra(cause!),
          tags: const {'category': 'network'},
          onDelivered: onDelivered,
        );
    }
    String? admittedFingerprint;
    try {
      final cleanSection = _sanitizeUrls(section);
      final cleanMessage = _sanitizeBounded(message, _maxMessageLength);
      final fingerprint = fingerprintFor(cleanSection, cleanMessage);
      if (_launchFingerprints.contains(fingerprint)) {
        // The launch's report of this type stands for it.
        if (cause != null) markReported(cause);
        return;
      }
      final cleanStacktrace = _sanitizeBounded(stacktrace ?? '', _maxStacktraceLength);
      final now = Clock.now();
      _recentTimestamps.removeWhere((t) => now.difference(t) >= _window);
      if (_recentTimestamps.length >= _maxErrorsPerMinute || _inFlight >= _maxErrorsPerMinute) {
        return;
      }
      _recentTimestamps.add(now);
      _inFlight++;
      _launchFingerprints.add(fingerprint);
      admittedFingerprint = fingerprint;
      if (cause != null) markReported(cause);

      final payload = {
        'message': cleanMessage,
        'level': level,
        'sec': _sanitizeUrls(GravitySDK.instance.section),
        // The endpoint answers 400 to a report without a non-empty uid. This
        // is the server uid, resolved from storage or the SDK device id on
        // cold start, never the custom id the app passed to setUser().
        'uid': SessionManager.instance.userId,
        'ses': _nonEmpty(SessionManager.instance.sessionId) ?? _nonEmpty(GravitySDK.instance.user?.ses) ?? 'no-session',
        'sdkVersion': packageVersion,
        'sdkType': 'flutter',
        'platform': Platform.operatingSystem,
        'extra': <String, dynamic>{
          for (final entry in (details ?? const <String, dynamic>{}).entries) entry.key: _sanitizeValue(entry.value),
        },
        // `sec` above is the app section of the wire contract; the part of
        // the SDK that reported goes here.
        'tags': <String, String>{
          for (final entry in (tags ?? const <String, String>{}).entries) entry.key: _sanitizeUrls(entry.value),
          'section': cleanSection,
        },
        'stacktrace': cleanStacktrace,
      };

      final delivery = _nonEmpty(payload['uid'] as String?) != null
          ? _send(cleanSection, payload, onDelivered)
          : _resolveIdentityAndSend(cleanSection, payload, onDelivered);
      void settle(bool keepType) {
        admittedFingerprint = null;
        _inFlight--;
        if (!keepType) {
          _launchFingerprints.remove(fingerprint);
          if (cause != null) _unmark(cause);
        }
      }

      if (delivery is Future<bool>) {
        delivery.then(settle, onError: (Object _) => settle(false)).ignore();
      } else {
        settle(delivery);
      }
    } catch (_) {
      final unsettled = admittedFingerprint;
      if (unsettled != null) {
        _inFlight--;
        _launchFingerprints.remove(unsettled);
        if (cause != null) _unmark(cause);
      }
    }
  }

  /// [reportVerdictFor] for [cause]; [ReportVerdict.send] when there is no
  /// cause or the policy itself fails, so a report is never lost to it.
  static ReportVerdict _verdictFor(Object? cause) {
    if (cause == null) return ReportVerdict.send;
    try {
      return reportVerdictFor(cause);
    } catch (_) {
      return ReportVerdict.send;
    }
  }

  /// Where the TLS failure happened, for the one warning of the launch. The
  /// url loses its query in [report]; the fingerprint does not include it.
  static Map<String, dynamic> _tlsExtra(Object cause) {
    if (cause is! DioException) return {'error': cause.runtimeType.toString()};
    String? url;
    try {
      url = cause.requestOptions.uri.toString();
    } catch (_) {}
    return {'url': url, 'dioType': cause.type.name};
  }

  static final RegExp _uuid = RegExp(r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}');
  static final RegExp _hexId = RegExp(r'\b(?=[0-9a-fA-F]*\d)[0-9a-fA-F]{8,}\b');
  // HTTP and arrow statuses keep their class, including an explicit `3xx`.
  static final RegExp _statusOrDigits = RegExp(r'-> ([1-5])(?:\d\d|xx)\b|\bHTTP ([1-5])(?:\d\d|xx)\b|\d+');

  /// The type of a report: the SDK section and the message with UUIDs and
  /// hex ids replaced by `<id>`, an HTTP or arrow status by its class
  /// (`HTTP 4xx`, `-> 5xx`), and every other run of digits by `#`. A lasting
  /// 400 is then not hidden behind an earlier 503, while all 5xx stay one type. Both
  /// arguments are the already sanitized section and message.
  @visibleForTesting
  static String fingerprintFor(String section, String message) => '${_normalize(section)}|${_normalize(message)}';

  static String _normalize(String text) =>
      text
          .replaceAll(_uuid, '<id>')
          .replaceAll(_hexId, '<id>')
          .replaceAllMapped(_statusOrDigits, (m) {
            if (m[1] != null) return '-> ${m[1]}xx';
            if (m[2] != null) return 'HTTP ${m[2]}xx';
            return '#';
          });

  /// Admitted reports whose delivery has not settled yet, so a test can wait
  /// for a real delivery to finish instead of sleeping.
  @visibleForTesting
  int get inFlightForTests => _inFlight;

  /// Forgets the report types sent so far, as a new launch would.
  @visibleForTesting
  void resetLaunchFingerprintsForTests() => _launchFingerprints.clear();

  /// Forgets the reports counted against the per-minute limit, for tests
  /// whose fake clock never leaves the minute earlier tests reported in.
  @visibleForTesting
  void resetRateLimitForTests() => _recentTimestamps.clear();

  static String? _nonEmpty(String? value) => value == null || value.isEmpty ? null : value;

  Future<bool> _resolveIdentityAndSend(
    String section,
    Map<String, dynamic> payload,
    VoidCallback? onDelivered,
  ) async {
    String? storedUid;
    try {
      // Join accepted identity writes without waiting for the network session:
      // this report may be describing that very initialization's failure.
      final user = await _readIdentity();
      storedUid = user.uid;
      payload['ses'] = _nonEmpty(user.ses) ?? payload['ses'];
    } catch (_) {
      // The device path can still resolve an identity from its memory cache.
    }
    var uid = _nonEmpty(storedUid);
    if (uid == null) {
      try {
        uid = await _readDeviceId();
      } catch (_) {
        // Storage failure must not prevent reporting that failure itself.
      }
    }
    payload['uid'] = _nonEmpty(uid) ?? 'no-uid';
    return _send(section, payload, onDelivered);
  }

  /// Hands [payload] to the transport. Completes with false when the attempt
  /// may be retried ([_isFinal]) and true otherwise; a failure never surfaces
  /// as an error. Disabling while an admitted report waits for identity
  /// cancels its send and releases its type, but its admission still counts
  /// against the per-minute budget.
  FutureOr<bool> _send(String cleanSection, Map<String, dynamic> payload, VoidCallback? onDelivered) {
    if (!enabled) return false;
    bool delivered([Object? _]) {
      try {
        onDelivered?.call();
      } catch (_) {
        // A caller's acknowledgement cannot undo an actual delivery.
      }
      return true;
    }

    try {
      final observe = observer;
      if (observe != null) {
        // It only watches: it may neither edit the report on its way out — nor
        // the caller's own tags and extra, which it shares — nor decide, by
        // throwing, that the report is not worth sending.
        try {
          observe(cleanSection, _readOnlyCopy(payload));
        } catch (_) {}
      }

      final send = sendOverride;
      if (send != null) {
        final completion = send(payload);
        if (completion is Future<void>) {
          return completion.then(delivered, onError: _isFinal);
        }
        return delivered();
      }
      // Nothing is sent, as nothing would fail in production: the type stays.
      if (disableNetworkForTests) return delivered();
      return _dio.post(endpointForTests ?? _endpoint, data: payload).then(delivered, onError: _isFinal);
    } catch (error) {
      return _isFinal(error);
    }
  }

  /// Whether a failed delivery is final: sdk-sentry answered a 4xx other than
  /// 408 and 429, so sending the same report again would be refused again.
  /// Network errors, 408, 429 and 5xx may be retried.
  static bool _isFinal(Object error) {
    if (error is! DioException) return false;
    final status = error.response?.statusCode;
    return status != null && status >= 400 && status < 500 && status != 408 && status != 429;
  }

  /// Reports a failed HTTP request. The message is built from the request
  /// alone: the error text and the response body may quote what the server
  /// answered, which can be anything, personal data included. The request
  /// goes to `extra` through [report].
  void reportDioError({
    required DioException error,
    required String section,
    StackTrace? stackTrace,
  }) {
    report(
      message: messageForError(error),
      level: errorLevel(error),
      section: section,
      stacktrace: stackTrace?.toString(),
      tags: {'category': categorizeError(error)},
      cause: error,
    );
  }

  /// What a report caused by [error] says about its request.
  static Map<String, dynamic> _requestExtra(DioException error) => {
    'url': _requestUrl(error.requestOptions),
    'httpMethod': error.requestOptions.method,
    'httpStatus': error.response?.statusCode,
    'dioType': error.type.name,
  };

  /// The sanitized URL of [request]. Reading [RequestOptions.uri] parses the
  /// URL and throws when it is malformed; a report must survive that.
  static String _requestUrl(RequestOptions request) {
    try {
      return _sanitizeUrls(request.uri.toString());
    } catch (_) {
      return '<invalid url>';
    }
  }

  /// HTTP exception messages may quote a response body. Describe only the
  /// request and status, including at higher layers that report it again.
  static String messageForError(Object error) {
    if (error is DioException) {
      final request = error.requestOptions;
      return 'DioException [${error.type.name}] ${request.method} ${_requestUrl(request)} -> ${error.response?.statusCode ?? 'no response'}';
    }
    return error.toString();
  }

  /// [messageForError] for a value that goes into `extra`: URLs sanitized
  /// and the length bounded the same way as a report message.
  static String boundedErrorDescription(Object error) =>
      _sanitizeBounded(messageForError(error), _maxMessageLength);

  static String _sanitizeBounded(String text, int maxLength) =>
      _truncate(DiagnosticUrlSanitizer.sanitize(text, inputBound: maxLength * 10), maxLength);

  static String _sanitizeUrls(String text) => DiagnosticUrlSanitizer.sanitize(text);

  /// A copy of [value] with [_sanitizeUrls] applied to every string in it,
  /// however deep. The caller's maps and lists are left as they were.
  static Object? _sanitizeValue(Object? value) {
    if (value is String) return _sanitizeUrls(value);
    if (value is Map) {
      return <Object?, Object?>{
        for (final entry in value.entries) entry.key: _sanitizeValue(entry.value),
      };
    }
    if (value is List) return value.map(_sanitizeValue).toList();
    return value;
  }

  /// A view of [payload] that is read-only all the way down: the nested maps
  /// and lists are the caller's own objects, so handing them out as they are
  /// would let a watcher rewrite what the app passed in.
  static Map<String, dynamic> _readOnlyCopy(Map<String, dynamic> payload) => Map<String, dynamic>.unmodifiable({
    for (final entry in payload.entries) entry.key: _readOnlyValue(entry.value),
  });

  static Object? _readOnlyValue(Object? value) {
    if (value is Map) {
      return Map<Object?, Object?>.unmodifiable({
        for (final entry in value.entries) entry.key: _readOnlyValue(entry.value),
      });
    }
    if (value is List) {
      return List<Object?>.unmodifiable(value.map(_readOnlyValue));
    }
    return value;
  }

  static String _truncate(String value, int maxLength) {
    if (value.length <= maxLength) return value;
    return '${value.substring(0, maxLength - 3)}...';
  }
}
