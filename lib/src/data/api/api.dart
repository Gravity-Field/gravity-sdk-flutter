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

  /// Set to `true` in [RequestOptions.extra] of every `POST /event` and
  /// of a deferred [triggerEventUrl]. [GravityInterceptor] sends no report
  /// for such a request: each failure is not worth a report of its own, and
  /// the outbox dispatcher reports what happens to the queue.
  static const String queueReportsKey = 'gravity.queueReports';

  static final dio.Options _queueReports = dio.Options(extra: const {queueReportsKey: true});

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
  Future<T> _withRetry<T>(
    Future<T> Function() send, {
    bool signalSuccess = true,
    bool retry = true,
    bool retryServerErrors = true,
    Duration? budget,
    bool Function()? stopRetry,
  }) async {
    final deadline = Clock.now().add(budget ?? GravitySDK.instance.staleContentTimeout);
    var attempt = 0;
    while (true) {
      final T result;
      try {
        result = await send();
      } catch (error) {
        if (!retry) rethrow;
        if (stopRetry != null && stopRetry()) rethrow;
        final retryClass = classifyError(error);
        if (retryClass == RetryClass.permanent) rethrow;
        if (retryClass == RetryClass.server && !retryServerErrors) rethrow;
        if (attempt >= retryDelays.length) rethrow;
        final delay = retryDelays[attempt];
        if (Clock.now().add(delay).isAfter(deadline)) rethrow;
        attempt++;
        await sleep(delay);
        // The pause is a suspension point of its own: what makes the repeat
        // pointless may happen inside it.
        if (stopRetry != null && stopRetry()) rethrow;
        continue;
      }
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

  Api() {
    _dio.options
      ..connectTimeout = const Duration(seconds: 30)
      ..receiveTimeout = const Duration(seconds: 60)
      ..sendTimeout = const Duration(seconds: 30)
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    return ContentResponse.fromJson(response.data);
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    return ContentResponse.fromJson(response.data);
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    return ContentResponse.fromJson(response.data);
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    return ContentResponse.fromJson(response.data);
  }

  Future<CampaignIdsResponse> visit(User? user, PageContext context, Options options) async {
    final device = await DeviceUtils.instance.getDevice();

    final data = {
      'sec': GravitySDK.instance.section,
      'device': device.toJson(),
      'type': 'screenview',
      'user': user?.toJson(),
      'ctx': context.toJson(),
      'options': options.toJson(),
    };

    final response = await _withRetry(
      () => _dio.post('$baseUrl/visit', data: data),
    );
    return CampaignIdsResponse.fromJson(response.data);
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
  }) async {
    final device = await DeviceUtils.instance.getDevice();
    final eventTime = formatEventTime(now ?? Clock.now());

    final raw = {
      'sec': GravitySDK.instance.section,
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

  /// Sends a body produced by [buildEventBody]. Online, only a network
  /// failure is retried in place; a 408, 429 or 5xx goes back to the caller
  /// at once, which leaves the event to the outbox and its server pause.
  /// [apiKey], when given, is sent instead of the current one.
  Future<CampaignIdsResponse> postEventBody(
    Map<String, dynamic> body, {
    bool Function()? stopRetry,
    String? apiKey,
  }) async {
    final response = await _withRetry(
      () => _dio.post('$baseUrl/event', data: body, options: _eventOptions(apiKey)),
      retryServerErrors: false,
      stopRetry: stopRetry,
    );
    return CampaignIdsResponse.fromJson(response.data);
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
      () => _dio.post<String>(
        '$baseUrl/event',
        data: body,
        options: _eventOptions(apiKey).copyWith(responseType: ResponseType.plain),
      ),
      signalSuccess: false,
      retry: false,
    );
    final text = response.data;
    // Nothing to read is not an unreadable answer.
    if (text == null || text.trim().isEmpty) return null;
    try {
      return CampaignIdsResponse.fromJson(jsonDecode(text) as Map<String, dynamic>).user;
    } catch (error, stackTrace) {
      ErrorReporter.instance.report(
        message: 'Deferred /event response unreadable',
        level: 'warning',
        section: 'OutboxDispatcher.response',
        stacktrace: stackTrace.toString(),
        tags: const {'category': 'delivery'},
        extra: {'status': response.statusCode, 'error': error.runtimeType.toString()},
      );
      return null;
    }
  }

  static dio.Options _eventOptions(String? apiKey) => apiKey == null
      ? _queueReports
      : _queueReports.copyWith(headers: {'Authorization': 'Bearer $apiKey'});

  Future<void> triggerEventUrl(
    String url, {
    bool deferred = false,
    String? apiKey,
  }) async {
    await _withRetry(
      () => _dio.get(
        url,
        options: dio.Options(
          headers: apiKey == null ? null : {'Authorization': 'Bearer $apiKey'},
          extra: deferred ? const {queueReportsKey: true} : null,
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    final json = response.data as Map<String, dynamic>;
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
      () => _dio.post('$baseUrl/choose', data: data),
    );
    final json = response.data as Map<String, dynamic>;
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
