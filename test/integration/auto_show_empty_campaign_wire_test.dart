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
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../support/loopback_http_overrides.dart';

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
  late VoidCallback ready;
  final selectorRequests = <String>[];
  Future<void>? newer;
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
        final id = (body['data'] as List).single['campaignId'] as String? ?? 'high';
        chosen.add(id);
        if (id == 'high') onHigh?.call();
        final empty = (id == 'high' && !['elements', 'inline', 'tooltip', 'unknown-elements', 'products-no-slots', 'products-no-builder', 'unknown-method', 'snackbar'].contains(highMode)) || allEmpty;
        request.response.write(
          jsonEncode({
            'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
            'data': [
              if (splitData) {'payload': [{
                'campaignId': 'other', 'experienceId': 'other-e', 'variationId': 'other-v', 'decisionId': 'other-d',
                'contents': [{'contentId': 'other', 'contentType': 'native', 'deliveryMethod': 'modal',
                  'variables': {'elements': [{'type': 'text', 'text': 'Other content', 'style': {}}]}}],
              }]},
              {
                if (autoTooltipSelector) 'selector': 'tip',
                'payload': [
                  if (prependOtherVariation)
                    {
                      'campaignId': 'other', 'experienceId': 'other-e', 'variationId': 'other-v', 'decisionId': 'other-d',
                      'contents': [{
                        'contentId': 'other', 'deliveryMethod': 'modal', 'contentType': 'native',
                        'variables': {'onLoad': {'action': 'load'}, 'elements': [{'type': 'text', 'text': 'Other content', 'style': {}}]},
                        'events': [{'type': 'load', 'urls': []}],
                      }],
                    },
                  {
                    'campaignId': id,
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      {
                        'contentId': id,
                        'deliveryMethod': id == 'high' && ['json', 'inline', 'tooltip', 'unknown-method', 'snackbar'].contains(highMode)
                            ? highMode
                            : 'modal',
                        'contentType': 'native',
                        if (id == 'high' && highMode.startsWith('products-'))
                          'products': {'strategyId': 's', 'fallback': false, 'slots': [
                            if (highMode == 'products-no-builder')
                              {'item': {'id': 'p'}, 'fallback': false, 'strId': 1},
                          ]},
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
                                      'type': id == 'high' && highMode == 'unknown-elements'
                                          ? 'future-element'
                                          : id == 'high' && highMode.startsWith('products-') ? 'products-container' : 'text',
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
    await sdk.resetUser();
    sdk.unlockPresentation();
    chosen.clear();
    impressions.clear();
    onHigh = null;
    allEmpty = false;
    noCampaigns = false;
    newer = null;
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

  Future<BuildContext> host(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return Scaffold(body: autoTooltipSelector ? Center(child: GravityAnchor(
              selector: 'tip', builder: (_, onReady) {
                ready = onReady;
                return SizedBox(width: 40, height: anchorHeight);
              },
            )) : null);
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

  for (final attached in [false, true]) {
    testWidgets('new screen releases only unattached tooltip (attached=$attached)', (tester) async {
      highMode = 'tooltip';
      highDelay = 0;
      autoTooltipSelector = true;
      final context = await host(tester);
      await tester.runAsync(() => show(context, false));
      if (attached) {
        for (var i = 0; i < 8; i++) { await tester.pump(); }
        expect(TooltipOverlay.isShowing, isTrue);
      }
      highMode = 'elements';
      autoTooltipSelector = false;
      highId = 'other';
      await tester.runAsync(() => sdk.trackView(
        context: context, pageContext: page.copyWith(location: '/other'),
      ));
      await tester.pumpAndSettle();
      expect(chosen, ['high', 'other']);
      expect(find.text('Low content'), attached ? findsNothing : findsOneWidget);
      expect(TooltipOverlay.isShowing, attached);
      TooltipOverlay.dismiss();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      AnchorRegistry.instance.clear();
    });
  }

  testWidgets('ready candidate requests after stale automatic waiting response', (tester) async {
    highMode = 'tooltip';
    highDelay = 0;
    autoTooltipSelector = true;
    anchorHeight = 0;
    final context = await host(tester);
    await tester.runAsync(() => show(context, false));
    final owner = AnchorRegistry.instance.getAnchorData('tip')!;
    ready();
    noCampaigns = true;
    await tester.runAsync(() => sdk.trackView(
      context: context, pageContext: page.copyWith(location: '/other'),
    ));
    for (var i = 0; i < 10; i++) { await tester.pump(const Duration(milliseconds: 30)); }
    anchorHeight = 40;
    await host(tester);
    expect(AnchorRegistry.instance.getAnchorData('tip'), same(owner));
    ready();
    for (var i = 0; i < 24; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(selectorRequests, ['tip']);
    TooltipOverlay.dismiss();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    AnchorRegistry.instance.clear();
  });

  for (final event in [false, true]) {
    testWidgets('automatic tooltip lock before attachment cancels without refetch (event=$event)', (tester) async {
      highMode = 'tooltip'; highDelay = 0; autoTooltipSelector = true;
      final context = await host(tester);
      await tester.runAsync(() => show(context, event));
      sdk.lockPresentation();
      for (var i = 0; i < 8; i++) { await tester.pump(); }
      sdk.unlockPresentation();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      final showing = TooltipOverlay.isShowing;
      TooltipOverlay.dismiss();
      for (var i = 0; i < 8; i++) { await tester.pump(); }
      await tester.pumpWidget(const SizedBox.shrink());
      AnchorRegistry.instance.clear();
      expect(chosen, ['high']);
      expect(showing, isFalse);
    });
    for (final noShow in [false, true]) {
      testWidgets('automatic split data selects requested campaign (event=$event, noShow=$noShow)', (tester) async {
        highMode = 'elements';
        highDelay = 0;
        splitData = true;
        final context = await host(tester);
        if (noShow) {
          final response = await tester.runAsync(() => event
            ? sdk.triggerEventNoShow(events: [CustomEvent(type: 'test', name: 'test')], pageContext: page)
            : sdk.trackViewNoShow(pageContext: page));
          expect(response!.data.data.first.payload.first.campaignId, 'high');
          expect(response.json['data'][0]['payload'][0]['campaignId'], 'other');
        } else {
          await tester.runAsync(() => show(context, event));
          await tester.pumpAndSettle();
          expect(find.text('High content'), findsOneWidget);
          expect(find.text('Other content'), findsNothing);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
    testWidgets('automatic event=$event shows tooltip campaign selector at visible anchor', (tester) async {
      highMode = 'tooltip';
      highDelay = 0;
      autoTooltipSelector = true;
      final context = await host(tester);
      await tester.runAsync(() => show(context, event));
      for (var i = 0; i < 8; i++) { await tester.pump(); }
      final showing = TooltipOverlay.isShowing;
      TooltipOverlay.dismiss();
      for (var i = 0; i < 8; i++) { await tester.pump(); }
      await tester.pumpWidget(const SizedBox.shrink());
      AnchorRegistry.instance.clear();
      expect(chosen, ['high']);
      expect(showing, isTrue);
    });
    testWidgets('automatic event=$event chooses requested later variation and loads only it', (tester) async {
      highMode = 'elements';
      highDelay = 0;
      prependOtherVariation = true;
      final loaded = <String>[];
      sdk.gravityEventCallback = (event) {
        if (event is ContentLoadEvent) loaded.add(event.content.contentId);
      };
      addTearDown(() => sdk.gravityEventCallback = null);
      final context = await host(tester);
      await tester.runAsync(() => show(context, event));
      await tester.pumpAndSettle();
      expect(chosen, ['high']);
      expect(loaded, ['high']);
      expect(find.text('High content'), findsOneWidget);
      expect(find.text('Other content'), findsNothing);
      expect(loaded, ['high']);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
    });
    for (final mode in ['unknown-elements', 'products-no-slots', 'products-no-builder', 'unknown-method', 'snackbar']) {
      testWidgets('automatic event=$event skips unrenderable $mode before delay', (tester) async {
        highMode = mode;
        final loaded = <String>[];
        sdk.gravityEventCallback = (event) {
          if (event is ContentLoadEvent) loaded.add(event.content.contentId);
        };
        addTearDown(() => sdk.gravityEventCallback = null);
        final context = await host(tester);
        final watch = Stopwatch()..start();
        await tester.runAsync(() => show(context, event));
        expect(chosen, ['high', 'low']);
        expect(watch.elapsedMilliseconds, lessThan(800));
        expect(loaded, ['high', 'low']);
        expect(impressions, isNot(contains('/impression/high')));
        await tester.pumpAndSettle();
        expect(find.text('Low content'), findsOneWidget);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
      });
    }
    for (final method in ['inline', 'tooltip']) {
      testWidgets('automatic event=$event skips $method without delay or load', (tester) async {
        highMode = method;
        final loaded = <String>[];
        sdk.gravityEventCallback = (event) {
          if (event is ContentLoadEvent) loaded.add(event.content.contentId);
        };
        addTearDown(() => sdk.gravityEventCallback = null);
        final context = await host(tester);
        final watch = Stopwatch()..start();
        await tester.runAsync(() => show(context, event));
        expect(watch.elapsedMilliseconds, lessThan(800));
        expect(chosen, ['high', 'low']);
        expect(loaded, ['low']);
        expect(impressions, isNot(contains('/impression/high')));
        await tester.pumpAndSettle();
        expect(find.text('Low content'), findsOneWidget);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
      });
      test('NoShow event=$event retains $method root', () async {
        highMode = method;
        final response = event
            ? await sdk.triggerEventNoShow(events: [CustomEvent(type: 'custom', name: 'test')], pageContext: page)
            : await sdk.trackViewNoShow(pageContext: page);
        expect(response!.data.data.single.payload.single.contents.single.deliveryMethod.name, method);
        expect(chosen, ['high']);
        expect(impressions, isEmpty);
      });
    }
  }

  testWidgets('same-screen triggerEvent preserves trackView fallback', (
    tester,
  ) async {
    final context = await host(tester);
    onHigh = () {
      onHigh = null;
      noCampaigns = true;
      newer = show(context, true);
    };
    await tester.runAsync(() async {
      await show(context, false);
      await newer;
    });
    expect(chosen, ['high', 'low']);
    await tester.pumpAndSettle();
    expect(find.text('Low content'), findsOneWidget);
    expect(impressions, isNot(contains('/impression/high')));
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
  });

  testWidgets('same-screen triggerEvent preserves trackView during delayTime', (
    tester,
  ) async {
    lowDelay = 500;
    final context = await host(tester);
    var trackViewCompleted = false;
    await tester.runAsync(() async {
      final pending = show(
        context,
        false,
      ).then((_) => trackViewCompleted = true);
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!chosen.contains('low')) {
        if (DateTime.now().isAfter(deadline)) fail('low choose never arrived');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // Let the /choose answer finish and trackView enter its presentation delay.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(trackViewCompleted, isFalse);
      noCampaigns = true;
      await show(context, true);
      expect(trackViewCompleted, isFalse);
      await pending;
    });
    expect(chosen, ['high', 'low']);
    await tester.pumpAndSettle();
    expect(find.text('Low content'), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
  });

  for (final event in [false, true]) {
    for (final temporary in ['lock', 'screen']) {
      testWidgets(
        'renderable candidate survives temporary $temporary before delay ends event=$event',
        (tester) async {
          highMode = 'elements';
          highDelay = 400;
          final context = await host(tester);
          onHigh = () {
            if (temporary == 'lock') {
              sdk.lockPresentation();
              newer = Future<void>.delayed(
                const Duration(milliseconds: 100),
                sdk.unlockPresentation,
              );
            } else {
              final navigator = Navigator.of(context);
              navigator.push(
                PageRouteBuilder<void>(
                  opaque: false,
                  pageBuilder: (_, _, _) => const SizedBox(),
                ),
              );
              newer = Future<void>.delayed(
                const Duration(milliseconds: 100),
                navigator.pop,
              );
            }
          };
          await tester.runAsync(() async {
            await show(context, event);
            await newer;
          });
          expect(chosen, ['high']);
          await tester.pumpAndSettle();
          expect(find.text('High content'), findsOneWidget);
          Navigator.of(context).pop();
          await tester.pumpAndSettle();
        },
      );
    }
    for (final mode in ['background', 'json']) {
      testWidgets('automatic event=$event preserves element-free $mode root', (
        tester,
      ) async {
        highMode = mode;
        highDelay = 0;
        final loaded = <String>[];
        sdk.gravityEventCallback = (event) {
          if (event is ContentLoadEvent) loaded.add(event.content.contentId);
        };
        final context = await host(tester);
        try {
          await tester.runAsync(() => show(context, event));
          expect(chosen, ['high']);
          expect(loaded, ['high']);
          await tester.pumpAndSettle();
          expect(find.text('Low content'), findsNothing);
          if (mode == 'background') {
            expect(
              find.byWidgetPredicate(
                (widget) =>
                    widget is Image &&
                    widget.image is NetworkImage &&
                    (widget.image as NetworkImage).url.endsWith(
                      '/background.png',
                    ),
              ),
              findsOneWidget,
            );
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            Navigator.of(context).pop();
            await tester.pumpAndSettle();
          }
        } finally {
          sdk.gravityEventCallback = null;
        }
      });
    }
    for (final mode in ['empty', 'missing']) {
      testWidgets(
        'automatic event=$event skips $mode elements without delay or impression',
        (tester) async {
          emptyMode = mode;
          final context = await host(tester);
          final watch = Stopwatch()..start();
          await tester.runAsync(() => show(context, event));
          expect(
            watch.elapsedMilliseconds,
            lessThan(800),
            reason: 'empty high campaign delay must not be awaited',
          );
          expect(chosen, ['high', 'low']);
          await tester.pumpAndSettle();
          expect(find.text('Low content'), findsOneWidget);
          expect(impressions, isNot(contains('/impression/high')));
          final gate = InAppPresentationGate.instance;
          final scope = GravityRepo.impressionScope(
            sdk.section,
            SessionManager.instance.getCachedUser(),
          );
          final reservation = gate.reserve(
            scope,
            'high',
            gate.currentRequest(IdentityVersion.current),
          );
          expect(
            reservation,
            isNotNull,
            reason: 'empty campaign must release its reservation',
          );
          gate.cancel(reservation!);
          Navigator.of(context).pop();
          await tester.pumpAndSettle();
        },
      );
      test('NoShow event=$event retains root with $mode elements', () async {
        emptyMode = mode;
        final response = event
            ? await sdk.triggerEventNoShow(
                events: [CustomEvent(type: 'custom-v1', name: 'test')],
                pageContext: page,
              )
            : await sdk.trackViewNoShow(pageContext: page);
        expect(response!.data.data.single.payload.single.campaignId, 'high');
        expect(response.delayTime, 1000);
        expect(chosen, ['high']);
        expect(impressions, isEmpty);
      });
    }
    testWidgets('all empty campaigns release reservations event=$event', (
      tester,
    ) async {
      allEmpty = true;
      final context = await host(tester);
      await tester.runAsync(() => show(context, event));
      expect(chosen, ['high', 'low']);
      expect(impressions, isEmpty);
      final gate = InAppPresentationGate.instance;
      final scope = GravityRepo.impressionScope(
        sdk.section,
        SessionManager.instance.getCachedUser(),
      );
      for (final id in ['high', 'low']) {
        final reservation = gate.reserve(
          scope,
          id,
          gate.currentRequest(IdentityVersion.current),
        );
        expect(reservation, isNotNull);
        gate.cancel(reservation!);
      }
      await tester.pumpWidget(const SizedBox());
    });
    for (final stop in ['user', 'lock', 'screen', 'new trackView']) {
      testWidgets('$stop stops fallback after empty campaign event=$event', (
        tester,
      ) async {
        final context = await host(tester);
        onHigh = () {
          if (stop == 'user') sdk.setUser('other', 'other-session');
          if (stop == 'lock') sdk.lockPresentation();
          if (stop == 'screen') {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('Other screen')),
              ),
            );
          }
          if (stop == 'new trackView') {
            onHigh = null;
            noCampaigns = true;
            newer = show(context, false);
          }
        };
        await tester.runAsync(() async {
          await show(context, event);
          await newer;
        });
        expect(chosen, isNot(contains('low')));
        expect(impressions, isEmpty);
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
