import 'package:gravity_sdk/src/utils/campaign_content_binding.dart';
import 'dart:async';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/forms/submit_executor.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../support/loopback_http_overrides.dart';

class _Products extends ProductWidgetBuilder {
  const _Products(this.clicked);
  final List<String> clicked;
  @override
  Widget build({
    required BuildContext context,
    required Slot product,
    required CampaignContent content,
    required Campaign campaign,
  }) => GestureDetector(
    onTap: () {
      clicked.add(product.item['sku'] as String);
      GravitySDK.instance.sendProductEngagement(
        ProductClickEngagement(product, content, campaign),
      );
    },
    child: SizedBox(
      width: 60,
      height: 60,
      child: Text('product-${product.item['sku']}'),
    ),
  );
}

void main() {
  final sdk = GravitySDK.instance;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/empty',
  );
  late HttpServer server;
  final chosen = <String>[];
  final impressions = <String>[];
  var emptyMode = 'empty';
  var allEmpty = false;
  var noCampaigns = false;
  var serial = 0;
  var lowDelay = 0;
  var highDelay = 1000;
  var highMode = 'empty';
  var prependOtherVariation = false;
  var splitData = false;
  var autoTooltipSelector = false;
  var highId = 'high';
  var anchorHeight = 40.0;
  final selectorRequests = <String>[];
  void Function()? onHigh;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'empty',
      packageName: 'test.empty',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'test',
      id: 'test',
    );
    Api.retryDelays = const [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        if (request.uri.path == '/background.png') {
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
            ),
          );
          await request.response.close();
          return;
        }
        impressions.add(request.uri.path);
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
            'campaigns': noCampaigns
                ? []
                : [
                    {'campaignId': 'low', 'priority': 1, 'delayTime': lowDelay},
                    {
                      'campaignId': highId,
                      'priority': 2,
                      'delayTime': highDelay,
                    },
                  ],
          }),
        );
      } else {
        final selector = (body['data'] as List).single['selector'] as String?;
        if (selector != null) selectorRequests.add(selector);
        final id =
            (body['data'] as List).single['campaignId'] as String? ?? 'high';
        chosen.add(id);
        if (id == 'high') onHigh?.call();
        final empty =
            (id == 'high' &&
                ![
                  'elements',
                  'inline',
                  'tooltip',
                  'unknown-elements',
                  'products-no-slots',
                  'products-no-builder',
                  'unknown-method',
                  'snackbar',
                ].contains(highMode)) ||
            allEmpty;
        request.response.write(
          jsonEncode({
            'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
            'data': [
              if (splitData)
                {
                  'payload': [
                    {
                      'campaignId': 'other',
                      'experienceId': 'other-e',
                      'variationId': 'other-v',
                      'decisionId': 'other-d',
                      'contents': [
                        {
                          'contentId': 'other',
                          'contentType': 'native',
                          'deliveryMethod': 'modal',
                          'variables': {
                            'elements': [
                              {
                                'type': 'text',
                                'text': 'Other content',
                                'style': {},
                              },
                            ],
                          },
                        },
                      ],
                    },
                  ],
                },
              {
                if (autoTooltipSelector) 'selector': 'tip',
                'payload': [
                  if (prependOtherVariation)
                    {
                      'campaignId': 'other',
                      'experienceId': 'other-e',
                      'variationId': 'other-v',
                      'decisionId': 'other-d',
                      'contents': [
                        {
                          'contentId': 'other',
                          'deliveryMethod': 'modal',
                          'contentType': 'native',
                          'variables': {
                            'onLoad': {'action': 'load'},
                            'elements': [
                              {
                                'type': 'text',
                                'text': 'Other content',
                                'style': {},
                              },
                            ],
                          },
                          'events': [
                            {'type': 'load', 'urls': []},
                          ],
                        },
                      ],
                    },
                  {
                    'campaignId': id,
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      {
                        'contentId': id,
                        'deliveryMethod':
                            id == 'high' &&
                                [
                                  'json',
                                  'inline',
                                  'tooltip',
                                  'unknown-method',
                                  'snackbar',
                                ].contains(highMode)
                            ? highMode
                            : 'modal',
                        'contentType': 'native',
                        if (id == 'high' && highMode.startsWith('products-'))
                          'products': {
                            'strategyId': 's',
                            'fallback': false,
                            'slots': [
                              if (highMode == 'products-no-builder')
                                {
                                  'item': {'id': 'p'},
                                  'fallback': false,
                                  'strId': 1,
                                },
                            ],
                          },
                        'variables': {
                          'onLoad': {'action': 'load'},
                          'frameUI': {
                            'container': {
                              if (id == 'high' && highMode == 'background')
                                'style': {
                                  'backgroundImage':
                                      'http://127.0.0.1:${server.port}/background.png',
                                },
                            },
                          },
                          if (!empty || emptyMode == 'empty')
                            'elements': empty
                                ? []
                                : [
                                    {
                                      'type':
                                          id == 'high' &&
                                              highMode == 'unknown-elements'
                                          ? 'future-element'
                                          : id == 'high' &&
                                                highMode.startsWith('products-')
                                          ? 'products-container'
                                          : 'text',
                                      'text': id == 'high'
                                          ? 'High content'
                                          : 'Low content',
                                      'style': {},
                                    },
                                  ],
                        },
                        'events': [
                          {'type': 'load', 'urls': []},
                          {
                            'type': 'impression',
                            'urls': [
                              'http://127.0.0.1:${server.port}/impression/$id',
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
      }
      await request.response.close();
    });
    await sdk.initialize(apiKey: 'local', section: 'local');
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    serial++;
    await sdk.initialize(apiKey: 'local', section: 'local');
    await sdk.resetUser();
    sdk.unlockPresentation();
    chosen.clear();
    impressions.clear();
    onHigh = null;
    allEmpty = false;
    noCampaigns = false;
    lowDelay = 0;
    highDelay = 1000;
    highMode = 'empty';
    prependOtherVariation = false;
    splitData = false;
    autoTooltipSelector = false;
    highId = 'high';
    anchorHeight = 40;
    selectorRequests.clear();
    emptyMode = 'empty';
  });
  tearDownAll(() => server.close(force: true));
  tearDown(() {
    sdk.gravityEventCallback = null;
  });

  Future<BuildContext> host(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return Scaffold(
              body: autoTooltipSelector
                  ? Center(
                      child: GravityAnchor(
                        selector: 'tip',
                        builder: (_, onReady) {
                          return SizedBox(width: 40, height: anchorHeight);
                        },
                      ),
                    )
                  : null,
            );
          },
        ),
      ),
    );
    return context;
  }

  Future<void> show(BuildContext context, bool event) => event
      ? sdk.triggerEvent(
          context: context,
          events: [CustomEvent(type: 'custom-v1', name: 'test')],
          pageContext: page,
        )
      : sdk.trackView(context: context, pageContext: page);

  Future<void> configure(
    WidgetTester tester,
    InAppPreparation? preparation,
  ) async {
    await tester.runAsync(
      () => sdk.initialize(
        apiKey: 'local',
        section: 'local',
        inAppPreparation: preparation,
      ),
    );
  }

  CampaignContent filled(String id, {int? step, String method = 'modal'}) =>
      CampaignContent.fromJson({
        'contentId': id,
        'contentType': 'native',
        'deliveryMethod': method,
        'step': step,
        if (method == 'snackbar') 'templateSystemName': 'snackbar-1',
        'variables': {
          'frameUI': {
            'container': {'style': <String, dynamic>{}},
            'params': {'duration': 30},
          },
          'onLoad': {'action': 'load'},
          'onImpression': {'action': 'impression'},
          'elements': [
            {
              'type': 'text',
              'text': id,
              'style': {'fontSize': 16},
            },
          ],
        },
        'events': [
          {'type': 'load', 'urls': []},
          {'type': 'impression', 'urls': []},
        ],
      });

  Future<void> clean(WidgetTester tester) async {
    TooltipOverlay.dismiss();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    AnchorRegistry.instance.clear();
  }

  for (final event in [false, true]) {
    testWidgets(
      'preparation after load can fill empty automatic content (event=$event)',
      (tester) async {
        highDelay = 0;
        final order = <String>[];
        await configure(
          tester,
          InAppPreparation(
            handler: (content, campaign) async {
              order.add('prepare');
              expect(order.first, 'load');
              expect(impressions, isEmpty);
              expect(campaign.payload.first.campaignId, 'high');
              return filled('replacement');
            },
          ),
        );
        sdk.gravityEventCallback = (event) {
          if (event is ContentLoadEvent) order.add('load');
        };
        final context = await host(tester);
        await tester.runAsync(() => show(context, event));
        await tester.pumpAndSettle();
        expect(chosen, ['high']);
        expect(find.text('replacement'), findsOneWidget);
        late Future<bool> dismissal;
        await tester.runAsync(() async {
          dismissal = sdk.dismissInApp('replacement');
        });
        await tester.pumpAndSettle();
        expect(await tester.runAsync(() => dismissal), isTrue);
        await clean(tester);
      },
    );
    for (final mode in ['null', 'error', 'timeout', 'invalid', 'empty']) {
      testWidgets(
        'automatic $mode skips candidate without presentation events (event=$event)',
        (tester) async {
          highDelay = 0;
          highMode = 'elements';
          final events = <TrackingEvent>[];
          await configure(
            tester,
            InAppPreparation(
              timeout: mode == 'invalid'
                  ? Duration.zero
                  : const Duration(milliseconds: 5),
              handler: (content, _) async {
                if (content.contentId == 'low') return content;
                switch (mode) {
                  case 'error':
                    throw StateError('host');
                  case 'timeout':
                    await Future<void>.delayed(
                      const Duration(milliseconds: 15),
                    );
                    return content;
                  case 'empty':
                    return CampaignContent.fromJson({
                      'contentId': 'empty',
                      'contentType': 'native',
                      'deliveryMethod': 'modal',
                      'variables': <String, dynamic>{},
                    });
                  default:
                    return null;
                }
              },
            ),
          );
          sdk.gravityEventCallback = events.add;
          final context = await host(tester);
          await tester.runAsync(() => show(context, event));
          await tester.pumpAndSettle();
          expect(chosen, ['high', 'low']);
          expect(find.text('High content'), findsNothing);
          expect(
            find.text('Low content'),
            mode == 'invalid' ? findsNothing : findsOneWidget,
          );
          expect(
            events.where(
              (e) =>
                  e is ContentImpressionEvent && e.content.contentId == 'high',
            ),
            isEmpty,
          );
          expect(
            events.where(
              (e) => e is ContentCloseEvent && e.content.contentId == 'high',
            ),
            isEmpty,
          );
          expect(impressions.where((p) => p.endsWith('/high')), isEmpty);
          await clean(tester);
        },
      );
    }
  }

  testWidgets('headless and manually fetched contents never prepare', (
    tester,
  ) async {
    var calls = 0;
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) async {
          calls++;
          return c;
        },
      ),
    );
    await tester.runAsync(
      () => sdk.getContentByCampaignId(campaignId: 'high', pageContext: page),
    );
    await tester.runAsync(() => sdk.trackViewNoShow(pageContext: page));
    await tester.runAsync(
      () => sdk.triggerEventNoShow(
        pageContext: page,
        events: [CustomEvent(type: 'test', name: 'test')],
      ),
    );
    expect(calls, 0);
  });

  for (final invalidation in [
    'user',
    'initialize',
    'lock',
    'unmount',
    'screen',
  ]) {
    testWidgets(
      'waiting preparation retires on $invalidation and ignores late result',
      (tester) async {
        highDelay = 0;
        highMode = 'elements';
        final pending = Completer<CampaignContent?>();
        var calls = 0;
        await configure(
          tester,
          InAppPreparation(
            handler: (c, _) {
              calls++;
              return pending.future;
            },
          ),
        );
        final context = await host(tester);
        Future<void>? work;
        await tester.runAsync(() async {
          work = show(context, false);
          for (var i = 0; i < 100 && calls == 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        });
        expect(calls, 1);
        expect(find.text('High content'), findsNothing);
        if (invalidation == 'user') {
          await tester.runAsync(() => sdk.resetUser());
        }
        if (invalidation == 'initialize') await configure(tester, null);
        if (invalidation == 'lock') sdk.lockPresentation();
        if (invalidation == 'unmount') await clean(tester);
        if (invalidation == 'screen') {
          noCampaigns = true;
          await tester.runAsync(
            () => sdk.trackView(
              context: context,
              pageContext: page.copyWith(location: '/new'),
            ),
          );
        }
        pending.complete(filled('late'));
        await tester.runAsync(() => work!);
        await tester.pumpAndSettle();
        expect(find.text('late'), findsNothing);
        expect(impressions, isEmpty);
        sdk.unlockPresentation();
        await configure(tester, null);
        await clean(tester);
      },
    );
  }

  testWidgets('explicit selector prepares once and can fill empty content', (
    tester,
  ) async {
    var calls = 0;
    final order = <String>[];
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) async {
          calls++;
          order.add('prepare');
          expect(order.first, 'load');
          return filled('explicit');
        },
      ),
    );
    sdk.gravityEventCallback = (event) {
      if (event is ContentLoadEvent) order.add('load');
    };
    final context = await host(tester);
    await tester.runAsync(
      () => sdk.fetchAnchorContent(
        context: context,
        selector: 'explicit',
        pageContext: page,
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('explicit'), findsOneWidget);
    await clean(tester);
  });

  testWidgets('automatic tooltip uses prepared result and visible anchor', (
    tester,
  ) async {
    highMode = 'tooltip';
    highDelay = 0;
    autoTooltipSelector = true;
    var calls = 0;
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) async {
          calls++;
          return filled('prepared-tip', method: 'tooltip');
        },
      ),
    );
    final context = await host(tester);
    await tester.runAsync(() => show(context, false));
    for (var i = 0; i < 10; i++) {
      await tester.pump();
    }
    expect(calls, 1);
    expect(TooltipOverlay.isShowing, isTrue);
    await clean(tester);
  });

  for (final (method, close) in [
    for (final method in ['modal', 'bottom_sheet', 'full_screen', 'snackbar'])
      for (final close in [true, false]) (method, close),
  ]) {
    testWidgets(
      'every $method step prepares and skipped target obeys closeOnClick=$close',
      (tester) async {
        var calls = 0;
        final pending = Completer<CampaignContent?>();
        await configure(
          tester,
          InAppPreparation(
            handler: (c, _) {
              calls++;
              return calls == 1 ? Future.value(c) : pending.future;
            },
          ),
        );
        final context = await host(tester);
        final source = filled('source', method: 'inline');
        final first = filled('first', step: 1, method: method);
        final second = filled('second', step: 2, method: method);
        final campaign = Campaign.fromJson({
          'payload': [
            {
              'campaignId': 'steps',
              'experienceId': 'e',
              'variationId': 'v',
              'decisionId': 'd',
              'contents': [],
            },
          ],
        });
        campaign.payload.first.contents.addAll([source, first, second]);
        sdk.openStep(
          context: context,
          onClick: OnClick(action: Action.openStep, step: 1),
          currentContent: source,
          campaign: campaign,
        );
        await tester.pumpAndSettle();
        expect(calls, 1);
        expect(find.text('first'), findsOneWidget);
        final stepContext = tester.element(find.text('first'));
        sdk.openStep(
          context: stepContext,
          onClick: OnClick(
            action: Action.openStep,
            step: 2,
            closeOnClick: close,
          ),
          currentContent: first,
          campaign: campaign,
        );
        await tester.pump();
        expect(calls, 2);
        expect(find.text('first'), findsOneWidget);
        sdk.openStep(
          context: stepContext,
          onClick: OnClick(action: Action.openStep, step: 2),
          currentContent: first,
          campaign: campaign,
        );
        await tester.pump();
        expect(calls, 2);
        pending.complete(null);
        await tester.pumpAndSettle();
        expect(find.text('first'), close ? findsNothing : findsOneWidget);
        bool? dismissed;
        unawaited(sdk.dismissInApp('first').then((v) => dismissed = v));
        await tester.pumpAndSettle();
        expect(dismissed, !close);
        await clean(tester);
      },
    );
  }

  testWidgets('without handler open_step still attaches synchronously', (
    tester,
  ) async {
    final context = await host(tester);
    final source = filled('source', method: 'inline');
    final target = filled('sync', step: 1);
    final campaign = Campaign.fromJson({
      'payload': [
        {
          'campaignId': 'sync',
          'experienceId': 'e',
          'variationId': 'v',
          'decisionId': 'd',
          'contents': [],
        },
      ],
    });
    campaign.payload.first.contents.addAll([source, target]);
    sdk.openStep(
      context: context,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: source,
      campaign: campaign,
    );
    // Registration of the SDK route happens in the same stack, before a pump.
    expect(Navigator.of(context).canPop(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('sync'), findsOneWidget);
    await clean(tester);
  });
  testWidgets('preparation owns one slot and releases it after skip', (
    tester,
  ) async {
    highDelay = 0;
    highMode = 'elements';
    final pending = Completer<CampaignContent?>();
    var calls = 0;
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) {
          calls++;
          return calls == 1 ? pending.future : Future.value(null);
        },
      ),
    );
    final context = await host(tester);
    Future<void>? first;
    await tester.runAsync(() async {
      first = show(context, false);
      while (calls == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });
    await tester.runAsync(
      () => sdk.fetchAnchorContent(
        context: context,
        selector: 'competing',
        pageContext: page,
      ),
    );
    expect(calls, 1);
    expect(impressions, isEmpty);
    pending.complete(null);
    await tester.runAsync(() => first!);
    final before = calls;
    await tester.runAsync(
      () => sdk.fetchAnchorContent(
        context: context,
        selector: 'retry',
        pageContext: page,
      ),
    );
    expect(calls, before + 1);
    await clean(tester);
  });

  testWidgets('closed source never reopens after late step preparation', (
    tester,
  ) async {
    var calls = 0;
    final pending = Completer<CampaignContent?>();
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) {
          calls++;
          return calls == 1 ? Future.value(c) : pending.future;
        },
      ),
    );
    final context = await host(tester);
    final source = filled('source', method: 'inline');
    final first = filled('first', step: 1);
    final second = filled('second', step: 2);
    final campaign = Campaign.fromJson({
      'payload': [
        {
          'campaignId': 'steps',
          'experienceId': 'e',
          'variationId': 'v',
          'decisionId': 'd',
          'contents': [],
        },
      ],
    });
    campaign.payload.first.contents.addAll([source, first, second]);
    sdk.openStep(
      context: context,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: source,
      campaign: campaign,
    );
    await tester.pumpAndSettle();
    sdk.openStep(
      context: tester.element(find.text('first')),
      onClick: OnClick(action: Action.openStep, step: 2),
      currentContent: first,
      campaign: campaign,
    );
    await tester.pump();
    unawaited(sdk.dismissInApp('first'));
    await tester.pumpAndSettle();
    pending.complete(second);
    await tester.pumpAndSettle();
    expect(find.text('second'), findsNothing);
    await clean(tester);
  });

  testWidgets('filtered products never build, click or record visibility', (
    tester,
  ) async {
    highDelay = 0;
    final visible = <String>[];
    final clicked = <String>[];
    final interval = VisibilityDetectorController.instance.updateInterval;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    addTearDown(
      () => VisibilityDetectorController.instance.updateInterval = interval,
    );
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) async => CampaignContent.fromJson({
          'contentId': 'products',
          'deliveryMethod': 'modal',
          'contentType': 'native',
          'variables': {
            'elements': [
              {
                'type': 'products-container',
                'style': {
                  'size': {'height': 80},
                },
              },
            ],
          },
          'products': {
            'strategyId': 's',
            'fallback': false,
            'slots': [
              for (final sku in ['A', 'B', 'C'])
                {
                  'item': {'sku': sku},
                  'slotId': sku,
                  'strId': 1,
                  'fallback': false,
                  'events': [
                    {'type': 'visible_impression', 'urls': []},
                    {'type': 'click', 'urls': []},
                  ],
                },
            ],
          },
        }).filteringProducts((slot) => slot.item['sku'] != 'B'),
      ),
    );
    sdk.productWidgetBuilder = _Products(clicked);
    sdk.gravityEventCallback = (event) {
      if (event is ProductImpressionEvent) {
        visible.add(event.slot.item['sku'] as String);
      }
    };
    addTearDown(() => sdk.productWidgetBuilder = null);
    final context = await host(tester);
    await tester.runAsync(() => show(context, false));
    await tester.pumpAndSettle();
    expect(find.text('product-A'), findsOneWidget);
    expect(find.text('product-B'), findsNothing);
    expect(find.text('product-C'), findsOneWidget);
    await tester.tap(find.text('product-A'));
    await tester.tap(find.text('product-C'));
    await tester.pump();
    expect(visible.toSet(), {'A', 'C'});
    expect(clicked, ['A', 'C']);
    await clean(tester);
  });

  testWidgets(
    'replacement form keeps original campaign ownership and new dismiss id',
    (tester) async {
      highDelay = 0;
      await configure(
        tester,
        InAppPreparation(
          handler: (c, _) async => CampaignContent.fromJson({
            'contentId': 'replacement-form',
            'deliveryMethod': 'modal',
            'contentType': 'native',
            'variables': {
              'elements': [
                {
                  'type': 'text-input',
                  'attributeName': 'answer',
                  'style': <String, dynamic>{},
                },
              ],
            },
          }),
        ),
      );
      final context = await host(tester);
      await tester.runAsync(() => show(context, false));
      await tester.pumpAndSettle();
      final modal = tester.widget<ModalContent>(find.byType(ModalContent));
      expect(modal.session!.hasFormElements, isTrue);
      expect(presentationContentOf(modal.content).contentId, 'high');
      final submitted = <Map<String, dynamic>>[];
      GravityRepo.eventOverride = (events, _) async {
        submitted.addAll(events.map((e) => e.toJson()));
        return const CampaignIdsResponse(user: User());
      };
      addTearDown(() => GravityRepo.eventOverride = null);
      await SubmitExecutor().execute(
        onClick: OnClick.fromJson({
          'action': 'submit_form',
          'event': {'type': 'custom', 'name': 'answer'},
          'default': {
            'do': [
              {'effect': 'none'},
            ],
          },
        }),
        content: modal.content,
        campaign: modal.campaign,
        session: modal.session!,
        context: tester.element(find.byType(ModalContent)),
      );
      await tester.pump();
      expect(submitted.single['customProps']['campaignId'], 'high');
      expect(submitted.single['customProps']['experienceId'], 'e');
      late Future<bool> dismissal;
      await tester.runAsync(() async {
        dismissal = sdk.dismissInApp('replacement-form');
      });
      await tester.pumpAndSettle();
      expect(await tester.runAsync(() => dismissal), isTrue);
      await clean(tester);
    },
  );

  testWidgets(
    'reinitialize releases pending slot before the old handler finishes',
    (tester) async {
      highDelay = 0;
      highMode = 'elements';
      final pending = Completer<CampaignContent?>();
      var calls = 0;
      await configure(
        tester,
        InAppPreparation(
          handler: (c, _) {
            calls++;
            return pending.future;
          },
        ),
      );
      final context = await host(tester);
      Future<void>? work;
      await tester.runAsync(() async {
        work = show(context, false);
        while (calls == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      });
      await configure(
        tester,
        InAppPreparation(handler: (c, _) async => filled('new-owner')),
      );
      await tester.runAsync(
        () => sdk.fetchAnchorContent(
          context: context,
          selector: 'new-owner',
          pageContext: page,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('new-owner'), findsOneWidget);
      pending.complete(filled('old-owner'));
      await tester.runAsync(() => work!);
      await tester.pumpAndSettle();
      expect(find.text('old-owner'), findsNothing);
      await clean(tester);
    },
  );

  testWidgets('tooltip anchor is checked again after preparation', (
    tester,
  ) async {
    highMode = 'tooltip';
    highDelay = 0;
    autoTooltipSelector = true;
    var calls = 0;
    final pending = Completer<CampaignContent?>();
    await configure(
      tester,
      InAppPreparation(
        handler: (c, _) {
          calls++;
          return pending.future;
        },
      ),
    );
    final context = await host(tester);
    Future<void>? work;
    await tester.runAsync(() async {
      work = show(context, false);
      while (calls == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });
    AnchorRegistry.instance.unregister('tip');
    pending.complete(filled('late-tip', method: 'tooltip'));
    await tester.runAsync(() => work!);
    await tester.pumpAndSettle();
    expect(TooltipOverlay.isShowing, isFalse);
    expect(impressions, isEmpty);
    await clean(tester);
  });
  testWidgets(
    'form open_step awaits preparation and remains editable after skip',
    (tester) async {
      highDelay = 0;
      var calls = 0;
      final pending = Completer<CampaignContent?>();
      final next = filled('form-target', step: 1);
      await configure(
        tester,
        InAppPreparation(
          handler: (c, _) async {
            calls++;
            if (calls > 1) return pending.future;
            return CampaignContent.fromJson({
              'contentId': 'form-source',
              'deliveryMethod': 'modal',
              'contentType': 'native',
              'variables': {
                'elements': [
                  {
                    'type': 'text-input',
                    'attributeName': 'answer',
                    'style': <String, dynamic>{},
                  },
                ],
              },
            });
          },
        ),
      );
      final context = await host(tester);
      await tester.runAsync(() => show(context, false));
      await tester.pumpAndSettle();
      final modal = tester.widget<ModalContent>(find.byType(ModalContent));
      modal.campaign.payload.first.contents.add(next);
      final submit = SubmitExecutor().execute(
        onClick: OnClick.fromJson({
          'action': 'submit_form',
          'event': {'type': 'test', 'name': 'answer'},
          'default': {
            'do': [
              {'effect': 'open_step', 'step': 1},
            ],
          },
        }),
        content: modal.content,
        campaign: modal.campaign,
        session: modal.session!,
        context: tester.element(find.byType(ModalContent)),
      );
      await tester.pump();
      expect(calls, 2);
      expect(modal.session!.isSubmitting, isTrue);
      modal.session!.setValue('answer', 'editable');
      pending.complete(null);
      await submit;
      await tester.pump();
      expect(modal.session!.isSubmitting, isFalse);
      expect(modal.session!.valueOf('answer'), 'editable');
      expect(find.byType(ModalContent), findsOneWidget);
      await clean(tester);
    },
  );
}
