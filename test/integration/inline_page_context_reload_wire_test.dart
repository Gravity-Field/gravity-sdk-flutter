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

class _NonJsonRule extends RtRule {
  final DateTime timestamp;
  const _NonJsonRule(this.timestamp)
    : super(type: 'test', conditions: const []);
  @override
  Map<String, dynamic> toJson() => {...super.toJson(), 'timestamp': timestamp};
}

void main() {
  late HttpServer server;
  final bodies = <Map<String, dynamic>>[];
  final events = <TrackingEvent>[];
  var holdFirst = false;
  var failFirst = false;
  Completer<void>? held;
  var loaded = 0;
  var sameContent = false;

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
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/inline-rules',
  );
  String? shown(WidgetTester tester) =>
      find.byType(InlineContent).evaluate().isEmpty
      ? null
      : tester
            .widget<InlineContent>(find.byType(InlineContent))
            .content
            .contentId;
  Future<void> drive(WidgetTester tester, bool Function() ready) async {
    for (var i = 0; i < 150; i++) {
      if (ready()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    fail(
      'Expected state not reached; bodies=$bodies, shown=${shown(tester)}',
    );
  }

  Future<void> mount(
    WidgetTester tester,
    List<RtRule>? value, {
    String selector = 'slot',
    String? placeholderId = 'first',
    PageContext context = page,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: GravityInlineWidget(
          key: const ValueKey('inline'),
          selector: selector,
          placeholderId: placeholderId,
          pageContext: context,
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
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'inline',
      id: 'inline',
    );
    Api.retryDelays = const [];
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      bodies.add(body);
      final first = bodies.length == 1;
      final value =
          (((body['data'] as List).single as Map)['rules'] as List?)
                  ?.first['conditions'][0]['arguments'][0]['value'][0]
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
                'selector': (body['data'] as List).single['selector'],
                'payload': [
                  {
                    'campaignId': 'inline-campaign',
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      for (final placeholder in ['first', 'second']) {
                        'placeholderId': placeholder,
                        'contentId': sameContent
                            ? 'inline-same'
                            : 'inline-$value',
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
    await GravitySDK.instance.initialize(
      apiKey: 'inline',
      section: 'inline',
      gravityEventCallback: events.add,
    );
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
    sameContent = false;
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
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(seconds: 30));
    });
  }

  PageContext detailedPage({
    bool reverse = false,
    String location = '/original',
  }) => PageContext(
    type: ContextType.other,
    data: ['one'],
    location: location,
    lng: 'en',
    pageNumber: 2,
    referrer: '/previous',
    utm: reverse ? {'b': '2', 'a': '1'} : {'a': '1', 'b': '2'},
    attributes: {
      'nested': reverse ? {'y': 2, 'x': 1} : {'x': 1, 'y': 2},
    },
  );
  for (final parameter in ['selector', 'pageContext', 'placeholderId']) {
    testWidgets(
      '$parameter change reloads once with a fresh impression for identical content',
      (tester) async {
        cleanup(tester);
        sameContent = true;
        await mount(tester, rules('A'), context: detailedPage());
        await drive(tester, () => loaded == 1);
        expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
        await mount(
          tester,
          rules(parameter == 'rules' ? 'B' : 'A'),
          selector: parameter == 'selector' ? 'replacement' : 'slot',
          placeholderId: parameter == 'placeholderId' ? 'second' : 'first',
          context: detailedPage(
            location: parameter == 'pageContext' ? '/changed' : '/original',
          ),
        );
        expect(shown(tester), isNull);
        await drive(tester, () => loaded == 2);
        expect(bodies, hasLength(2));
        expect(shown(tester), 'inline-same');
        expect(events.whereType<ContentImpressionEvent>(), hasLength(2));
        expect(
          bodies.last['ctx']['location'],
          parameter == 'pageContext' ? '/changed' : '/original',
        );
        expect(
          bodies.last['data'].single['selector'],
          parameter == 'selector' ? 'replacement' : 'slot',
        );
      },
    );
    for (final failure in [false, true]) {
      testWidgets(
        'late $parameter ${failure ? 'failure' : 'response'} cannot restore old parameters',
        (tester) async {
          cleanup(tester);
          sameContent = true;
          holdFirst = true;
          failFirst = failure;
          await mount(tester, rules('A'), context: detailedPage());
          await drive(tester, () => held != null);
          await mount(
            tester,
            rules(parameter == 'rules' ? 'B' : 'A'),
            selector: parameter == 'selector' ? 'replacement' : 'slot',
            placeholderId: parameter == 'placeholderId' ? 'second' : 'first',
            context: detailedPage(
              location: parameter == 'pageContext' ? '/changed' : '/original',
            ),
          );
          held!.complete();
          await drive(tester, () => bodies.length == 2 && loaded == 1);
          for (var i = 0; i < 20; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump();
          }
          expect(loaded, 1);
          expect(shown(tester), 'inline-same');
          expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
        },
      );
    }
  }
  testWidgets(
    'equal selector rules and pageContext values including reordered maps do not reload',
    (tester) async {
      cleanup(tester);
      sameContent = true;
      await mount(tester, rules('A'), context: detailedPage());
      await drive(tester, () => loaded == 1);
      await mount(
        tester,
        rules('A'),
        selector: ['s', 'lot'].join(),
        context: detailedPage(reverse: true),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(bodies, hasLength(1));
      expect(loaded, 1);
      expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
    },
  );
  testWidgets('pageContext nested values mutated in place reload once', (
    tester,
  ) async {
    cleanup(tester);
    sameContent = true;
    final context = detailedPage();
    await mount(tester, rules('A'), context: context);
    await drive(tester, () => loaded == 1);
    (context.attributes['nested'] as Map)['x'] = 3;
    await mount(tester, rules('A'), context: context);
    expect(shown(tester), isNull);
    await drive(tester, () => loaded == 2);
    expect(bodies, hasLength(2));
    expect(bodies.last['ctx']['attributes']['nested']['x'], 3);
    expect(events.whereType<ContentImpressionEvent>(), hasLength(2));
  });
  for (final nonJsonRules in [false]) {
    testWidgets(
      'non-JSON ${nonJsonRules ? 'rules' : 'pageContext'} is safe in initState and didUpdateWidget',
      (tester) async {
        cleanup(tester);
        for (final year in [2026, 2027]) {
          await mount(
            tester,
            nonJsonRules ? [_NonJsonRule(DateTime(year))] : rules('A'),
            context: nonJsonRules
                ? page
                : page.copyWith(attributes: {'when': DateTime(year)}),
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'invalid wire values must fail the request, not the widget',
          );
          for (var i = 0; i < 25; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(tester.takeException(), isNull);
          expect(find.byType(GravityInlineWidget), findsOneWidget);
        }
        expect(loaded, 0);
        expect(
          bodies,
          isEmpty,
          reason: 'Dio cannot encode DateTime and sends nothing',
        );
        await mount(tester, rules('A'));
        await drive(tester, () => loaded == 1);
        expect(shown(tester), 'inline-A');
        expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
