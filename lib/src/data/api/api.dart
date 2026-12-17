import 'package:talker/talker.dart' as talker_lib;
import 'dart:convert';

import 'package:dio/dio.dart' hide Options;
import 'package:dio/dio.dart' as dio show Options;
import 'package:flutter/foundation.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/gravity_interceptor.dart';
import 'package:gravity_sdk/src/data/api/retry_class.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:gravity_sdk/src/utils/time_format.dart';
import 'package:gravity_sdk/src/data/error_reporting/diagnostic_url_sanitizer.dart';

import 'content_ids_response.dart';

class Api {
  final _dio = Dio();
  static const _requestTimeout = Duration(seconds: 5);

  /// Set to `true` in [RequestOptions.extra] of every request this class
  /// makes: its caller reports the failure, so [GravityInterceptor] does
  /// not. GravityRepo reports a failed `/visit`, `/choose`, online `/event`
  /// (unless it went to the queue) and tracking URL with the context only it
  /// has; the outbox dispatcher reports what happens to queued deliveries.
  /// A request reported by both would reach Sentry twice for one failure.
  static const String callerReportsKey = 'gravity.callerReports';

  static final dio.Options _callerReports = dio.Options(extra: const {callerReportsKey: true});

  /// The JSON object of a 2xx answer. Dio decodes the body only when the
  /// answer says it is JSON; without that Content-Type it hands over the
  /// text, which is decoded here. Anything that is not a JSON object is a
  /// [FormatException] that does not quote the body: the decoder's own one
  /// does, and the body may carry personal data into an error report. Each
  /// one is a new object, so marking one as reported marks no other.
  static Map<String, dynamic> _jsonObject(Object? data) {
    Object? decoded = data;
    if (data is String) {
      try {
        decoded = jsonDecode(data);
      } on FormatException {
        throw FormatException('Response body of ${data.length} characters is not JSON');
      }
    }
    if (decoded is Map<String, dynamic>) return decoded;
    throw FormatException('Expected a JSON object, got ${decoded.runtimeType}');
  }

  String get baseUrl => GravitySDK.instance.proxyUrl ?? 'https://evs-01.gravityfield.ai/v2';

