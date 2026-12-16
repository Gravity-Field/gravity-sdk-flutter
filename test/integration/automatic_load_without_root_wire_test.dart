import 'dart:convert';
import 'dart:io';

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

import '../support/loopback_http_overrides.dart';

void main() {
  final sdk = GravitySDK.instance;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/root-load',
  );
  late HttpServer server;
  var malformedRoot = false;
  var emptyRoot = false;
  var serial = 0;
  final chosen = <String>[];
  final loaded = <String>[];
  final urls = <String>[];

  Map<String, dynamic> content(String id, {int? step, bool empty = false}) => {
    'contentId': id,
    'deliveryMethod': 'modal',
    'contentType': 'native',
    'step': step,
    'variables': {
      'frameUI': {'container': {}},
      'onLoad': {'action': 'load'},
      'elements': empty
          ? []
          : [
              {'type': 'text', 'text': id, 'style': {}},
            ],
    },
    'events': [
      {
        'type': 'load',
        'urls': ['http://127.0.0.1:${server.port}/load/$id'],
      },
    ],
  };

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'root-load',
      packageName: 'test.root.load',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'root-load',
      id: 'root-load',
    );
    OutboxDispatcher.lifecycleObserverEnabled = false;
    GravityRepo.chooseBatchDelay = Duration.zero;
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        urls.add(request.uri.path);
        await request.response.close();
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path != '/choose') {
        request.response.write(
          jsonEncode({
            'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
            'campaigns': [
              {'campaignId': 'high', 'priority': 2},
              {'campaignId': 'low', 'priority': 1},
            ],
          }),
        );
      } else {
        final item = (body['data'] as List).single as Map<String, dynamic>;
        final id = item['campaignId'] as String? ?? 'high';
        chosen.add(id);
        request.response.write(
          jsonEncode({
            'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
            'data': [
              {
                'selector': item['selector'],
                'payload': [
                  {
                    'campaignId': id,
                    'experienceId': 'exp',
                    'variationId': 'var',
                    'decisionId': 'decision',
                    'contents': id == 'low'
                        ? [content('low-root')]
                        : [
                            if (emptyRoot) content('high-root', empty: true),
                            if (malformedRoot)
                              (content('malformed-root')..['variables'] = 42),
                            content('high-step', step: 1),
                          ],
                  },
                ],
              },
            ],
          }),
        );
      }
      await request.response.close();
    });
    await sdk.initialize(apiKey: 'local', section: 'root-load');
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    sdk.gravityEventCallback = (event) {
      if (event is ContentLoadEvent) loaded.add(event.content.contentId);
    };
  });
  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    await GravityRepo.instance.outbox.clearAllForTests();
    await sdk.resetUser();
    serial++;
    malformedRoot = false;
    emptyRoot = false;
    chosen.clear();
    loaded.clear();
    urls.clear();
  });
  tearDownAll(() async {
    sdk.gravityEventCallback = null;
    OutboxDispatcher.lifecycleObserverEnabled = true;
    await server.close(force: true);
  });

  Future<BuildContext> host(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const Scaffold();
          },
        ),
      ),
    );
    return context;
  }

  Future<void> automatic(BuildContext context, bool event) => event
      ? sdk.triggerEvent(
          context: context,
          events: [CustomEvent(type: 'test', name: 'test')],
          pageContext: page,
        )
      : sdk.trackView(context: context, pageContext: page);
  Future<void> drain() async {
    await sdk.flushQueue();
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (GravityRepo.instance.outbox.isDraining ||
        urls.length < loaded.length) {
      if (DateTime.now().isAfter(deadline)) {
        fail('load URL delivery did not finish');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  for (final malformed in [false, true]) {
    for (final event in [false, true]) {
      testWidgets(
        'automatic event=$event skips load notifications without root malformed=$malformed',
        (tester) async {
          malformedRoot = malformed;
          final context = await host(tester);
          await tester.runAsync(() async {
            await automatic(context, event);
            await drain();
          });
          expect(chosen, ['high', 'low']);
          expect(loaded, ['low-root']);
          expect(urls, ['/load/low-root']);
          await tester.pumpAndSettle();
          expect(find.text('low-root'), findsOneWidget);
          Navigator.of(context).pop();
          await tester.pumpAndSettle();
        },
      );
      test(
        'NoShow event=$event keeps selected load behavior malformed=$malformed',
        () async {
          malformedRoot = malformed;
          final response = event
              ? await sdk.triggerEventNoShow(
                  events: [CustomEvent(type: 'test', name: 'test')],
                  pageContext: page,
                )
              : await sdk.trackViewNoShow(pageContext: page);
          await drain();
          expect(response!.data.data.single.payload.single.campaignId, 'low');
          expect(loaded, ['low-root']);
          expect(urls, ['/load/low-root']);
        },
      );
    }
    test(
      'manual fetch keeps step load notifications malformed=$malformed',
      () async {
        malformedRoot = malformed;
        await sdk.getContentByCampaignId(campaignId: 'high', pageContext: page);
        await drain();
        expect(loaded, ['high-step']);
        expect(urls, ['/load/high-step']);
      },
    );
    testWidgets(
      'anchor keeps missing-root load behavior malformed=$malformed',
      (tester) async {
        malformedRoot = malformed;
        final context = await host(tester);
        await tester.runAsync(
          () => sdk.fetchAnchorContent(
            context: context,
            selector: 'anchor',
            pageContext: page,
          ),
        );
        expect(chosen, ['high']);
        expect(loaded, isEmpty);
        expect(urls, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  for (final event in [false, true]) {
    testWidgets(
      'automatic event=$event retains loads when root exists without elements',
      (tester) async {
        emptyRoot = true;
        final context = await host(tester);
        await tester.runAsync(() async {
          await automatic(context, event);
          await drain();
        });
        expect(loaded, containsAll(['high-root', 'high-step']));
        expect(urls, containsAll(['/load/high-root', '/load/high-step']));
        await tester.pumpAndSettle();
        if (Navigator.of(context).canPop()) Navigator.of(context).pop();
        await tester.pumpAndSettle();
      },
    );
  }
}
