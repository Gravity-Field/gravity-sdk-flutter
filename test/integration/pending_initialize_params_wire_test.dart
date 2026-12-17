import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../support/loopback_http_overrides.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final sdk = GravitySDK.instance;
  late GravityRepo repo;
  final sm = SessionManager.instance;
  late HttpServer server;
  late HttpServer replacementServer;
  final replacementRequests = <Map<String, dynamic>>[];
  Completer<void>? responseGate;
  var failures = 0;
  final originalSleep = Api.sleep;
  final notifications = <Object>[];
  final received =
      <({String path, String? authorization, Map<String, dynamic> body})>[];
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/pending-initialize',
  );
  Future<void> settle() async {
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'pending',
      packageName: 'test.pending',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'pending',
      id: 'pending',
    );
    OutboxDispatcher.lifecycleObserverEnabled = false;
    Api.retryDelays = const [];
    GravityRepo.chooseBatchDelay = const Duration(milliseconds: 80);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      final body =
          jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>;
      received.add((
        path: r.uri.path,
        authorization: r.headers.value('Authorization'),
        body: body,
      ));
      if (failures > 0) {
        failures--;
        r.response.statusCode = 500;
        r.response.write('{}');
        await r.response.close();
        return;
      }
      if (responseGate != null) await responseGate!.future;
      r.response.headers.contentType = ContentType.json;
      r.response.write(
        jsonEncode({
          'user': {'uid': 'server', 'ses': 'session'},
          'data': r.uri.path == '/choose'
              ? [
                  {
                    'selector': 'one',
                    'payload': [
                      {
                        'campaignId': 'one',
                        'experienceId': 'e',
                        'variationId': 'v',
                        'decisionId': 'd',
                        'contents': [
                          {
                            'contentId': 'one',
                            'contentType': 'native',
                            'deliveryMethod': 'inline',
                            'variables': {
                              'frameUI': {'container': {}},
                              'elements': [
                                {'type': 'text', 'text': 'old content'},
                              ],
                            },
                          },
                        ],
                      },
                    ],
                  },
                ]
              : [],
          'campaigns': [],
        }),
      );
      await r.response.close();
    });
    replacementServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    replacementServer.listen((r) async {
      final body =
          jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>;
      replacementRequests.add({
        'body': body,
        'authorization': r.headers.value('Authorization'),
      });
      r.response.headers.contentType = ContentType.json;
      r.response.write(
        jsonEncode({
          'user': {'uid': 'server', 'ses': 'session'},
          'campaigns': [],
          'data': [],
        }),
      );
      await r.response.close();
    });
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() async {
    sm.resetIdentityQueueForTests();
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    replacementRequests.clear();
    await sdk.initialize(apiKey: 'key-A', section: 'section-A');
    repo = GravityRepo.instance;
    await sdk.resetUser();
    received.clear();
    responseGate = null;
    failures = 0;
    Api.retryDelays = const [];
    Api.sleep = originalSleep;
    notifications.clear();
    sdk.gravityContentCallback = notifications.add;
    sdk.gravityEventCallback = notifications.add;
  });
  tearDown(() {
    if (responseGate != null && !responseGate!.isCompleted) {
      responseGate!.complete();
    }
  });
  tearDownAll(() async {
    await server.close(force: true);
    await replacementServer.close(force: true);
    OutboxDispatcher.lifecycleObserverEnabled = true;
  });
  final calls = <String, Future<Object?> Function(BuildContext)>{
    'trackView': (context) async {
      await sdk.trackView(context: context, pageContext: page);
      return null;
    },
    'trackViewNoShow': (_) => sdk.trackViewNoShow(pageContext: page),
    'triggerEventNoShow': (_) => sdk.triggerEventNoShow(
      events: [CustomEvent(type: 'custom', name: 'pending')],
      pageContext: page,
    ),
    'event': (_) => repo.event(
      events: [CustomEvent(type: 'custom', name: 'pending')],
      pageContext: page,
      options: const Options(),
    ),
  };
  for (final entry in calls.entries) {
    testWidgets(
      '${entry.key} waiting for a session keeps initialize A credentials after initialize B',
      (tester) async {
        late BuildContext host;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                host = context;
                return const Scaffold();
              },
            ),
          ),
        );
        await tester.runAsync(() async {
          final gate = sm.beginSessionInitialization();
          final pending = entry.value(host);
          await settle();
          expect(received, isEmpty, reason: 'request waits for session');
          sdk.setOptions(
            proxyUrl: 'http://127.0.0.1:${replacementServer.port}',
          );
          await sdk.initialize(apiKey: 'key-B', section: 'section-B');
          await sm.saveUser(
            null,
            const User(uid: 'server', ses: 'session'),
            sm.generation,
          );
          sm.completeSessionInitialization(gate);
          await pending;
          final isVisit = entry.key.startsWith('trackView');
          final sent = isVisit
              ? received.map((r) => (body: r.body, authorization: r.authorization)).toList()
              : replacementRequests.map((r) => (body: r['body'] as Map<String, dynamic>, authorization: r['authorization'] as String?)).toList();
          expect(isVisit ? replacementRequests : received, isEmpty);
          expect(sent, isNotEmpty);
          expect(sent.every((r) => r.body['sec'] == 'section-A'), isTrue);
          expect(sent.every((r) => r.authorization == 'Bearer key-A'), isTrue);
        });
        await tester.pumpAndSettle();
      },
    );
  }
  final contentCalls = <String, Future<List<Campaign>> Function()>{
    'selector': () async => (await sdk.getContentBySelector(
      selector: 'one',
      pageContext: page,
    )).data,
    'campaign': () async => (await sdk.getContentByCampaignId(
      campaignId: 'one',
      pageContext: page,
    )).data,
    'group': () async =>
        (await sdk.getContentByGroup(group: 'one', pageContext: page)).data,
    'selector details': () async => (await sdk.getContentBySelectorWithDetails(
      selector: 'one',
      pageContext: page,
    )).data.data,
    'campaign details': () async =>
        (await sdk.getContentByCampaignIdWithDetails(
          campaignId: 'one',
          pageContext: page,
        )).data.data,
  };
  for (final entry in contentCalls.entries) {
    for (final inFlight in [false, true]) {
      test(
        '${entry.key} initialize invalidates content result, inFlight=$inFlight',
        () async {
          Completer<void>? sessionGate;
          if (inFlight) {
            responseGate = Completer<void>();
          } else {
            sessionGate = sm.beginSessionInitialization();
          }
          final pending = entry.value();
          if (inFlight) {
            while (received.isEmpty) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            expect(received.single.body['sec'], 'section-A');
            expect(received.single.authorization, 'Bearer key-A');
          } else {
            await settle();
            expect(received, isEmpty);
          }
          await sdk.initialize(apiKey: 'key-B', section: 'section-B');
          if (sessionGate != null) {
            await sm.saveUser(
              null,
              const User(uid: 'server', ses: 'session'),
              sm.generation,
            );
            sm.completeSessionInitialization(sessionGate);
          }
          responseGate?.complete();
          final result = await pending;
          expect(result, isEmpty, reason: 'stale content stays invalidated');
          expect(
            notifications,
            isEmpty,
            reason: 'no content_loaded callback or presentation',
          );
        },
        timeout: const Timeout(Duration(seconds: 10)),
      );
    }
  }
  test(
    'tracking retry retains endpoint, section and authorization through initialize',
    () async {
      Api.retryDelays = const [Duration.zero];
      failures = 1;
      Api.sleep = (_) async {
        sdk.setOptions(proxyUrl: 'http://127.0.0.1:${replacementServer.port}');
        await sdk.initialize(apiKey: 'key-B', section: 'section-B');
      };
      await repo.visit(pageContext: page, options: const Options());
      expect(received, hasLength(2));
      expect(
        received.every(
          (r) =>
              r.body['sec'] == 'section-A' && r.authorization == 'Bearer key-A',
        ),
        isTrue,
      );
      expect(replacementRequests, isEmpty);
      await repo.visit(pageContext: page, options: const Options());
      expect(replacementRequests.single['body']['sec'], 'section-B');
      expect(replacementRequests.single['authorization'], 'Bearer key-B');
    },
  );
}