  /// Pauses between transient retry attempts. An empty list disables retries.
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
  ];

  /// Pause used between retries; tests replace it to avoid real waits.
  @visibleForTesting
  static Future<void> Function(Duration delay) sleep = (delay) =>
      Future<void>.delayed(delay);

  /// Fired after every successful online request (event/visit/choose).
  /// The outbox treats it as a "network is back" signal.
  static void Function()? onRequestSucceeded;

  /// Runs [send], retrying transient and server failures per [retryDelays]
  /// while the next pause still fits into the retry budget — by default
  /// [GravitySDK.staleContentTimeout], the time a response stays worth
  /// acting on. [budget] overrides it for call sites with their own limit.
  ///
  /// [stopRetry] is asked before every repeat and again after its pause: it
  /// reports that repeating became pointless (the queue this request belongs
  /// to was cleared meanwhile), and the last error goes to the caller as it
  /// is. The first attempt is never held back by it.
  ///
  /// With [retryServerErrors] false only network failures are repeated: a
  /// 408, 429 or 5xx goes to the caller after the first attempt.
  ///
  /// The caller reports only the error it receives. When a 408, 429 or 5xx
  /// was repeated and the call then succeeded, or ended in a network failure
  /// (which is never reported), that server error would reach nobody: it is
  /// reported here, once, as a warning ([_reportRepeatedServerError]).
  Future<T> _withRetry<T>(
    Future<T> Function() send, {
    bool signalSuccess = true,
    bool retry = true,
    bool retryServerErrors = true,
    bool Function(Object error)? retryIf,
    Duration? budget,
    bool Function()? stopRetry,
  }) async {
    final deadline = Clock.now().add(budget ?? GravitySDK.instance.staleContentTimeout);
    var attempt = 0;
    // The first 408, 429 or 5xx that was repeated, until it is reported.
    Object? serverError;
    StackTrace? serverTrace;
    while (true) {
      final T result;
      try {
        result = await send();
      } catch (error, stackTrace) {
        final retryClass = classifyError(error);
        bool giveUp() {
          if (!retry || (stopRetry != null && stopRetry())) return true;
          if (retryClass == RetryClass.permanent) return true;
          if (retryIf != null && !retryIf(error)) return true;
          if (retryClass == RetryClass.server && !retryServerErrors) { return true; }
          if (attempt >= retryDelays.length) return true;
          return Clock.now().add(retryDelays[attempt]).isAfter(deadline);
        }

        if (giveUp()) {
          // A last error of its own kind is the caller's to report.
          if (retryClass == RetryClass.transient && serverError != null) {
            _reportRepeatedServerError(serverError, serverTrace);
          }
          rethrow;
        }
        if (retryClass == RetryClass.server && serverError == null) {
          serverError = error;
          serverTrace = stackTrace;
        }
        final delay = retryDelays[attempt];
        attempt++;
        await sleep(delay);
        // The pause is a suspension point of its own: what makes the repeat
        // pointless may happen inside it.
        if (stopRetry != null && stopRetry()) {
          if (retryClass == RetryClass.transient && serverError != null) {
            _reportRepeatedServerError(serverError, serverTrace);
          }
          rethrow;
        }
        continue;
      }
      if (serverError != null) { _reportRepeatedServerError(serverError, serverTrace); }
      // Outside the retry try/catch on purpose: a listener that throws must
      // never turn a delivered request into a failure, nor make it re-send.
      if (signalSuccess) {
        try {
          onRequestSucceeded?.call();
        } catch (_) {}
      }
      return result;
    }
  }

  /// A server error the call got past (see [_withRetry]): a warning under
  /// the interceptor's section for the path, limited by the per-launch
  /// fingerprint and marked as reported like any other cause.
  static void _reportRepeatedServerError(Object error, StackTrace? stackTrace) {
    try {
      if (error is DioException) {
        ErrorReporter.instance.reportDioError(
          error: error,
          section: GravityInterceptor.sectionFor(error.requestOptions),
          stackTrace: stackTrace,
        );
      }
    } catch (_) {
      // Diagnostics must never change what the request answers.
    }
  }

  /// A total deadline for one HTTP attempt, including upload and response body.
  /// Phase timeouts alone restart while receiving chunks. Cancel the transport
  /// too, so a timed-out attempt cannot continue alongside its retry.
  Future<Response<T>> _send<T>(
    String url, {
    Object? data,
    dio.Options? options,
    String method = 'POST',
  }) {
    final cancellation = CancelToken();
    return _dio
        .request<T>(
          url,
          data: data,
          options: (options ?? dio.Options()).copyWith(method: method),
          cancelToken: cancellation,
          onSendProgress: (sent, total) {
            if (sent > 0) {
              cancellation.requestOptions?.extra[requestBodyStartedKey] = true;
            }
          },
        )
        .timeout(
          _requestTimeout,
          onTimeout: () {
            final error = DioException.receiveTimeout(
              timeout: _requestTimeout,
              requestOptions:
                  cancellation.requestOptions ?? RequestOptions(path: url),
            );
            cancellation.cancel(error);
            // Preserve transient classification rather than exposing a cancellation.
            throw error;
          },
        );
  }

  Api() {
    _dio.options
      ..connectTimeout = _requestTimeout
      ..receiveTimeout = _requestTimeout
      ..sendTimeout = _requestTimeout
      ..receiveDataWhenStatusError = true;

    _dio.interceptors.add(GravityInterceptor());

    if (kDebugMode) {
      _dio.interceptors.add(_SafeHttpLogger());
    }
  }

  Future<ContentResponse> chooseByCampaignId({
    required String campaignId,
    User? user,
    required PageContext context,
    required Options options,
    required ContentSettings contentSettings,
    List<RtRule>? rules,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': [
        {
          'campaignId': campaignId,
          'option': contentSettings.toJson(),
          if (rules != null) 'rules': rules.map((r) => r.toJson()).toList(),
        },
      ],
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    return ContentResponse.fromJson(_jsonObject(response.data));
  }

  Future<ContentResponse> chooseBySelector({
    required String selector,
    User? user,
    String? templateId,
    required PageContext context,
    required Options options,
    required ContentSettings contentSettings,
    List<RtRule>? rules,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': [
        {
          'selector': selector,
          'option': contentSettings.toJson(),
          if (rules != null) 'rules': rules.map((r) => r.toJson()).toList(),
        },
      ],
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    return ContentResponse.fromJson(_jsonObject(response.data));
  }

  Future<ContentResponse> chooseByGroup({
    required String group,
    User? user,
    required PageContext context,
    required Options options,
    required ContentSettings contentSettings,
    List<RtRule>? rules,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': [
        {
          'group': group,
          'option': contentSettings.toJson(),
          if (rules != null) 'rules': rules.map((r) => r.toJson()).toList(),
        },
      ],
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    return ContentResponse.fromJson(_jsonObject(response.data));
  }

  Future<ContentResponse> chooseBatch({
    required List<Map<String, dynamic>> dataArray,
    User? user,
    required PageContext context,
    required Options options,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': dataArray,
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    return ContentResponse.fromJson(_jsonObject(response.data));
  }

  Future<CampaignIdsResponse> visit(
    User? user, PageContext context, Options options, {
    String? apiKey, String? section, String? address,
  }) async {
    final capturedKey = apiKey ?? GravitySDK.instance.apiKey;
    final capturedSection = section ?? GravitySDK.instance.section;
    final capturedAddress = address ?? baseUrl;
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': capturedSection,
      'device': device.toJson(),
      'type': 'screenview',
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$capturedAddress/visit', data: data, options: _eventOptions(capturedKey)),
    );
    return CampaignIdsResponse.fromJson(_jsonObject(response.data));
  }

  /// Builds the `/event` body exactly as it goes over the wire, as plain JSON.
  /// Events without their own `eventTime` get [now] (UTC, RFC 3339) — the
  /// moment the caller raised the event, which may be well before this runs
  /// when the call waited for the session.
  Future<Map<String, dynamic>> buildEventBody(
    List<TriggerEvent> events,
    User? user,
    PageContext context,
    Options options, {
    DateTime? now,
    String? section,
  }) async {
    final capturedSection = section ?? GravitySDK.instance.section;
    final device = await DeviceUtils.instance.getDevice();
    final eventTime = formatEventTime(now ?? Clock.now());

    final raw = {
      'sec': capturedSection,
      'device': device.toJson(),
      'data': [
        for (final event in events)
          () {
            final json = event.toJson();
            return {
              ...json,
              if (json['eventTime'] == null) 'eventTime': eventTime,
            };
          }(),
      ],
      'user': user?.toJson() ?? <String, dynamic>{},
      // Only top-level null keys are dropped; /visit and /choose keep them.
      'ctx': {...context.toJson()}..removeWhere((_, v) => v == null),
      'options': options.toJson(),
    };
    // Normalise nested objects (e.g. CartItem) into plain maps so the body can
    // be persisted and compared byte-for-byte with what Dio sends.
    return jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
  }

  /// Sends a body produced by [buildEventBody]. Only connection setup
  /// failures retry in place. Once delivery is uncertain, the outbox waits
  /// for its network pause; a 408, 429 or 5xx keeps its server pause.
  /// [apiKey], when given, is sent instead of the current one.
  ///
  /// Any 2xx is a delivery: the body is read here, not by Dio (see
  /// [postDeferredEvent]). Returns null when the body is empty or cannot be
  /// read; the latter sends one warning per launch.
  Future<CampaignIdsResponse?> postEventBody(
    Map<String, dynamic> body, {
    bool Function()? stopRetry,
    String? apiKey,
  }) async {
    final response = await _withRetry(
      () => _send<String>(
        '$baseUrl/event',
        data: body,
        options: _eventOptions(apiKey).copyWith(responseType: ResponseType.plain),
      ),
      retryServerErrors: false,
      retryIf: canRetryEventBeforeConnection,
      stopRetry: stopRetry,
    );
    return _readEventAnswer(
      response,
      message: 'Online /event response unreadable',
      section: 'Api.event',
    );
  }

  /// Sends a queued `/event` body for the outbox: no retry at all (the outbox
  /// has its own pauses) and no success signal (it would re-trigger the
  /// outbox). Any 2xx is a delivery: the body is read here, not by Dio, so
  /// one that is not JSON, or not the expected JSON, cannot turn a delivered
  /// event into a failure. Returns the user of the answer, or null when the
  /// body is empty (a 204) or cannot be read; the latter sends one warning
  /// per launch. Its section is `OutboxDispatcher.response` because only the
  /// outbox calls this method: the warning is about the queue's delivery.
  /// [apiKey], when given, is sent instead of the current one.
  Future<User?> postDeferredEvent(Map<String, dynamic> body, {String? apiKey}) async {
    final response = await _withRetry(
      () => _send<String>(
        '$baseUrl/event',
        data: body,
        options: _eventOptions(apiKey).copyWith(responseType: ResponseType.plain),
      ),
      signalSuccess: false,
      retry: false,
    );
    return _readEventAnswer(
      response,
      message: 'Deferred /event response unreadable',
      section: 'OutboxDispatcher.response',
    )?.serverUser;
  }

  /// The answer of a delivered `/event`, or null when there is nothing to
  /// read (an empty body) or it cannot be read, which sends one warning per
  /// launch ([message] carries no detail, so the type is constant).
  static CampaignIdsResponse? _readEventAnswer(
    Response<String> response, {
    required String message,
    required String section,
  }) {
    final text = response.data;
    // Nothing to read is not an unreadable answer.
    if (text == null || text.trim().isEmpty) return null;
    try {
      return CampaignIdsResponse.fromJson(_jsonObject(text));
    } catch (error, stackTrace) {
      ErrorReporter.instance.report(
        message: message,
        level: 'warning',
        section: section,
        stacktrace: stackTrace.toString(),
        tags: const {'category': 'delivery'},
        extra: {'status': response.statusCode, 'error': error.runtimeType.toString()},
      );
      return null;
    }
  }

  static dio.Options _eventOptions(String? apiKey) => apiKey == null
      ? _callerReports
      : _callerReports.copyWith(headers: {'Authorization': 'Bearer $apiKey'});

  Future<void> triggerEventUrl(
    String url, {
    bool deferred = false,
    String? apiKey,
  }) async {
    await _withRetry(
      () => _send(
        url,
        method: 'GET',
        options: dio.Options(
          headers: apiKey == null ? null : {'Authorization': 'Bearer $apiKey'},
          // Online, GravityRepo.triggerEventUrls reports the failure; deferred,
          // the outbox dispatcher does.
          extra: const {callerReportsKey: true},
        ),
      ),
      signalSuccess: false,
      retry: !deferred,
      budget: const Duration(seconds: 10),
    );
  }

  Future<(ContentResponse, Map<String, dynamic>)> chooseByCampaignIdWithDetails({
    required String campaignId,
    User? user,
    required PageContext context,
    required Options options,
    required ContentSettings contentSettings,
    List<RtRule>? rules,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': [
        {
          'campaignId': campaignId,
          'option': contentSettings.toJson(),
          if (rules != null) 'rules': rules.map((r) => r.toJson()).toList(),
        },
      ],
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    final json = _jsonObject(response.data);
    return (ContentResponse.fromJson(json), json);
  }

  Future<(ContentResponse, Map<String, dynamic>)> chooseBySelectorWithDetails({
    required String selector,
    User? user,
    required PageContext context,
    required Options options,
    required ContentSettings contentSettings,
    List<RtRule>? rules,
  }) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'data': [
        {
          'selector': selector,
          'option': contentSettings.toJson(),
          if (rules != null) 'rules': rules.map((r) => r.toJson()).toList(),
        },
      ],
      'device': device.toJson(),
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _send('$baseUrl/choose', data: data, options: _callerReports),
    );
    final json = _jsonObject(response.data);
    return (ContentResponse.fromJson(json), json);
  }
}


