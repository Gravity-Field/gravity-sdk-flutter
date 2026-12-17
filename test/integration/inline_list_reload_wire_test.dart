import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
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
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: GravityInlineListWidget(
          key: const ValueKey('list'),
          group: group,
          pageContext: context,
        ),
      ),
    ),
  );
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
                          'onVisibleImpression': {
                            'action': 'visible_impression',
                          },
                        },
                        'events': [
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
