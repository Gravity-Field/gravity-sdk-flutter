import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../support/loopback_http_overrides.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final originalMonotonic = TooltipOverlay.monotonicNow;
  setUp(
    () =>
        TooltipOverlay.monotonicNow = () =>
            Duration(microseconds: binding.clock.now().microsecondsSinceEpoch),
  );
  tearDown(() => TooltipOverlay.monotonicNow = originalMonotonic);

  late HttpServer server;
  var chooses = 0;
  var emptyNextChoose = false;
  final callbacks = <TrackingEvent>[];
  Completer<void>? chooseArrived, chooseRelease;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'tooltip-test',
      packageName: 'tooltip-test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'test',
      id: 'test',
    );
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    final fixture =
        jsonDecode(File('example/assets/tooltip-demo.json').readAsStringSync())
            as Map<String, dynamic>;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final input =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      final response = <String, dynamic>{
        'user': input['user'] ?? {'uid': 'u', 'ses': 's'},
        'data': <Object>[],
      };
      if (request.uri.path == '/choose') {
        final campaign =
            jsonDecode(jsonEncode(fixture['campaign'])) as Map<String, dynamic>;
        campaign['selector'] = 'return-tip';
        campaign['payload'][0]['campaignId'] = 'return-${++chooses}';
        if (!emptyNextChoose) (response['data'] as List).add(campaign);
        emptyNextChoose = false;
        if (chooseRelease != null) {
          final release = chooseRelease!;
          chooseRelease = null;
          chooseArrived?.complete();
          await release.future;
        }
      }
      request.response.headers.contentType = ContentType.json;
      request.response.persistentConnection = false;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    await GravitySDK.instance.initialize(
      apiKey: 'local',
      section: 'local',
      logLevel: LogLevel.none,
      gravityEventCallback: callbacks.add,
    );
    GravitySDK.instance.proxyUrl = 'http://127.0.0.1:${server.port}';
    GravitySDK.instance.setUser('local', 'local');
  });
  tearDownAll(() async {
    await server.close(force: true);
  });
  tearDown(() {
    TooltipOverlay.dismiss();
    AnchorRegistry.instance.clear();
    GravitySDK.instance.unlockPresentation();
  });

  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 25));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
  }

  testWidgets(
    'silent timeout re-requests once on screen return but user close does not',
    (tester) async {
      late BuildContext host;
      late VoidCallback ready;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              host = context;
              return Scaffold(
                body: Center(
                  child: GravityAnchor(
                    selector: 'return-tip',
                    builder: (context, onReady) {
                      ready = onReady;
                      return const SizedBox(width: 80, height: 40);
                    },
                  ),
                ),
              );
            },
          ),
        ),
      );
      ready();
      await drain(tester);
      expect(chooses, 1);
      expect(TooltipOverlay.isShowing, true);
      Navigator.of(host).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Other screen')),
        ),
      );
      await drain(tester);
      expect(TooltipOverlay.isShowing, false);
      await tester.pump(const Duration(seconds: 10));
      await drain(tester);
      expect(callbacks.whereType<ContentCloseEvent>(), isEmpty);
      Navigator.of(host).pop();
      await drain(tester);
      expect(chooses, 2);
      expect(TooltipOverlay.isShowing, true);
      TooltipOverlay.dismiss();
      await drain(tester);
      expect(
        callbacks.whereType<ContentCloseEvent>().length,
        1,
      );
      Navigator.of(host).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Other screen')),
        ),
      );
      await drain(tester);
      await tester.pump(const Duration(seconds: 11));
      Navigator.of(host).pop();
      await drain(tester);
      expect(chooses, 2);
      expect(TooltipOverlay.isShowing, false);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'FL-TIP-D8-002 scroll return after timeout waits for reattachment',
    (
      tester,
    ) async {
      late StateSetter update;
      late VoidCallback ready;
      var y = 200.0, exists = true;
      final before = chooses;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, set) {
              update = set;
              return Scaffold(
                body: Stack(
                  children: [
                    if (exists)
                      Positioned(
                        top: y,
                        left: 100,
                        child: GravityAnchor(
                          selector: 'return-tip',
                          builder: (context, onReady) {
                            ready = onReady;
                            return const SizedBox(width: 80, height: 40);
                          },
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      ready();
      await drain(tester);
      expect(chooses, before + 1);
      expect(TooltipOverlay.isShowing, true);
      update(() => y = -100);
      await drain(tester);
      await tester.pump(const Duration(seconds: 10));
      await drain(tester);
      update(() => y = 200);
      await drain(tester);
      expect(chooses, before + 1);
      expect(TooltipOverlay.isShowing, false);
      update(() => exists = false);
      await drain(tester);
      update(() => exists = true);
      await tester.pump();
      ready();
      await drain(tester);
      expect(chooses, before + 2);
      expect(TooltipOverlay.isShowing, true);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'locked fetch defers choose and resumes exactly once on unlock',
    (tester) async {
      late BuildContext host;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              host = context;
              return Scaffold(
                body: Center(
                  child: GravityAnchor(
                    selector: 'return-tip',
                    builder: (context, ready) =>
                        const SizedBox(width: 80, height: 40),
                  ),
                ),
              );
            },
          ),
        ),
      );
      final before = chooses;
      GravitySDK.instance.lockPresentation();
      for (var i = 0; i < 2; i++) {
        await tester.runAsync(
          () => GravitySDK.instance.fetchAnchorContent(
            context: host,
            selector: 'return-tip',
          ),
        );
      }
      await drain(tester);
      expect(chooses - before, 0);
      expect(TooltipOverlay.isShowing, false);
      GravitySDK.instance.unlockPresentation();
      await drain(tester);
      expect(chooses - before, 1);
      expect(TooltipOverlay.isShowing, true);
      GravitySDK.instance.unlockPresentation();
      await drain(tester);
      expect(chooses - before, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('unplaceable tooltip expires without repeating choose', (
    tester,
  ) async {
    final before = chooses;
    final previousCallbacks = callbacks.length;
    late VoidCallback ready;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned(
                left: 200,
                top: 20,
                child: GravityAnchor(
                  selector: 'return-tip',
                  builder: (_, onReady) {
                    ready = onReady;
                    return const SizedBox(width: 400, height: 560);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    ready();
    await drain(tester);
    expect(chooses - before, 1);
    expect(find.byType(TooltipContent), findsOneWidget);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await drain(tester);
    expect(find.byType(TooltipContent), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, false);
    expect(chooses - before, 1);
    expect(
      callbacks.skip(previousCallbacks).whereType<ContentImpressionEvent>(),
      isEmpty,
    );
    expect(
      callbacks.skip(previousCallbacks).whereType<ContentCloseEvent>(),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tooltip response logs a skip after the user and screen change', (
    tester,
  ) async {
    final originalConsole = LoggerManager.consoleLogsEnabled;
    LoggerManager.consoleLogsEnabled = false;
    LoggerManager.instance.configure(LogLevel.info);
    addTearDown(() {
      LoggerManager.consoleLogsEnabled = originalConsole;
      LoggerManager.instance.configure(LogLevel.none);
      GravitySDK.instance.setUser('local', 'local');
    });
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: Text('Original screen'));
          },
        ),
      ),
    );
    final before = chooses;
    final arrived = Completer<void>(), release = Completer<void>();
    chooseArrived = arrived;
    chooseRelease = release;
    addTearDown(() {
      chooseArrived = null;
      chooseRelease = null;
      if (!release.isCompleted) release.complete();
    });
    final response = GravitySDK.instance.fetchAnchorContent(
      context: host,
      selector: 'return-tip',
    );
    await drain(tester);
    expect(arrived.isCompleted, true);
    Navigator.of(host).push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('New screen')),
      ),
    );
    GravitySDK.instance.setUser('changed-user', 'changed-session');
    release.complete();
    await drain(tester);
    await response;
    expect(chooses - before, 1);
    expect(TooltipOverlay.isShowing, false);
    expect(
      talker.history.map((entry) => entry.message),
      contains(
        'Content for campaign return-${before + 1} is not shown: the user changed while it was loading',
      ),
    );
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'lock after choose and before stable attachment defers once',
    (tester) async {
      late BuildContext host;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              host = context;
              return Scaffold(
                body: Center(
                  child: GravityAnchor(
                    selector: 'return-tip',
                    builder: (_, _) => const SizedBox(width: 80, height: 40),
                  ),
                ),
              );
            },
          ),
        ),
      );
      final before = chooses;
      var completed = false;
      GravitySDK.instance
          .fetchAnchorContent(context: host, selector: 'return-tip')
          .then((_) {
            GravitySDK.instance.lockPresentation();
            completed = true;
          });
      await drain(tester);
      expect(completed, true);
      expect(chooses - before, 1);
      expect(TooltipOverlay.isShowing, false);
      GravitySDK.instance.unlockPresentation();
      await drain(tester);
      expect(chooses - before, 2);
      expect(TooltipOverlay.isShowing, true);
      GravitySDK.instance.unlockPresentation();
      await drain(tester);
      expect(chooses - before, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
