import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/on_click_handler.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';
import '../support/loopback_http_overrides.dart';

void main() {
  late HttpServer server;
  final requests = <Map<String, dynamic>>[];
  final events = <TrackingEvent>[];
  final tracking = <String>[];
  Completer<void>? hold;
  var failHeld = false;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/list',
  );
  Future<void> drive(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200; i++) {
      if (done()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    fail('Timed out: requests=$requests');
  }

  Future<void> mount(
    WidgetTester tester, {
    String group = 'A',
    PageContext context = page,
    List<RtRule>? rules,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: GravityInlineListWidget(
          key: const ValueKey('list'),
          group: group,
          pageContext: context,
          rules: rules,
        ),
      ),
    ),
  );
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
  Map<String, dynamic> sentItem(int request) =>
      (requests[request]['data'] as List).single as Map<String, dynamic>;
  int impressions() => events.whereType<ContentImpressionEvent>().length;
  String? shown(WidgetTester tester) =>
      find.byType(InlineContent).evaluate().isEmpty
      ? null
      : tester
            .widgetList<InlineContent>(find.byType(InlineContent))
            .first
            .content
            .contentId;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'list',
      packageName: 'test.list',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'list',
      id: 'list',
    );
    Api.retryDelays = const [];
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.method == 'GET') {
        tracking.add(request.uri.path);
        request.response.persistentConnection = false;
        request.response.write('ok');
        await request.response.close();
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      requests.add(body);
      final capturedHold = hold;
      if (capturedHold != null) {
        hold = null;
        await capturedHold.future;
        if (failHeld) {
          failHeld = false;
          request.response.statusCode = 500;
          request.response.persistentConnection = false;
          await request.response.close();
          return;
        }
      }
      final group = (body['data'] as List).single['group'];
      request.response.persistentConnection = false;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'list', 'ses': 'session'},
          'data': [
            {
              'payload': [
                {
                  'campaignId': 'list',
                  'experienceId': 'e',
                  'variationId': 'v',
                  'decisionId': 'd',
                  'contents': [
                    for (var i = 0; i < 4; i++)
                      {
                        'contentId': '$group-$i',
                        'contentType': 'native',
                        'deliveryMethod': 'inline',
                        'variables': {
                          'index': i,
                          'elements': [],
                          'frameUI': {
                            'container': {
                              'style': {
                                'size': {'height': 100},
                              },
                            },
                          },
                          'onImpression': {'action': 'impression'},
                          'onLoad': {'action': 'load'},
                          'onVisibleImpression': {
                            'action': 'visible_impression',
                          },
                        },
                        'events': [
                          {'type': 'load', 'urls': []},
                          {
                            'type': 'impression',
                            'urls': [
                              'http://127.0.0.1:${server.port}/impression/$group-$i',
                            ],
                          },
                          {
                            'type': 'visible_impression',
                            'urls': [
                              'http://127.0.0.1:${server.port}/visible/$group-$i',
                            ],
                          },
                        ],
                      },
                  ],
                },
              ],
            },
          ],
        }),
      );
      await request.response.close();
    });
    await GravitySDK.instance.initialize(
      apiKey: 'list',
      section: 'list',
      gravityEventCallback: events.add,
    );
    GravitySDK.instance.setUser('list', 'session');
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() {
    GravitySDK.instance.setUser('list', 'session');
    requests.clear();
    events.clear();
    tracking.clear();
    hold = null;
  });
  tearDownAll(() => server.close(force: true));
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    VisibilityDetectorController.instance.notifyNow();
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(seconds: 30));
  }

  void cleanup(WidgetTester tester) => addTearDown(() => finish(tester));
  testWidgets('identity change invalidates mounted inline list handlers synchronously', (tester) async {
    cleanup(tester);
    await mount(tester);
    await drive(tester, () => shown(tester) != null);
    final old = tester.widget<InlineContent>(find.byType(InlineContent).first);
    final context = tester.element(find.byType(InlineContent).first);
    events.clear();
    GravitySDK.instance.setUser('next-user', 'next-session');
    OnClickHandler(content: old.content, campaign: old.campaign).handeOnClick(OnClick.fromJson({'action': 'follow_url', 'url': 'https://example.test'}), context);
    expect(events.whereType<FollowUrlEvent>(), isEmpty);
    await tester.pump();
    await drive(tester, () => requests.length == 2 && shown(tester) != null);
    await finish(tester);
  });

  testWidgets('identical initialize retains loaded inline list and impressions', (tester) async {
    cleanup(tester);
    await mount(tester);
    await drive(tester, () => shown(tester) != null);
    final original = tester.widget<InlineContent>(find.byType(InlineContent).first).content;
    final count = impressions();
    await tester.runAsync(() => GravitySDK.instance.initialize(apiKey: 'list', section: 'list', gravityEventCallback: events.add));
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(requests, hasLength(1));
    expect(tester.widget<InlineContent>(find.byType(InlineContent).first).content, same(original));
    expect(impressions(), count);
    await finish(tester);
  });

  testWidgets('new session of the same user retains loaded inline list and impressions', (tester) async {
    cleanup(tester);
    GravitySDK.instance.setUser('list-user', 'first-session');
    await mount(tester);
    await drive(tester, () => shown(tester) != null);
    final original = tester.widget<InlineContent>(find.byType(InlineContent).first).content;
    final count = impressions();
    GravitySDK.instance.setUser('list-user', 'second-session');
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(requests, hasLength(1));
    expect(tester.widget<InlineContent>(find.byType(InlineContent).first).content, same(original));
    expect(impressions(), count);
    await finish(tester);
  });

  testWidgets('a failed list load of the previous session is repeated for the new one', (tester) async {
    cleanup(tester);
    GravitySDK.instance.setUser('list-user', 'first-session');
    final release = hold = Completer<void>();
    failHeld = true;
    await mount(tester);
    await drive(tester, () => requests.length == 1);
    GravitySDK.instance.setUser('list-user', 'second-session');
    release.complete();
    await drive(tester, () => shown(tester) != null);
    expect(requests, hasLength(2));
    expect(requests.last['user']['ses'], 'second-session');
    await finish(tester);
  });

  testWidgets('setUser during sibling build safely reloads inline list', (tester) async {
    cleanup(tester);
    var change = false;
    late StateSetter rebuild;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(builder: (_, set) {
      rebuild = set;
      return Column(children: [
        const SizedBox(height: 400, child: GravityInlineListWidget(group: 'A', pageContext: page)),
        Builder(builder: (_) {
          if (change) { change = false; GravitySDK.instance.setUser('next-user', 'next-session'); }
          return const SizedBox.shrink();
        }),
      ]);
    }))));
    await drive(tester, () => shown(tester) != null);
    rebuild(() => change = true);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await drive(tester, () => requests.length == 2 && shown(tester) != null);
    expect(requests.last['user']['custom'], 'next-user');
    await finish(tester);
  });

  for (final reset in [false, true]) {
    testWidgets('loaded inline list reloads identical parameters after ${reset ? 'resetUser' : 'setUser'}', (tester) async {
      cleanup(tester);
      await mount(tester);
      await drive(tester, () => shown(tester) != null);
      final original = tester.widget<InlineContent>(find.byType(InlineContent).first).content;
      if (reset) {
        await tester.runAsync(GravitySDK.instance.resetUser);
      } else {
        GravitySDK.instance.setUser('next-user', 'next-session');
      }
      await tester.pump();
      expect(shown(tester), isNull);
      await drive(tester, () => shown(tester) != null);
      expect(requests, hasLength(2));
      expect((requests.last['user'] as Map?)?['custom'], reset ? isNull : 'next-user');
      expect(identical(tester.widget<InlineContent>(find.byType(InlineContent).first).content, original), isFalse);
      await finish(tester);
    });
  }
  for (final parameter in ['group', 'pageContext']) {
    testWidgets(
      '$parameter change reloads once and resets same-content impressions; equal values do not',
      (tester) async {
        cleanup(tester);
        await mount(tester);
        await drive(tester, () => shown(tester) != null);
        final firstCount = impressions();
        expect(firstCount, greaterThan(0));
        await mount(tester, context: page.copyWith(attributes: {}));
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        expect(requests, hasLength(1));
        expect(impressions(), firstCount);
        await mount(
          tester,
          group: parameter == 'group' ? 'B' : 'A',
          context: parameter == 'pageContext'
              ? page.copyWith(location: '/next')
              : page,
        );
        expect(shown(tester), isNull);
        await drive(tester, () => shown(tester) != null);
        expect(requests, hasLength(2));
        expect(impressions(), greaterThan(firstCount));
        expect(
          (requests.last['data'] as List).single['group'],
          parameter == 'group' ? 'B' : 'A',
        );
        if (parameter == 'pageContext') {
          await drive(
            tester,
            () =>
                events
                    .whereType<ContentVisibleImpressionEvent>()
                    .where((e) => e.content.contentId == 'A-0')
                    .length ==
                2,
          );
        }
        if (parameter == 'pageContext') {
          await drive(
            tester,
            () => tracking.where((path) => path == '/visible/A-0').length == 2,
          );
          expect(
            tracking.where((path) => path == '/visible/A-0'),
            hasLength(2),
            reason: 'same WRIMP URL dispatches again on new load',
          );
        }
        await finish(tester);
      },
    );
  }
  testWidgets('null rules are omitted and equal rules do not reload', (tester) async {
    cleanup(tester);
    await mount(tester);
    await drive(tester, () => shown(tester) != null);
    expect(sentItem(0).containsKey('rules'), isFalse);
    await mount(tester, rules: rules('A'));
    expect(shown(tester), isNull);
    await drive(tester, () => shown(tester) != null);
    expect(sentItem(1)['rules'], jsonDecode(jsonEncode(rules('A'))));
    await mount(tester, rules: rules('A'));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(shown(tester), isNotNull);
    expect(requests, hasLength(2));
    await finish(tester);
  });
  testWidgets('changed rules reload the list from the first page', (tester) async {
    cleanup(tester);
    await mount(tester, rules: rules('A'));
    await drive(tester, () => shown(tester) != null);
    tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(2);
    await tester.pumpAndSettle();
    expect(shown(tester), 'A-2');
    await mount(tester, rules: rules('B'));
    expect(shown(tester), isNull);
    await drive(tester, () => shown(tester) != null);
    expect(shown(tester), 'A-0');
    expect(requests, hasLength(2));
    expect(sentItem(1)['rules'], jsonDecode(jsonEncode(rules('B'))));
    await finish(tester);
  });
  testWidgets('late answer for old rules is never shown', (tester) async {
    cleanup(tester);
    final pending = Completer<void>();
    hold = pending;
    addTearDown(() {
      if (!pending.isCompleted) pending.complete();
    });
    await mount(tester, rules: rules('A'));
    await drive(tester, () => requests.length == 1);
    await mount(tester, rules: rules('B'));
    await drive(tester, () => shown(tester) != null);
    final content = tester.widget<InlineContent>(find.byType(InlineContent).first).content;
    final loads = events.whereType<ContentLoadEvent>().length;
    pending.complete();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(tester.widget<InlineContent>(find.byType(InlineContent).first).content, same(content));
    expect(events.whereType<ContentLoadEvent>(), hasLength(loads));
    expect(requests, hasLength(2));
    await finish(tester);
  });
  testWidgets('reload after a user change sends the current rules', (tester) async {
    cleanup(tester);
    await mount(tester, rules: rules('A'));
    await drive(tester, () => shown(tester) != null);
    await mount(tester, rules: rules('B'));
    await drive(tester, () => shown(tester) != null);
    GravitySDK.instance.setUser('next-user', 'next-session');
    await tester.pump();
    await drive(tester, () => requests.length == 3 && shown(tester) != null);
    expect(requests.last['user']['custom'], 'next-user');
    expect(sentItem(2)['rules'], jsonDecode(jsonEncode(rules('B'))));
    await finish(tester);
  });
  testWidgets(
    'late old load cannot replace new group; paging back retains loaded-card ledger',
    (tester) async {
      cleanup(tester);
      final pending = Completer<void>();
      hold = pending;
      addTearDown(() {
        if (!pending.isCompleted) pending.complete();
      });
      await mount(tester);
      await drive(tester, () => requests.length == 1);
      await mount(tester, group: 'B');
      await drive(tester, () => shown(tester) == 'B-0');
      pending.complete();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(shown(tester), 'B-0');
      expect(events.whereType<ContentLoadEvent>().any((event) => event.content.contentId.startsWith('A-')), isFalse);
      final firstState = tester.state(find.byType(InlineContent).first);
      final controller = tester
          .widget<PageView>(find.byType(PageView))
          .controller!;
      for (final index in [3, 0, 3, 0]) {
        controller.jumpToPage(index);
        await tester.pumpAndSettle();
      }
      expect(
        identical(tester.state(find.byType(InlineContent).first), firstState),
        isFalse,
      );
      await drive(
        tester,
        () => tracking.where((p) => p == '/impression/B-3').isNotEmpty,
      );
      expect(tracking.where((p) => p == '/impression/B-0'), hasLength(1));
      expect(tracking.where((p) => p == '/impression/B-3'), hasLength(1));
      expect(
        events.whereType<ContentVisibleImpressionEvent>().where(
          (e) => e.content.contentId == 'B-0',
        ),
        hasLength(1),
      );
      final ids = events
          .whereType<ContentImpressionEvent>()
          .map((e) => e.content.contentId)
          .toList();
      expect(ids.where((id) => id == 'B-0'), hasLength(1));
      expect(ids.where((id) => id == 'B-3'), hasLength(1));
      expect(ids.any((id) => id.startsWith('A-')), isFalse);
      await finish(tester);
    },
  );
  testWidgets(
    'equal nested context ignores key order; in-place mutation reloads',
    (tester) async {
      cleanup(tester);
      final attributes = <String, Object>{
        'nested': <String, Object>{
          'a': 1,
          'b': [2, 3],
        },
      };
      await mount(tester, context: page.copyWith(attributes: attributes));
      await drive(tester, () => shown(tester) != null);
      await mount(
        tester,
        context: page.copyWith(
          attributes: {
            'nested': {
              'b': [2, 3],
              'a': 1,
            },
          },
        ),
      );
      expect(requests, hasLength(1));
      attributes['nested'] = {
        'a': 2,
        'b': [2, 3],
      };
      await mount(tester, context: page.copyWith(attributes: attributes));
      expect(shown(tester), isNull);
      await drive(tester, () => requests.length == 2 && shown(tester) != null);
      expect(requests.last['ctx']['attributes']['nested']['a'], 2);
      await finish(tester);
    },
  );
  testWidgets(
    'non-JSON context snapshot never throws during widget lifecycle',
    (tester) async {
      cleanup(tester);
      await mount(
        tester,
        context: page.copyWith(attributes: {'date': DateTime.utc(2026)}),
      );
      expect(tester.takeException(), isNull);
      await tester.pump();
      await mount(
        tester,
        context: page.copyWith(attributes: {'date': DateTime.utc(2027)}),
      );
      expect(tester.takeException(), isNull);
      await finish(tester);
    },
  );
  testWidgets(
    'paging back retains loaded-card ledger',
    (tester) async {
      cleanup(tester);
      await mount(tester, group: 'B');
      await drive(tester, () => shown(tester) == 'B-0');
      final firstState = tester.state(find.byType(InlineContent).first);
      final controller = tester
          .widget<PageView>(find.byType(PageView))
          .controller!;
      for (final index in [3, 0, 3, 0]) {
        controller.jumpToPage(index);
        await tester.pumpAndSettle();
      }
      expect(
        identical(tester.state(find.byType(InlineContent).first), firstState),
        isFalse,
      );
      await drive(
        tester,
        () => tracking.where((p) => p == '/impression/B-3').isNotEmpty,
      );
      expect(tracking.where((p) => p == '/impression/B-0'), hasLength(1));
      expect(tracking.where((p) => p == '/impression/B-3'), hasLength(1));
      expect(
        events.whereType<ContentVisibleImpressionEvent>().where(
          (e) => e.content.contentId == 'B-0',
        ),
        hasLength(1),
      );
      final ids = events
          .whereType<ContentImpressionEvent>()
          .map((e) => e.content.contentId)
          .toList();
      expect(ids.where((id) => id == 'B-0'), hasLength(1));
      expect(ids.where((id) => id == 'B-3'), hasLength(1));
      expect(ids.any((id) => id.startsWith('A-')), isFalse);
      await finish(tester);
    },
  );
}