// Store only safe strings in Talker history. Logging copies of Dio objects
// would still retain raw URLs, headers and response bodies in diagnostics.
class _SafeHttpLogger extends Interceptor {
  _SafeHttpLogger() {
    talker.settings.registerKeys([
      talker_lib.TalkerKey.httpRequest,
      talker_lib.TalkerKey.httpResponse,
      talker_lib.TalkerKey.httpError,
    ]);
  }

  void _write(RequestOptions request, {int? status, DioExceptionType? failure}) {
    try {
      final endpoint = DiagnosticUrlSanitizer.sanitize(request.uri.toString());
      if (status == 404 && request.uri.path.endsWith('/choose')) {
        final body = request.data;
        final items = body is Map ? body['data'] : null;
        final targets = <String>[
          if (items is List)
            for (final item in items)
              if (item is Map)
                for (final key in const ['selector', 'campaignId', 'group'])
                  if (item[key] is String)
                    '$key ${DiagnosticUrlSanitizer.sanitize(item[key] as String)}',
        ];
        final target = targets.isEmpty ? '' : ' for ${targets.join(', ')}';
        talker.logCustom(talker_lib.TalkerLog('No campaign$target (HTTP 404)',
            key: talker_lib.TalkerKey.httpResponse, logLevel: talker_lib.LogLevel.info));
        return;
      }
      final result = status != null ? ' -> $status' : failure != null ? ' -> no response' : '';
      final isRequest = status == null && failure == null;
      final auth = isRequest && request.headers.keys.any((key) => key.toLowerCase() == 'authorization')
          ? '\nHeaders: {Authorization: *****}' : '';
      final message = 'HTTP ${request.method} $endpoint$result$auth';
      final key = failure != null ? talker_lib.TalkerKey.httpError
          : isRequest ? talker_lib.TalkerKey.httpRequest : talker_lib.TalkerKey.httpResponse;
      talker.logCustom(talker_lib.TalkerLog(message, key: key,
          logLevel: failure == null ? talker_lib.LogLevel.debug : talker_lib.LogLevel.error));
    } catch (_) {
      // Diagnostics must not affect the request or recursively report errors.
    }
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _write(options);
    super.onRequest(options, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    _write(response.requestOptions, status: response.statusCode);
    super.onResponse(response, handler);
  }

  @override
  void onError(DioException error, ErrorInterceptorHandler handler) {
    _write(error.requestOptions, status: error.response?.statusCode, failure: error.type);
    super.onError(error, handler);
  }
}
