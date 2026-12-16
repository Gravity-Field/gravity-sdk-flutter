import 'dart:io';
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/api/retry_class.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../../support/loopback_http_overrides.dart';

void main() {
  late HttpServer server;
  late Api api;
  var mode = 'slow';
  var requests = 0;
  var successes = 0;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/timeout',
  );
  const response =
      '{"user":{"uid":"server","ses":"session"},"campaigns":[],"data":[]}';
  final originalRetry = Api.retryDelays;
  final originalSignal = Api.onRequestSucceeded;
  setUpAll(() async {
    HttpOverrides.global = LoopbackHttpOverrides();
    ErrorReporter.disableNetworkForTests = true;
    PackageInfo.setMockInitialValues(
      appName: 'timeout',
      packageName: 'test.timeout',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'timeout',
      id: 'timeout',
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      final scenario = mode;
      final number = ++requests;
      try {
        request.response.headers.contentType = ContentType.json;
        request.response.persistentConnection = false;
        if (scenario == 'drip') {
          request.response.bufferOutput = false;
          request.response.write('{"campaigns":');
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 3100));
          request.response.write('[],"data":');
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 3100));
          request.response.write('[],"user":{}}');
        } else {
          if (scenario == 'slow' || (scenario == 'retry' && number == 1)) {
            await Future<void>.delayed(const Duration(milliseconds: 6200));
          }
          request.response.write(response);
        }
        await request.response.close();
      } on IOException {
        // The client cancels the socket at its total deadline.
      }
    });
    await GravitySDK.instance.initialize(
      apiKey: 'timeout',
      section: 'timeout',
      logLevel: LogLevel.none,
    );
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    api = Api();
  });
  setUp(() {
    mode = 'slow';
    requests = 0;
    successes = 0;
    Api.retryDelays = const [];
    Api.onRequestSucceeded = () => successes++;
  });
  tearDownAll(() async {
    Api.retryDelays = originalRetry;
    Api.onRequestSucceeded = originalSignal;
    await server.close(force: true);
  });
  final calls = <String, Future<Object?> Function()>{
    'visit': () => api.visit(null, page, const Options()),
    'event': () => api.postEventBody({'sec': 'timeout'}),
    'deferred event': () => api.postDeferredEvent({'sec': 'timeout'}),
    'campaign': () => api.chooseByCampaignId(
      campaignId: 'one',
      context: page,
      options: const Options(),
      contentSettings: const ContentSettings(),
    ),
    'selector': () => api.chooseBySelector(
      selector: 'one',
      context: page,
      options: const Options(),
      contentSettings: const ContentSettings(),
    ),
    'group': () => api.chooseByGroup(
      group: 'one',
      context: page,
      options: const Options(),
      contentSettings: const ContentSettings(),
    ),
    'batch': () => api.chooseBatch(
      dataArray: [
        {'selector': 'one'},
      ],
      context: page,
      options: const Options(),
    ),
    'campaign details': () => api.chooseByCampaignIdWithDetails(
      campaignId: 'one',
      context: page,
      options: const Options(),
      contentSettings: const ContentSettings(),
    ),
    'selector details': () => api.chooseBySelectorWithDetails(
      selector: 'one',
      context: page,
      options: const Options(),
      contentSettings: const ContentSettings(),
    ),
    'engagement': () async {
      await api.triggerEventUrl(
        'http://127.0.0.1:${server.port}/engage',
        deferred: true,
      );
      return null;
    },
  };
  test(
    'all API calls time out at five seconds and classify as transient',
    () async {
      final watch = Stopwatch()..start();
      final results = await Future.wait(
        calls.entries.map((entry) async {
          try {
            await entry.value();
            return (name: entry.key, error: null as Object?);
          } catch (error) {
            return (name: entry.key, error: error);
          }
        }),
      );
      expect(watch.elapsed.inMilliseconds, inInclusiveRange(4500, 6000));
      expect(requests, calls.length);
      for (final result in results) {
        expect(result.error, isA<DioException>(), reason: result.name);
        expect(
          (result.error as DioException).type,
          DioExceptionType.receiveTimeout,
          reason: result.name,
        );
        expect(
          classifyError(result.error!),
          RetryClass.transient,
          reason: result.name,
        );
      }
      expect(successes, 0);
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      expect(
        successes,
        0,
        reason: 'late responses cannot signal successful requests',
      );
    },
  );
  test(
    'receiving chunks does not restart the total five-second deadline',
    () async {
      mode = 'drip';
      final watch = Stopwatch()..start();
      Object? error;
      try {
        await api.visit(null, page, const Options());
      } catch (e) {
        error = e;
      }
      expect(watch.elapsed.inMilliseconds, inInclusiveRange(4500, 6000));
      expect(error, isA<DioException>());
      expect(classifyError(error!), RetryClass.transient);
      expect(successes, 0);
    },
  );
  test(
    'a timed-out attempt can retry and a fast replacement succeeds',
    () async {
      mode = 'retry';
      Api.retryDelays = const [Duration.zero];
      final watch = Stopwatch()..start();
      final answer = await api.visit(null, page, const Options());
      expect(watch.elapsed.inMilliseconds, inInclusiveRange(4500, 6000));
      expect(requests, 2);
      expect(answer.user.uid, 'server');
      expect(successes, 1);
    },
  );
}
