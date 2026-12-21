import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../support/loopback_http_overrides.dart';

void main() {
  final interval = VisibilityDetectorController.instance.updateInterval;
  final events = <TrackingEvent>[];
  final tracking = <String>[];
  late HttpServer server;
  var failures = 0;
  var chooses = 0;
  var multipleUrls = false;
  var includeUnshownContent = false;
  var contentDeliveryMethod = 'inline';
  Completer<void>? blockedVisible;
  var hostOnLoad = false;
  var hostEvents = false;
  void report(ContentLoadEvent event) =>
      GravitySDK.instance.sendContentEngagement(
        ContentVisibleImpressionEngagement(event.content, event.campaign),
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
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        tracking.add(request.uri.path);
        if (request.uri.path == '/vis') await blockedVisible?.future;
        request.response.statusCode =
            request.uri.path == '/vis' && failures-- > 0 ? 400 : 204;
      } else {
        chooses++;
        await utf8.decoder.bind(request).join();
        final prefix = 'http://127.0.0.1:${server.port}';
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'user': {'uid': 'inline', 'ses': 'session'},
            'data': [
              {
                'selector': 'slot',
                'payload': [
                  {
                    'campaignId': 'inline',
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      {
                        'contentId': 'same-content',
                        'contentType': 'native',
                        'deliveryMethod': contentDeliveryMethod,
                        'variables': {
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
                              'text': 'inline',
                              'style': <String, dynamic>{},
                            },
                          ],
                          'onLoad': {'action': 'load'},
                          'onImpression': {'action': 'impression'},
                          if (hostEvents) 'onClose': {'action': 'close'},
                          'onVisibleImpression': {
                            'action': 'visible_impression',
                          },
                        },
                        'events': [
                          {
                            'type': 'load',
                            'urls': ['$prefix/load'],
                          },
                          {
                            'type': 'impression',
                            'urls': ['$prefix/imp'],
                          },
                          if (hostEvents) ...[
                            {
                              'type': 'click',
                              'urls': ['$prefix/click'],
                            },
                            {
                              'type': 'close',
                              'urls': ['$prefix/close'],
                            },
                          ],
                          {
                            'type': 'visible_impression',
                            'urls': [
                              if (multipleUrls) '$prefix/a',
                              '$prefix/vis',
                            ],
                          },
                        ],
                      },
                      if (includeUnshownContent)
                        {
                          'contentId': 'unshown-content',
                          'placeholderId': 'another-placeholder',
                          'contentType': 'native',
                          'deliveryMethod': 'inline',
                          'variables': {
                            'onLoad': {'action': 'load'},
                            'onVisibleImpression': {
                              'action': 'visible_impression',
                            },
                          },
                          'events': [
                            {
                              'type': 'load',
                              'urls': ['$prefix/load-unshown'],
                            },
                            {
                              'type': 'visible_impression',
                              'urls': ['$prefix/unshown'],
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
      }
      await request.response.close();
    });
    await GravitySDK.instance.initialize(
      apiKey: 'local',
      section: 'inline',
      gravityEventCallback: (event) {
        events.add(event);
        if (hostOnLoad && event is ContentLoadEvent) report(event);
      },
    );
    GravitySDK.instance.setUser('inline', 'session');
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  tearDownAll(() async {
    VisibilityDetectorController.instance.updateInterval = interval;
    await server.close(force: true);
  });

  setUp(() {
    VisibilityDetectorController.instance.updateInterval = const Duration(
      days: 1,
    );
    events.clear();
    tracking.clear();
    failures = 0;
    chooses = 0;
    multipleUrls = false;
    includeUnshownContent = false;
    contentDeliveryMethod = 'inline';
    blockedVisible = null;
    hostOnLoad = false;
    hostEvents = false;
  });

  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> mount(
    WidgetTester tester, {
    int placements = 1,
    String location = '/one',
    bool list = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              for (var i = 0; i < placements; i++)
                if (list)
                  GravityInlineListWidget(
                    group: 'group',
                    pageContext: PageContext(
                      type: ContextType.other,
                      data: const [],
                      location: location,
                    ),
                  )
                else
                  GravityInlineWidget(
                    key: ValueKey(i),
                    selector: 'slot',
                    pageContext: PageContext(
                      type: ContextType.other,
                      data: const [],
                      location: location,
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
    await drain(tester);
  }

  void visible(WidgetTester tester) {
    for (final detector in tester.widgetList<VisibilityDetector>(
      find.byType(VisibilityDetector),
    )) {
      detector.onVisibilityChanged!(
        VisibilityInfo(
          key: detector.key!,
          size: const Size(100, 60),
          visibleBounds: const Rect.fromLTWH(0, 0, 100, 60),
        ),
      );
    }
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    VisibilityDetectorController.instance.notifyNow();
    await tester.pump();
  }

  for (final list in [false, true]) {
    for (final dispose in [false, true]) {
      testWidgets('manual visibility retries after dispose=$dispose list=$list for same user', (tester) async {
        failures = 1;
        multipleUrls = true;
        await mount(tester, list: list);
        final event = events.whereType<ContentLoadEvent>().single;
        visible(tester);
        await drain(tester);
        expect(tracking.where((url) => url == '/vis'), hasLength(1));
        if (dispose) {
          await finish(tester);
        } else {
          await mount(tester, location: '/two', list: list);
        }
        report(event);
        await drain(tester);
        expect(tracking.where((url) => url == '/a'), hasLength(1));
        expect(tracking.where((url) => url == '/vis'), hasLength(2));
        GravitySDK.instance.setUser('next-user', 'next-session');
        report(event);
        await drain(tester);
        expect(tracking.where((url) => url == '/a'), hasLength(1));
        expect(tracking.where((url) => url == '/vis'), hasLength(2));
        await finish(tester);
      });
    }
  }

  for (final hostFirst in [true, false]) {
    testWidgets(
      '${hostFirst ? "host" : "SDK"} first shares request but preserves SDK callback',
      (tester) async {
        hostOnLoad = hostFirst;
        await mount(tester);
        expect(events.whereType<ContentLoadEvent>(), hasLength(1));
        visible(tester);
        if (!hostFirst) report(events.whereType<ContentLoadEvent>().single);
        report(events.whereType<ContentLoadEvent>().single);
        visible(tester);
        await drain(tester);
        expect(tracking.where((u) => u == '/vis'), hasLength(1));
        expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
        await finish(tester);
      },
    );
  }

  for (final dispose in [false, true]) {
    testWidgets('host events of the same user are sent after dispose=$dispose', (tester) async {
      hostEvents = true;
      await mount(tester);
      final event = events.whereType<ContentLoadEvent>().single;
      final prefix = 'http://127.0.0.1:${server.port}';
      final slot = Slot.fromJson({
        'item': <String, dynamic>{},
        'fallback': false,
        'strId': 1,
        'slotId': 'slot',
        'events': [
          {'type': 'click', 'urls': ['$prefix/product-click']},
          {'type': 'visible_impression', 'urls': ['$prefix/product-visible']},
        ],
      });
      void reportAll() {
        final sdk = GravitySDK.instance;
        sdk.sendContentEngagement(ContentImpressionEngagement(event.content, event.campaign));
        sdk.sendContentEngagement(ContentClickEngagement(event.content, event.campaign));
        sdk.sendContentEngagement(ContentCloseEngagement(event.content, event.campaign));
        sdk.sendProductEngagement(ProductClickEngagement(slot, event.content, event.campaign));
        sdk.sendProductEngagement(ProductVisibleImpressionEngagement(slot, event.content, event.campaign));
      }

      if (dispose) {
        await finish(tester);
      } else {
        await mount(tester, location: '/two');
      }
      const expected = ['/click', '/close', '/imp', '/product-click', '/product-visible'];
      tracking.clear();
      reportAll();
      await drain(tester);
      expect(tracking..sort(), expected);
      GravitySDK.instance.setUser('next-user-$dispose', 'next-session');
      await drain(tester);
      tracking.removeWhere((path) => path == '/load' || path == '/imp');
      final before = tracking.length;
      reportAll();
      await drain(tester);
      expect(tracking, hasLength(before), reason: 'another user must not inherit them');
      await finish(tester);
    });
  }

  testWidgets('two coalesced placements have independent claims', (
    tester,
  ) async {
    hostOnLoad = true;
    await mount(tester, placements: 2);
    expect(events.whereType<ContentLoadEvent>(), hasLength(2));
    expect(chooses, 1);
    visible(tester);
    await drain(tester);
    expect(tracking.where((u) => u == '/vis'), hasLength(2));
    expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(2));
    final contents = events
        .whereType<ContentLoadEvent>()
        .map((e) => e.content)
        .toList();
    expect(identical(contents[0], contents[1]), isFalse);
    await finish(tester);
  });

  testWidgets('new load and another user receive fresh claims', (tester) async {
    hostOnLoad = true;
    await mount(tester);
    visible(tester);
    await drain(tester);
    await mount(tester, location: '/two');
    visible(tester);
    await drain(tester);
    GravitySDK.instance.setUser('another', 'session');
    await mount(tester, location: '/three');
    visible(tester);
    await drain(tester);
    expect(tracking.where((u) => u == '/vis'), hasLength(3));
    expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(3));
    await finish(tester);
  });

  for (final hostFirst in [true, false]) {
    testWidgets(
      'failed ${hostFirst ? "host" : "SDK"} delivery releases claim for other reporter',
      (tester) async {
        failures = 1;
        hostOnLoad = hostFirst;
        await mount(tester);
        if (hostFirst) {
          visible(tester);
        } else {
          visible(tester);
          await drain(tester);
          report(events.whereType<ContentLoadEvent>().single);
        }
        await drain(tester);
        report(events.whereType<ContentLoadEvent>().single);
        await drain(tester);
        expect(tracking.where((u) => u == '/vis'), hasLength(2));
        expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
        await finish(tester);
      },
    );
  }

  testWidgets('partial failure retries only the failed URL', (tester) async {
    multipleUrls = true;
    failures = 1;
    hostOnLoad = true;
    await mount(tester);
    expect(tracking.where((u) => u == '/a'), hasLength(1));
    expect(tracking.where((u) => u == '/vis'), hasLength(1));
    visible(tester);
    await drain(tester);
    report(events.whereType<ContentLoadEvent>().single);
    await drain(tester);
    expect(tracking.where((u) => u == '/a'), hasLength(1));
    expect(tracking.where((u) => u == '/vis'), hasLength(2));
    expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
    await finish(tester);
  });

  testWidgets(
    'in-flight failure holds every URL claim until delivery finishes',
    (tester) async {
      multipleUrls = true;
      failures = 1;
      hostOnLoad = true;
      final blocked = Completer<void>();
      blockedVisible = blocked;
      addTearDown(() {
        if (!blocked.isCompleted) blocked.complete();
      });
      await mount(tester);
      final event = events.whereType<ContentLoadEvent>().single;
      visible(tester);
      report(event);
      report(event);
      await drain(tester);
      expect(tracking.where((u) => u == '/a'), hasLength(1));
      expect(tracking.where((u) => u == '/vis'), hasLength(1));
      blocked.complete();
      await drain(tester);
      report(event);
      await drain(tester);
      report(event);
      await drain(tester);
      expect(tracking.where((u) => u == '/a'), hasLength(1));
      expect(tracking.where((u) => u == '/vis'), hasLength(2));
      expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
      await finish(tester);
    },
  );

  testWidgets('content not selected from the same response stays unmanaged', (
    tester,
  ) async {
    includeUnshownContent = true;
    await mount(tester);
    final unshown = events.whereType<ContentLoadEvent>().singleWhere(
      (event) => event.content.contentId == 'unshown-content',
    );
    report(unshown);
    report(unshown);
    visible(tester);
    await drain(tester);
    expect(tracking.where((u) => u == '/unshown'), hasLength(2));
    expect(tracking.where((u) => u == '/vis'), hasLength(1));
    expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
    await finish(tester);
  });

  testWidgets(
    'unexpected delivery error releases claim without an unhandled future',
    (tester) async {
      await mount(tester);
      GravityRepo.triggerEventUrlsObserver = (urls) {
        if (urls.any((url) => url.endsWith('/vis'))) {
          throw StateError('delivery observer failure');
        }
      };
      addTearDown(() => GravityRepo.triggerEventUrlsObserver = null);
      report(events.whereType<ContentLoadEvent>().single);
      await drain(tester);
      GravityRepo.triggerEventUrlsObserver = null;
      visible(tester);
      await drain(tester);
      expect(tracking.where((u) => u == '/vis'), hasLength(1));
      expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
      await finish(tester);
    },
  );

  testWidgets('standalone content keeps repeated host report behavior', (
    tester,
  ) async {
    final response = GravitySDK.instance.getContentBySelector(
      selector: 'slot',
      pageContext: PageContext(
        type: ContextType.other,
        data: const [],
        location: '/standalone',
      ),
    );
    await drain(tester);
    await response;
    final event = events.whereType<ContentLoadEvent>().single;
    report(event);
    report(event);
    await drain(tester);
    expect(tracking.where((u) => u == '/vis'), hasLength(2));
    expect(events.whereType<ContentVisibleImpressionEvent>(), isEmpty);
  });

  testWidgets(
    'host reports for an in-app window keep their existing behavior',
    (tester) async {
      contentDeliveryMethod = 'modal';
      final response = GravitySDK.instance.getContentByCampaignId(
        campaignId: 'inline',
        pageContext: const PageContext(
          type: ContextType.other,
          data: [],
          location: '/window',
        ),
      );
      await drain(tester);
      await response;
      final event = events.whereType<ContentLoadEvent>().single;
      expect(event.content.deliveryMethod, DeliveryMethod.modal);
      report(event);
      report(event);
      await drain(tester);
      expect(tracking.where((u) => u == '/vis'), hasLength(2));
      expect(events.whereType<ContentVisibleImpressionEvent>(), isEmpty);
    },
  );

  testWidgets('list card keeps one callback per load with host first', (
    tester,
  ) async {
    hostOnLoad = true;
    await mount(tester, list: true);
    visible(tester);
    visible(tester);
    await drain(tester);
    expect(tracking.where((u) => u == '/vis'), hasLength(1));
    expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(1));
    await finish(tester);
  });
}
