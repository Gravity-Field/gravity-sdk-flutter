import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';
import '../support/loopback_http_overrides.dart';

void main() {
  late HttpServer server;
  final bodies = <Map<String, dynamic>>[];
  final events = <TrackingEvent>[];
  var holdFirst = false;
  var failFirst = false;
  Completer<void>? held;
  var loaded = 0;

  List<RtRule> rules(String value) => [
    RtRule(
      type: 'test',
      slots: const [1],
      conditions: [
        RtRuleCondition(
          field: 'segment',
          arguments: [
            RtRuleArgument(action: 'eq', value: [value]),
          ],
        ),
      ],
    ),
  ];
  const page = PageContext(type: ContextType.other, data: [], location: '/inline-rules');
  String? shown(WidgetTester tester) => find.byType(InlineContent).evaluate().isEmpty
      ? null
      : tester.widget<InlineContent>(find.byType(InlineContent)).content.contentId;
  Future<void> drive(WidgetTester tester, bool Function() ready) async {
    for (var i = 0; i < 150; i++) {
      if (ready()) return;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    fail('Expected state not reached; bodies=${bodies.length}, shown=${shown(tester)}');
  }

  Future<void> mount(WidgetTester tester, List<RtRule>? value) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: GravityInlineWidget(
          key: const ValueKey('inline'),
          selector: 'slot',
          pageContext: page,
          rules: value,
          onLoaded: () => loaded++,
        ),
      ),
    ),
  );

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'inline',
      packageName: 'test.inline',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'inline', id: 'inline');
    Api.retryDelays = const [];
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
      bodies.add(body);
      final first = bodies.length == 1;
      final value =
          (((body['data'] as List).single as Map)['rules'] as List?)?.first['conditions'][0]['arguments'][0]['value'][0]
              as String? ??
          'none';
      if (first && holdFirst) {
        held = Completer<void>();
        await held!.future;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.persistentConnection = false;
      if (first && failFirst) {
        request.response.statusCode = 500;
        request.response.write('{}');
      } else {
        request.response.write(
          jsonEncode({
            'user': {'uid': 'server', 'ses': 'session'},
            'data': [
              {
                'selector': 'slot',
                'payload': [
                  {
                    'campaignId': 'inline-campaign',
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      {
                        'contentId': 'inline-$value',
                        'contentType': 'native',
                        'deliveryMethod': 'inline',
                        'variables': {
                          'onImpression': {'action': 'impression'},
                          'frameUI': {
                            'container': {
                              'style': {
                                'size': {'height': 60},
                              },
                            },
                          },
                          'elements': [
                            {
                              'type': 'text',
                              'text': value,
                              'style': {'fontSize': 20},
                            },
                          ],
                        },
                        'events': [
                          {'type': 'impression', 'urls': []},
                        ],
                      },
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
    await GravitySDK.instance.initialize(apiKey: 'inline', section: 'inline', gravityEventCallback: events.add);
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() {
    SessionManager.instance.resetIdentityQueueForTests();
    GravitySDK.instance.setUser('inline-user', 'inline-session');
    bodies.clear();
    events.clear();
    holdFirst = false;
    failFirst = false;
    held = null;
    loaded = 0;
  });
  tearDown(() {
    if (held?.isCompleted == false) held!.complete();
  });
  tearDownAll(() => server.close(force: true));

  void cleanup(WidgetTester tester) {
    addTearDown(() async {
      if (held?.isCompleted == false) held!.complete();
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(seconds: 30));
    });
  }

  testWidgets('changed rules clear old content and choose once with a new impression', (tester) async {
    cleanup(tester);
    await mount(tester, rules('A'));
    await drive(tester, () => shown(tester) == 'inline-A');
    expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
    await mount(tester, rules('B'));
    expect(shown(tester), isNull);
    await drive(tester, () => shown(tester) == 'inline-B');
    expect(bodies, hasLength(2));
    expect((bodies.last['data'] as List).single['rules'], jsonDecode(jsonEncode(rules('B'))));
    expect(events.whereType<ContentImpressionEvent>(), hasLength(2));
    expect(loaded, 2);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('equal nested rules in new objects do not choose or repeat impression', (tester) async {
    cleanup(tester);
    await mount(tester, rules('A'));
    await drive(tester, () => shown(tester) == 'inline-A');
    await mount(tester, rules('A'));
    await tester.pump(const Duration(seconds: 1));
    expect(bodies, hasLength(1));
    expect(loaded, 1);
    expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });
  for (final failure in [false, true]) {
    testWidgets('late old rules ${failure ? 'failure' : 'response'} cannot replace new content', (tester) async {
      cleanup(tester);
      holdFirst = true;
      failFirst = failure;
      await mount(tester, rules('A'));
      await drive(tester, () => held != null);
      await mount(tester, rules('B'));
      held!.complete();
      await drive(tester, () => shown(tester) == 'inline-B');
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(shown(tester), 'inline-B');
      expect(bodies, hasLength(2));
      expect(loaded, 1);
      expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
      await tester.pumpWidget(const SizedBox());
    });
  }
  testWidgets('mutating rule values on the same list reloads once', (tester) async {
    cleanup(tester);
    final value = rules('A');
    await mount(tester, value);
    await drive(tester, () => shown(tester) == 'inline-A');
    value.single.conditions.single.arguments.single.value[0] = 'B';
    await mount(tester, value);
    expect(shown(tester), isNull);
    await drive(tester, () => shown(tester) == 'inline-B');
    expect(bodies, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('null rules remain unchanged and changing to a list loads again', (tester) async {
    cleanup(tester);
    await mount(tester, null);
    await drive(tester, () => shown(tester) == 'inline-none');
    await mount(tester, null);
    await tester.pump(const Duration(seconds: 1));
    expect(bodies, hasLength(1));
    await mount(tester, rules('B'));
    await drive(tester, () => shown(tester) == 'inline-B');
    expect(bodies, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('A to B to A discards the first A request by revision', (tester) async {
    cleanup(tester);
    holdFirst = true;
    await mount(tester, rules('A'));
    await drive(tester, () => held != null);
    await mount(tester, rules('B'));
    await mount(tester, rules('A'));
    held!.complete();
    await drive(tester, () => shown(tester) == 'inline-A' && bodies.length == 3);
    expect(loaded, 1);
    expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('changed rules recover a failed initial load', (tester) async {
    cleanup(tester);
    failFirst = true;
    await mount(tester, rules('A'));
    await drive(tester, () => bodies.isNotEmpty);
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(shown(tester), isNull);
    await mount(tester, rules('B'));
    await drive(tester, () => shown(tester) == 'inline-B');
    expect(bodies, hasLength(2));
    expect(loaded, 1);
    await tester.pumpWidget(const SizedBox());
  });
}
