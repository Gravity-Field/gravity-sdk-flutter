import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:flutter/services.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_strings.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/content_events_service.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final originalMonotonic = TooltipOverlay.monotonicNow;
  setUp(
    () =>
        TooltipOverlay.monotonicNow = () =>
            Duration(microseconds: binding.clock.now().microsecondsSinceEpoch),
  );
  tearDown(() => TooltipOverlay.monotonicNow = originalMonotonic);

  late BuildContext host;
  late GlobalKey anchor;
  late StateSetter update;
  var anchorY = 200.0;
  var showAnchor = true;
  var hostTaps = 0;
  var hostDowns = 0;
  final events = <TrackingEvent>[];
  late Campaign campaign;
  late Map<String, dynamic> campaignJson;
  late CampaignContent content;
  setUp(() {
    LoggerManager.instance.configure(LogLevel.none);
    GravitySDK.instance.apiKey = 'test';
    GravitySDK.instance.section = 'test';
    ErrorReporter.disableNetworkForTests = true;
    anchorY = 200;
    showAnchor = true;
    GravitySDK.instance.unlockPresentation();
    hostTaps = 0;
    hostDowns = 0;
    events.clear();
    GravitySDK.instance.gravityEventCallback = events.add;
    campaignJson = {
      'payload': [
        {
          'campaignId': 'tip',
          'experienceId': 'e',
          'variationId': 'v',
          'decisionId': 'd',
          'contents': [
            {
              'contentId': 'tip',
              'deliveryMethod': 'tooltip',
              'contentType': 'native',
              'variables': {
                'frameUI': {
                  'container': {
                    'style': {
                      'padding': {'left': 8, 'right': 8, 'top': 8, 'bottom': 8},
                      'backgroundColor': '#ffffff',
                    },
                  },
                },
                'elements': [
                  {
                    'type': 'text',
                    'text': 'Tooltip body',
                    'style': <String, dynamic>{},
                  },
                ],
                'onImpression': {'action': 'impression'},
              },
              'events': [
                {'type': 'impression', 'urls': <String>[]},
              ],
            },
          ],
        },
      ],
    };
    campaign = Campaign.fromJson(campaignJson);
    content = campaign.payload.first.contents.first;
  });
  tearDown(() {
    TooltipOverlay.dismiss();
    AnchorRegistry.instance.clear();
    GravitySDK.instance.gravityEventCallback = null;
    GravityRepo.triggerEventUrlsObserver = null;
  });
  Future<void> mount(WidgetTester tester, {double scale = 1}) async {
    anchor = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: StatefulBuilder(
          builder: (c, set) {
            update = set;
            host = c;
            return Scaffold(
              body: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => hostTaps++,
                onPanDown: (_) => hostDowns++,
                child: Stack(
                  children: [
                    if (showAnchor)
                      Positioned(
                        left: 200,
                        top: anchorY,
                        child: GravityAnchor(
                          selector: 'tip',
                          builder: (context, ready) =>
                              SizedBox(key: anchor, width: 40, height: 40),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump();
    }
  }

  testWidgets('unbuilt tooltip releases presentation when anchor is removed', (tester) async {
    await mount(tester);
    TooltipOverlay.show(
      context: host, content: content, campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top), selector: 'tip',
    );
    expect(ModalImpression.hasLivePresentation, isTrue);
    update(() => showAnchor = false);
    await settle(tester);
    final stuck = ModalImpression.hasLivePresentation;
    TooltipOverlay.dismiss();
    await settle(tester);
    await tester.pump(const Duration(seconds: 11));
    expect(stuck, isFalse);
  });

  testWidgets('unregistered queued tooltip expires while another selector is open', (tester) async {
    await mount(tester);
    final owner = AnchorRegistry.instance.register('other', anchor, LayerLink());
    TooltipOverlay.show(
      context: host, content: content, campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top), selector: 'tip',
    );
    await settle(tester);
    TooltipOverlay.show(
      context: host, content: content, campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top), selector: 'other',
    );
    expect(TooltipOverlay.debugDecisionState['queue'], ['tip']);
    AnchorRegistry.instance.unregister('other', owner: owner);
    await settle(tester);
    await tester.pump(const Duration(seconds: 11));
    final queued = TooltipOverlay.debugDecisionState['queue'];
    TooltipOverlay.dismiss();
    await settle(tester);
    expect(queued, isEmpty);
    expect(ModalImpression.hasLivePresentation, isFalse);
  });

  testWidgets('anchor disposal delivers another waiting selector after tree unlocks', (tester) async {
    AnchorData? other;
    await tester.pumpWidget(MaterialApp(home: StatefulBuilder(builder: (context, set) {
      host = context;
      update = set;
      if (!showAnchor) other?.active = true;
      return Scaffold(body: Stack(children: [
        if (showAnchor) Positioned(left: 100, top: 200, child: GravityAnchor(
          selector: 'tip', builder: (_, _) => const SizedBox(width: 40, height: 40),
        )),
        Positioned(left: 200, top: 300, child: GravityAnchor(
          selector: 'other', builder: (_, _) => const SizedBox(width: 40, height: 40),
        )),
      ]));
    })));
    other = AnchorRegistry.instance.getAnchorData('other')!;
    other.active = false;
    TooltipOverlay.show(context: host, content: content, campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top), selector: 'other');
    update(() => showAnchor = false);
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(TooltipOverlay.isShowing, isTrue);
    TooltipOverlay.dismiss();
    await settle(tester);
  });

  for (final busyCheck in [false, true]) {
    testWidgets('invalid waiting tooltip cannot replace or block fresh owner (busyCheck=$busyCheck)', (tester) async {
      await mount(tester);
      final gate = InAppPresentationGate.instance;
      final old = gate.reserve('stale-scope', 'stale-campaign', gate.beginRequest('stale-one', IdentityVersion.current, newScreen: true))!;
      final owner = AnchorRegistry.instance.getAnchorData('tip')!;
      owner.active = false;
      TooltipOverlay.show(context: host, content: content, campaign: campaign, config: TooltipConfig(), selector: 'tip',
        impression: ContentEventsService.instance.createModalImpression(content: content, campaign: campaign, reservation: old, isValid: () => gate.owns(old)));
      final candidate = busyCheck ? AnchorRegistry.instance.register('tip', anchor, LayerLink()) : owner;
      gate.beginRequest('stale-two', IdentityVersion.current, newScreen: true);
      owner.active = true;
      bool result;
      var closes = 0;
      if (busyCheck) {
        result = AnchorRegistry.instance.claimAutomaticRequest('tip', candidate, IdentityVersion.current);
        AnchorRegistry.instance.abandonRequest('tip', candidate, IdentityVersion.current);
      } else {
        TooltipOverlay.show(context: host, content: content, campaign: campaign, config: TooltipConfig(), selector: 'tip');
        await settle(tester);
        expect(TooltipOverlay.isShowing, isTrue);
        AnchorRegistry.instance.notifyVisibilityChanged();
        await settle(tester);
        result = TooltipOverlay.isShowing;
        closes = events.whereType<ContentCloseEvent>().length;
      }
      TooltipOverlay.dismiss();
      await settle(tester);
      expect(result, isTrue);
      expect(closes, 0);
    });
  }

  for (final action in ['copy', 'open_step', 'future']) {
    testWidgets('waiting tooltip survives normal close by $action with one close event', (tester) async {
      final raw = campaignJson['payload'][0]['contents'][0] as Map;
      raw['variables']['onClose'] = {'action': 'close'};
      raw['variables']['elements'] = [{
        'type': 'text', 'text': 'Tap current tooltip', 'style': <String, dynamic>{},
        'onClick': {'action': action, 'step': 99, 'copyData': 'value', 'closeOnClick': true},
      }];
      raw['events'] = [{'type': 'close', 'urls': []}];
      campaign = Campaign.fromJson(campaignJson);
      content = campaign.payload.first.contents.first;
      final other = Campaign.fromJson({'payload': [{
        ...(campaignJson['payload'][0] as Map).cast<String, dynamic>(),
        'campaignId': 'waiting',
        'contents': [{
          ...raw.cast<String, dynamic>(),
          'contentId': 'waiting',
          'variables': {
            ...(raw['variables'] as Map).cast<String, dynamic>(),
            'elements': [{'type': 'text', 'text': 'Waiting tooltip', 'style': <String, dynamic>{}}],
          },
        }],
      }]});
      var showOtherAnchor = false;
      late StateSetter set;
      await tester.pumpWidget(MaterialApp(home: StatefulBuilder(builder: (context, updateHost) {
        set = updateHost;
        host = context;
        return Scaffold(body: Stack(children: [
          Positioned(left: 200, top: 200, child: GravityAnchor(
            selector: 'tip', builder: (_, _) => const SizedBox(width: 40, height: 40),
          )),
          if (showOtherAnchor) Positioned(left: 200, top: 400, child: GravityAnchor(
            selector: 'waiting', builder: (_, _) => const SizedBox(width: 40, height: 40),
          )),
        ]));
      })));
      TooltipOverlay.show(
        context: host, content: content, campaign: campaign,
        config: TooltipConfig(position: TooltipPosition.top), selector: 'tip',
      );
      await settle(tester);
      TooltipOverlay.show(
        context: host, content: other.payload.first.contents.first, campaign: other,
        config: TooltipConfig(position: TooltipPosition.top), selector: 'waiting',
      );
      await settle(tester);
      await tester.tap(find.text('Tap current tooltip'));
      await settle(tester);
      expect(find.text('Tap current tooltip'), findsNothing);
      expect(events.whereType<ContentCloseEvent>().map((e) => e.content.contentId), ['tip']);
      set(() => showOtherAnchor = true);
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 200));
      await settle(tester);
      expect(find.text('Waiting tooltip'), findsOneWidget);
      expect(events.whereType<ContentCloseEvent>().map((e) => e.content.contentId), ['tip']);
    });
  }

  for (final closeOnClick in [false, true]) {
    for (final fallback in [false, true]) {
      for (final kind in ['text', 'button']) {
        for (final malformed in [false, true]) {
          testWidgets('unknown tooltip close=$closeOnClick fallback=$fallback kind=$kind malformed=$malformed', (tester) async {
            final raw = campaignJson['payload'][0]['contents'][0] as Map;
            raw['variables']['onClose'] = {'action': 'close'};
            raw['variables']['elements'] = [{
              'type': kind, 'text': 'Unknown tooltip', 'style': <String, dynamic>{},
              'onClick': {'action': malformed ? 'submit_form' : 'future', 'closeOnClick': closeOnClick},
            }];
            raw['events'] = [
              {'type': 'close', 'urls': []},
              {'type': 'future', 'urls': ['http://127.0.0.1:1/must-not-fire']},
            ];
            // A form elsewhere does not create an active form binding for a tooltip.
            campaignJson['payload'][0]['contents'].add(<String, Object>{
              ...raw.cast<String, Object>(), 'contentId': 'form', 'deliveryMethod': 'modal',
              'variables': {'elements': [{'type': 'text-input', 'attributeName': 'answer'}]},
            });
            campaign = Campaign.fromJson(campaignJson);
            content = campaign.payload.first.contents.first;
            final tracked = <List<String>>[];
            GravityRepo.triggerEventUrlsObserver = tracked.add;
            await mount(tester);
            var dismissals = 0;
            if (fallback) {
              final overlay = Overlay.of(host);
              final entry = OverlayEntry(builder: (_) => TooltipContent(
                content: content, campaign: campaign, config: TooltipConfig(position: TooltipPosition.top),
                selector: 'tip', onDismiss: () => dismissals++,
              ));
              overlay.insert(entry);
              addTearDown(() { entry.remove(); entry.dispose(); });
            } else {
              TooltipOverlay.show(context: host, content: content, campaign: campaign,
                config: TooltipConfig(position: TooltipPosition.top), selector: 'tip');
            }
            await settle(tester);
            tracked.clear();
            // Keep the callback so it can also be invoked during removal.
            final column = tester.widget<GravityElementsColumn>(find.byType(GravityElementsColumn));
            final element = content.variables.elements!.single;
            await tester.tap(find.text('Unknown tooltip'));
            column.onClickCallback(element, element.onClick!);
            await settle(tester);
            final closes = closeOnClick && !malformed;
            if (fallback) {
              expect(dismissals, closes ? 1 : 0);
              expect(tracked, isEmpty);
            } else {
              expect(find.text('Unknown tooltip'), closes ? findsNothing : findsOneWidget);
              expect(events.whereType<ContentCloseEvent>(), hasLength(closes ? 1 : 0));
              expect(tracked, closes ? [[]] : []);
            }
          });
        }
      }
    }
    testWidgets('missing open_step tooltip closes=$closeOnClick', (tester) async {
      final raw = campaignJson['payload'][0]['contents'][0] as Map;
      raw['variables']['onClose'] = {'action': 'close'};
      raw['variables']['elements'] = [{
        'type': 'text', 'text': 'Missing step', 'style': <String, dynamic>{},
        'onClick': {'action': 'open_step', 'step': 99, 'closeOnClick': closeOnClick},
      }];
      raw['events'] = [{'type': 'close', 'urls': []}];
      campaign = Campaign.fromJson(campaignJson);
      content = campaign.payload.first.contents.first;
      await mount(tester);
      TooltipOverlay.show(
        context: host, content: content, campaign: campaign,
        config: TooltipConfig(position: TooltipPosition.top), selector: 'tip',
      );
      await settle(tester);
      await tester.tap(find.text('Missing step'));
      await settle(tester);
      expect(find.text('Missing step'), closeOnClick ? findsNothing : findsOneWidget);
      expect(events.whereType<ContentCloseEvent>(), hasLength(closeOnClick ? 1 : 0));
    });
  }

  testWidgets('scrolling the real overlay retains side and measured body', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            host = context;
            return Scaffold(
              appBar: AppBar(title: const Text('Host bar')),
              body: ListView(
                controller: scroll,
                children: [
                  const SizedBox(height: 300),
                  GravityAnchor(
                    selector: 'tip',
                    builder: (_, _) => const SizedBox(height: 40),
                  ),
                  const SizedBox(height: 1000),
                ],
              ),
            );
          },
        ),
      ),
    );
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top),
      selector: 'tip',
    );
    await settle(tester);
    final render = tester.renderObject<TooltipRender>(
      find.byType(TooltipLayout),
    );
    final before = render.geometry!;
    final beforePixels = scroll.offset;
    expect(before.direction.name, 'top');
    // Let the production ticker stop; the scroll event must restart tracking.
    for (var i = 0; i < 15; i++) {
      await tester.pump();
    }
    await tester.drag(find.byType(ListView), const Offset(0, -270));
    await settle(tester);
    final after = render.geometry!;
    expect(TooltipOverlay.isShowing, true);
    expect(after.direction, before.direction);
    expect(after.rect!.size, before.rect!.size);
    expect(
      after.rect!.top,
      closeTo(before.rect!.top - (scroll.offset - beforePixels), .5),
    );
    expect(after.rect!.top, lessThan(56));
    TooltipOverlay.dismiss();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('collapsing and expanding host bars retains chosen side', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var barHeight = 200.0;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, set) {
            host = context;
            update = set;
            return Scaffold(
              extendBodyBehindAppBar: true,
              appBar: PreferredSize(
                preferredSize: Size.fromHeight(barHeight),
                child: SizedBox(
                  height: barHeight,
                  child: const ColoredBox(color: Colors.blue),
                ),
              ),
              body: Stack(
                children: [
                  Positioned(
                    top: 250,
                    left: 180,
                    child: GravityAnchor(
                      selector: 'tip',
                      builder: (_, _) => const SizedBox(width: 40, height: 40),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top),
      selector: 'tip',
    );
    await settle(tester);
    final render = tester.renderObject<TooltipRender>(
      find.byType(TooltipLayout),
    );
    final before = render.geometry!;
    expect(before.direction.name, 'bottom');
    update(() => barHeight = 0);
    await settle(tester);
    expect(render.spec.visibleArea!().top, 0);
    expect(render.geometry!.direction, before.direction);
    update(() => barHeight = 200);
    await settle(tester);
    expect(render.spec.visibleArea!().top, 200);
    expect(render.geometry!.direction, before.direction);
    TooltipOverlay.dismiss();
    await tester.pumpWidget(const SizedBox());
  });

  for (final emptyBody in [false, true]) {
    testWidgets(
      'unplaceable tooltip closes silently after D7 timeout: emptyBody=$emptyBody',
      (tester) async {
        if (emptyBody) {
          final json = campaignJson;
          json['payload'][0]['contents'][0]['variables']['frameUI']['container']['style']['size'] =
              {'height': 0};
          campaign = Campaign.fromJson(json);
          content = campaign.payload.first.contents.first;
        }
        anchor = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                host = context;
                return Scaffold(
                  body: Stack(
                    children: [
                      Positioned(
                        left: 200,
                        top: emptyBody ? 200 : 20,
                        child: GravityAnchor(
                          selector: 'tip',
                          builder: (_, _) => SizedBox(
                            key: anchor,
                            width: emptyBody ? 80 : 400,
                            height: emptyBody ? 40 : 560,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        await settle(tester);
        final gate = InAppPresentationGate();
        final reservation = gate.reserve(
          'scope',
          'tip',
          gate.currentRequest(0),
        )!;
        var unshownCloses = 0, visible = 0;
        TooltipOverlay.show(
          context: host,
          content: content,
          campaign: campaign,
          config: TooltipConfig(position: TooltipPosition.top),
          selector: 'tip',
          impression: ModalImpression(
            onVisible: () async {
              visible++;
            },
            onUnshownClose: () {
              unshownCloses++;
              gate.cancel(reservation);
            },
          ),
        );
        await settle(tester);
        expect(find.byType(TooltipContent), findsOneWidget);
        expect(TooltipOverlay.isShowing, false);
        for (var i = 0; i < 31; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await settle(tester);
        expect(find.byType(TooltipContent), findsNothing);
        expect(unshownCloses, 1);
        expect(gate.owns(reservation), false);
        expect(ModalImpression.hasLivePresentation, false);
        expect(tester.binding.transientCallbackCount, 0);
        expect(tester.binding.hasScheduledFrame, false);
        expect(visible, 0);
        expect(events.whereType<ContentImpressionEvent>(), isEmpty);
        expect(events.whereType<ContentCloseEvent>(), isEmpty);
        await tester.pump(const Duration(seconds: 30));
        await settle(tester);
        expect(find.byType(TooltipContent), findsNothing);
        expect(unshownCloses, 1);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final loseDuringD7 in [false, true]) {
    testWidgets(
      'redelivery preserves requester priority: loseDuringD7=$loseDuringD7',
      (tester) async {
        final firstKey = GlobalKey(), requesterKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                host = context;
                return Scaffold(
                  body: Stack(
                    children: [
                      Positioned(
                        left: 100,
                        top: 200,
                        child: SizedBox(key: firstKey, width: 80, height: 40),
                      ),
                      Positioned(
                        left: 100,
                        top: 360,
                        child: SizedBox(
                          key: requesterKey,
                          width: 80,
                          height: 40,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        final registry = AnchorRegistry.instance;
        final first = registry.register('tip', firstKey, LayerLink());
        final requester = registry.register('tip', requesterKey, LayerLink());
        if (!loseDuringD7) {
          first.active = false;
          requester.active = false;
        }
        TooltipOverlay.show(
          context: host,
          content: content,
          campaign: campaign,
          config: TooltipConfig(),
          selector: 'tip',
          requestOwner: requester,
        );
        if (loseDuringD7) {
          await tester.pump();
          expect(events.whereType<ContentImpressionEvent>(), isEmpty);
          first.active = false;
          requester.active = false;
          await tester.pump();
        }
        first.active = true;
        requester.active = true;
        registry.notifyVisibilityChanged();
        await settle(tester);
        expect(TooltipOverlay.isShowing, true);
        expect(
          tester
              .widget<TooltipContent>(find.byType(TooltipContent))
              .registration,
          same(requester),
        );
        await tester.pumpWidget(const SizedBox());
        await settle(tester);
      },
    );
  }

  testWidgets(
    'FL-TIP-D6-001 outside disabled passes gesture through without closing',
    (
      tester,
    ) async {
      await mount(tester);
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(dismissOnTapOutside: false),
        selector: 'tip',
      );
      await settle(tester);
      expect(find.text('Tooltip body'), findsOneWidget);
      await tester.tapAt(const Offset(20, 20));
      await tester.pump();
      expect(hostTaps, 1);
      expect(TooltipOverlay.isShowing, true);
    },
  );
  testWidgets(
    'FL-TIP-C-F1 backdrop consumes input even when outside dismissal disabled',
    (tester) async {
      await mount(tester);
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(showBackdrop: true, dismissOnTapOutside: false),
        selector: 'tip',
      );
      await settle(tester);
      await tester.tapAt(const Offset(20, 20));
      await tester.pump();
      expect(hostTaps, 0);
      expect(TooltipOverlay.isShowing, true);
    },
  );

  Future<void> open(WidgetTester tester, {TooltipConfig? config}) async {
    await mount(tester);
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: config ?? TooltipConfig(),
      selector: 'tip',
    );
    await settle(tester);
  }

  testWidgets(
    'FL-TIP-D5-001 hide and return keeps one impression and no close',
    (
      tester,
    ) async {
      await open(tester);
      update(() => anchorY = -100);
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      expect(events.whereType<ContentCloseEvent>(), isEmpty);
      update(() => anchorY = 240);
      await settle(tester);
      expect(TooltipOverlay.isShowing, true);
      expect(events.whereType<ContentImpressionEvent>().length, 1);
    },
  );

  testWidgets(
    'FL-TIP-D5-002 timeout is silent and records return eligibility',
    (
      tester,
    ) async {
      await open(tester);
      update(() => anchorY = -100);
      await settle(tester);
      await tester.pump(const Duration(seconds: 10));
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      expect(events.whereType<ContentCloseEvent>(), isEmpty);
      expect(AnchorRegistry.instance.takeSilentReturn('tip'), true);
    },
  );

  testWidgets('FL-TIP-D5-003 removed anchor closes silently', (tester) async {
    await open(tester);
    update(() => showAnchor = false);
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentCloseEvent>(), isEmpty);
    expect(AnchorRegistry.instance.takeSilentReturn('tip'), true);
  });

  for (final backdrop in [false, true]) {
    testWidgets('FL-TIP-D6-002 Back closes backdrop=$backdrop', (tester) async {
      await open(tester, config: TooltipConfig(showBackdrop: backdrop));
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      expect(events.whereType<ContentCloseEvent>().length, 1);
    });
  }

  testWidgets('FL-TIP-D6-003 tap on noninteractive body closes', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Tooltip body'));
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentCloseEvent>().length, 1);
  });

  testWidgets('FL-TIP-D6-004 automatic timer pauses while hidden', (
    tester,
  ) async {
    await open(tester, config: TooltipConfig(autoDismissSeconds: 2));
    await tester.pump(const Duration(seconds: 1));
    update(() => anchorY = -100);
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    update(() => anchorY = 200);
    await settle(tester);
    expect(TooltipOverlay.isShowing, true);
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentCloseEvent>().length, 1);
  });

  testWidgets('FL-TIP-D13-001 lock skips tooltip presentation', (tester) async {
    await mount(tester);
    GravitySDK.instance.lockPresentation();
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(),
      selector: 'tip',
    );
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentImpressionEvent>(), isEmpty);
  });

  testWidgets(
    'FL-TIP-D4-001 ticker sleeps after ten unchanged frames and wakes on layout',
    (tester) async {
      await open(tester);
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 500));
      for (var i = 0; i < 11; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      // OverlayPortal keeps a dormant callback with scheduleNewFrame=false.
      expect(tester.binding.hasScheduledFrame, false);
      final before = tester.getTopLeft(find.text('Tooltip body'));
      update(() => anchorY += 40);
      await settle(tester);
      expect(
        tester.getTopLeft(find.text('Tooltip body')).dy,
        closeTo(before.dy + 40, .5),
      );
    },
  );

  testWidgets('FL-TIP-D7-001 requires two unchanged frames before attachment', (
    tester,
  ) async {
    await mount(tester);
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(),
      selector: 'tip',
    );
    await tester.pump();
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentImpressionEvent>(), isEmpty);
    update(() => anchorY += 20);
    await tester.pump();
    expect(TooltipOverlay.isShowing, false);
    await settle(tester);
    expect(TooltipOverlay.isShowing, true);
  });

  testWidgets(
    'FL-TIP-D9-001 exposes localized Close and backdrop scopes focus',
    (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await open(tester, config: TooltipConfig(showBackdrop: true));
      final nodes = tester.widgetList<Semantics>(find.byType(Semantics));
      final tooltip = nodes.firstWhere((w) => w.properties.onDismiss != null);
      expect(tooltip.properties.scopesRoute, true);
      expect(
        tooltip.properties.customSemanticsActions!.keys.single.label,
        'Close',
      );
      semantics.dispose();
    },
  );

  testWidgets('FL-TIP-D11-001 another selector waits FIFO until current ends', (
    tester,
  ) async {
    await open(tester);
    AnchorRegistry.instance.register('second', anchor, LayerLink());
    AnchorRegistry.instance.register('third', anchor, LayerLink());
    for (final selector in ['second', 'third']) {
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: selector,
      );
    }
    await settle(tester);
    expect(events.whereType<ContentImpressionEvent>().length, 1);
    await tester.tap(find.text('Tooltip body'));
    await settle(tester);
    expect(find.byType(TooltipContent), findsOneWidget);
    expect(
      tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
      'second',
    );
    await tester.tap(find.text('Tooltip body'));
    await settle(tester);
    expect(
      tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
      'third',
    );
    TooltipOverlay.dismiss();
    await settle(tester);
  });

  testWidgets(
    'FL-TIP-D11-002 tooltip and modal use the same presentation gate',
    (
      tester,
    ) async {
      await mount(tester);
      final modal = ModalImpression(onVisible: () async {});
      expect(modal.claimPresentation('modal', Navigator.of(host)), true);
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'tip',
      );
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      modal.closed();
      await open(tester);
      final other = ModalImpression(onVisible: () async {});
      expect(other.claimPresentation('modal', Navigator.of(host)), false);
      other.closed();
    },
  );

  testWidgets('FL-TIP-D6-005 outside drag is not an outside tap', (
    tester,
  ) async {
    await open(tester);
    await tester.dragFrom(const Offset(30, 450), const Offset(0, -100));
    await settle(tester);
    expect(TooltipOverlay.isShowing, true);
    expect(events.whereType<ContentCloseEvent>(), isEmpty);
  });

  testWidgets(
    'FL-TIP-D6-006 Escape closes without backdrop or focused tooltip',
    (
      tester,
    ) async {
      await open(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      expect(events.whereType<ContentCloseEvent>().length, 1);
    },
  );

  testWidgets(
    'FL-TIP-D6-007 outside tap closes and passes through without backdrop',
    (tester) async {
      await open(tester);
      await tester.tapAt(const Offset(20, 450));
      await settle(tester);
      expect(hostTaps, 1);
      expect(events.whereType<ContentCloseEvent>().length, 1);
      expect(TooltipOverlay.isShowing, false);
    },
  );

  testWidgets(
    'FL-TIP-D6-008 interactive body only dispatches its configured action',
    (tester) async {
      await mount(tester);
      final interactive = CampaignContent.fromJson({
        'contentId': 'interactive',
        'deliveryMethod': 'tooltip',
        'contentType': 'native',
        'variables': {
          'elements': [
            {
              'type': 'text',
              'text': 'Interactive text',
              'style': <String, dynamic>{},
              'onClick': {
                'action': 'follow_deeplink',
                'deeplink': 'local://test',
                'closeOnClick': false,
              },
            },
          ],
        },
      });
      TooltipOverlay.show(
        context: host,
        content: interactive,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'tip',
      );
      await settle(tester);
      await tester.tap(find.text('Interactive text'));
      await settle(tester);
      expect(events.whereType<FollowDeeplinkEvent>().length, 1);
      expect(events.whereType<ContentCloseEvent>(), isEmpty);
      expect(TooltipOverlay.isShowing, true);
    },
  );

  testWidgets(
    'FL-TIP-D9-003 announces content text once across hide and return',
    (
      tester,
    ) async {
      final messages = <Object?>[];
      tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(
            SystemChannels.accessibility,
            (message) async {
              messages.add(message);
              return null;
            },
          );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockDecodedMessageHandler<Object?>(
              SystemChannels.accessibility,
              null,
            ),
      );
      await open(tester);
      update(() => anchorY = -100);
      await settle(tester);
      update(() => anchorY = 200);
      await settle(tester);
      final announcements = messages
          .whereType<Map<Object?, Object?>>()
          .where((m) => m['type'] == 'announce')
          .toList();
      expect(announcements.length, 1);
      final semantics = tester
          .widgetList<Semantics>(find.byType(Semantics))
          .firstWhere((w) => w.properties.onDismiss != null);
      expect(semantics.properties.liveRegion, isNot(true));
      expect(
        (announcements.single['data'] as Map<Object?, Object?>)['message'],
        'Tooltip body',
      );
    },
  );

  testWidgets(
    'FL-TIP-D4-002 keyboard hides occluded anchor and restores without new impression',
    (tester) async {
      await open(tester);
      tester.view.viewInsets = FakeViewPadding(
        bottom: 450 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetViewInsets);
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      tester.view.resetViewInsets();
      await settle(tester);
      expect(
        TooltipOverlay.isShowing,
        true,
        reason:
            'anchor=${AnchorRegistry.instance.getAnchorRect('tip')} visible=${AnchorRegistry.instance.rectOf(AnchorRegistry.instance.getAnchorData('tip'), clipped: true)}',
      );
      expect(events.whereType<ContentImpressionEvent>().length, 1);
      expect(events.whereType<ContentCloseEvent>(), isEmpty);
    },
  );

  testWidgets('FL-TIP-D9-002 SDK Close resource supports Russian', (
    tester,
  ) async {
    String? label;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Localizations.override(
            context: context,
            locale: const Locale('ru'),
            child: Builder(
              builder: (context) {
                label = TooltipStrings.close(context);
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    expect(label, 'Закрыть');
  });

  testWidgets(
    'FL-TIP-D7-002 three second deadline permits a still animating screen',
    (tester) async {
      await mount(tester);
      Navigator.of(host).push(
        PageRouteBuilder<void>(
          transitionDuration: const Duration(seconds: 10),
          pageBuilder: (context, animation, secondary) {
            host = context;
            return Scaffold(
              body: Center(
                child: GravityAnchor(
                  selector: 'animated',
                  builder: (context, ready) =>
                      const SizedBox(width: 40, height: 40),
                ),
              ),
            );
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        AnchorRegistry.instance.isVisible(
          AnchorRegistry.instance.getAnchorData('animated')!,
        ),
        true,
      );
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'animated',
      );
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      await tester.pump(const Duration(milliseconds: 2999));
      expect(TooltipOverlay.isShowing, false);
      await tester.pump(const Duration(milliseconds: 1));
      await settle(tester);
      expect(TooltipOverlay.isShowing, true);
      expect(events.whereType<ContentImpressionEvent>().length, 1);
    },
  );
  testWidgets(
    'FL-TIP-C-F2 timer starts on attachment and does not survive replacement',
    (tester) async {
      await mount(tester);
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(autoDismissSeconds: 0.25),
        selector: 'tip',
      );
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 249));
      expect(TooltipOverlay.isShowing, true);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(TooltipOverlay.isShowing, false);
      expect(events.whereType<ContentCloseEvent>().length, 1);
    },
  );
  testWidgets(
    'FL-TIP-C-F7 C-F9 imperative close is reentrant once and waits for detach',
    (tester) async {
      await mount(tester);
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'tip',
      );
      await settle(tester);
      var closes = 0;
      GravitySDK.instance.gravityEventCallback = (event) {
        if (event is ContentCloseEvent) {
          closes++;
          TooltipOverlay.dismiss();
        }
      };
      var done = false;
      final result = GravitySDK.instance.dismissInApp('tip').then((v) {
        done = true;
        return v;
      });
      await tester.pump();
      await settle(tester);
      expect(await result, true);
      expect(done, true);
      expect(closes, 1);
      expect(find.text('Tooltip body'), findsNothing);
      expect(await GravitySDK.instance.dismissInApp('tip'), false);
    },
  );

  testWidgets('FL-TIP-queue-waits-for-modal-claim', (tester) async {
    await open(tester);
    AnchorRegistry.instance.register('second', anchor, LayerLink());
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(),
      selector: 'second',
    );
    TooltipOverlay.dismiss();
    final modal = ModalImpression(onVisible: () async {});
    expect(modal.claimPresentation('blocking-modal', Navigator.of(host)), true);
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    modal.closed();
    await settle(tester);
    expect(TooltipOverlay.isShowing, true);
    expect(
      tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
      'second',
    );
  });

  testWidgets('FL-TIP-same-anchor-replacement-keeps-other-selector-queued', (
    tester,
  ) async {
    await open(tester);
    AnchorRegistry.instance.register('second', anchor, LayerLink());
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(),
      selector: 'second',
    );
    final replacement = Campaign(
      selector: 'tip',
      payload: [
        CampaignVariation(
          campaignId: 'replacement-after-queue',
          experienceId: 'e',
          variationId: 'v',
          decisionId: 'd',
          contents: [content],
        ),
      ],
    );
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: replacement,
      config: TooltipConfig(),
      selector: 'tip',
    );
    await settle(tester);
    expect(
      tester
          .widget<TooltipContent>(find.byType(TooltipContent))
          .campaign
          .payload
          .first
          .campaignId,
      'replacement-after-queue',
    );
    expect(events.whereType<ContentCloseEvent>().length, 1);
    TooltipOverlay.dismiss();
    await settle(tester);
    expect(
      tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
      'second',
    );
    TooltipOverlay.dismiss();
    await settle(tester);
  });

  testWidgets('FL-TIP-queue-reservation-outlives-sixty-seconds', (
    tester,
  ) async {
    var now = DateTime(2026, 12, 6);
    final originalClock = Clock.now;
    Clock.now = () => now;
    addTearDown(() => Clock.now = originalClock);
    await open(tester);
    AnchorRegistry.instance.register('second', anchor, LayerLink());
    final gate = InAppPresentationGate.instance;
    final lease = gate.reserve(
      'queue-review',
      'queued-campaign',
      gate.currentRequest(IdentityVersion.current),
    )!;
    addTearDown(() => gate.cancel(lease));
    final queuedCampaign = Campaign(
      selector: 'second',
      payload: [
        CampaignVariation(
          campaignId: 'queued-campaign',
          experienceId: 'e',
          variationId: 'v',
          decisionId: 'd',
          contents: [content],
        ),
      ],
    );
    final impression = ContentEventsService.instance.createModalImpression(
      content: content,
      campaign: queuedCampaign,
      reservation: lease,
      isValid: () => gate.owns(lease),
    );
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: queuedCampaign,
      config: TooltipConfig(),
      selector: 'second',
      impression: impression,
    );
    now = now.add(const Duration(seconds: 61));
    final other = gate.reserve(
      'queue-review',
      'another-campaign',
      gate.currentRequest(IdentityVersion.current),
    );
    if (other != null) gate.cancel(other);
    expect(gate.owns(lease), true);
    TooltipOverlay.dismiss();
    await settle(tester);
    expect(TooltipOverlay.isShowing, true);
  });

  Future<void> nested(WidgetTester tester) async {
    tester.view.padding = FakeViewPadding(
      top: 24 * tester.view.devicePixelRatio,
      bottom: 20 * tester.view.devicePixelRatio,
    );
    addTearDown(tester.view.resetPadding);
    await tester.pumpWidget(
      MaterialApp(
        home: Padding(
          padding: const EdgeInsets.only(top: 100, bottom: 60),
          child: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) {
                host = context;
                return Scaffold(
                  body: Stack(
                    children: [
                      Positioned(
                        top: 92,
                        left: 200,
                        child: GravityAnchor(
                          selector: 'tip',
                          builder: (context, ready) =>
                              const SizedBox(width: 40, height: 40),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    final fixed = CampaignContent.fromJson({
      'contentId': 'nested',
      'deliveryMethod': 'tooltip',
      'contentType': 'native',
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
            'text': 'Nested tooltip',
            'style': <String, dynamic>{},
          },
        ],
      },
    });
    TooltipOverlay.show(
      context: host,
      content: fixed,
      campaign: campaign,
      config: TooltipConfig(position: TooltipPosition.top),
      selector: 'tip',
    );
    await settle(tester);
  }

  testWidgets('FL-TIP-nested-navigator-does-not-apply-window-insets-twice', (
    tester,
  ) async {
    await nested(tester);
    final geometry = tester
        .renderObject<TooltipRender>(find.byType(TooltipLayout))
        .geometry!;
    expect(geometry.direction.name, 'top');
    expect(geometry.rect!.top, closeTo(16, .5));
  });

  testWidgets('FL-TIP-root-back-closes-nested-navigator-tooltip', (
    tester,
  ) async {
    await nested(tester);
    expect(TooltipOverlay.isShowing, true);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(TooltipOverlay.isShowing, false);
    expect(events.whereType<ContentCloseEvent>().length, 1);
  });

  testWidgets('FL-TIP-resolved-campaign-lock-skip-logs-contract-line', (
    tester,
  ) async {
    await mount(tester);
    final originalConsole = LoggerManager.consoleLogsEnabled;
    LoggerManager.consoleLogsEnabled = false;
    LoggerManager.instance.configure(LogLevel.info);
    addTearDown(() {
      LoggerManager.consoleLogsEnabled = originalConsole;
      LoggerManager.instance.configure(LogLevel.none);
    });
    GravitySDK.instance.lockPresentation();
    TooltipOverlay.show(
      context: host,
      content: content,
      campaign: campaign,
      config: TooltipConfig(),
      selector: 'tip',
    );
    await settle(tester);
    expect(
      talker.history.map((entry) => entry.message),
      contains('Presentation is locked, skipped content for campaign tip'),
    );
  });
  for (final removed in [false, true]) {
    testWidgets(
      'selection lost before attachment reselects then stays bound (removed=$removed)',
      (tester) async {
        var y = 200.0, exists = true;
        final fallbackKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            home: StatefulBuilder(
              builder: (context, set) {
                host = context;
                update = set;
                return Scaffold(
                  body: Stack(
                    children: [
                      if (exists)
                        Positioned(
                          key: const ValueKey('provisional-position'),
                          top: y,
                          left: 100,
                          child: GravityAnchor(
                            key: const ValueKey('provisional'),
                            selector: 'tip',
                            builder: (_, _) =>
                                const SizedBox(width: 80, height: 40),
                          ),
                        ),
                      Positioned(
                        key: const ValueKey('fallback-position'),
                        top: 360,
                        left: 100,
                        child: GravityAnchor(
                          key: const ValueKey('fallback'),
                          selector: 'tip',
                          builder: (_, _) =>
                              SizedBox(key: fallbackKey, width: 80, height: 40),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        final first = AnchorRegistry.instance.getAnchorData('tip');
        TooltipOverlay.show(
          context: host,
          content: content,
          campaign: campaign,
          config: TooltipConfig(),
          selector: 'tip',
        );
        await tester.pump();
        expect(events.whereType<ContentImpressionEvent>(), isEmpty);
        if (!removed) {
          AnchorRegistry.instance.register('queued', fallbackKey, LayerLink());
          TooltipOverlay.show(
            context: host,
            content: content,
            campaign: campaign,
            config: TooltipConfig(),
            selector: 'queued',
          );
        }
        update(() {
          if (removed) {
            exists = false;
          } else {
            y = -100;
          }
        });
        await tester.pump();
        await settle(tester);
        expect(TooltipOverlay.isShowing, true);
        if (!removed) {
          expect(
            tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
            'queued',
          );
          TooltipOverlay.dismiss();
          await settle(tester);
          expect(TooltipOverlay.isShowing, true);
        }
        final bound = tester
            .widget<TooltipContent>(find.byType(TooltipContent))
            .registration;
        expect(bound, isNot(same(first)));
        expect(
          events.whereType<ContentImpressionEvent>().length,
          removed ? 1 : 2,
        );
        expect(
          events.whereType<ContentCloseEvent>().length,
          removed ? 0 : 1,
        );
        update(() {
          exists = true;
          y = 200;
        });
        await settle(tester);
        expect(
          tester
              .widget<TooltipContent>(find.byType(TooltipContent))
              .registration,
          same(bound),
        );
        await tester.pumpWidget(const SizedBox());
        await settle(tester);
      },
    );
  }
  testWidgets(
    'queued response keeps its budget while its anchor is hidden',
    (tester) async {
      var y = 300.0;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, set) {
              host = context;
              update = set;
              return Scaffold(
                body: Stack(
                  children: [
                    Positioned(
                      top: 100,
                      left: 100,
                      child: GravityAnchor(
                        selector: 'tip',
                        builder: (_, _) =>
                            const SizedBox(width: 80, height: 40),
                      ),
                    ),
                    Positioned(
                      top: y,
                      left: 100,
                      child: GravityAnchor(
                        selector: 'second',
                        builder: (_, _) =>
                            const SizedBox(width: 80, height: 40),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'tip',
      );
      await settle(tester);
      final owner = AnchorRegistry.instance.getAnchorData('second');
      TooltipOverlay.show(
        context: host,
        content: content,
        campaign: campaign,
        config: TooltipConfig(),
        selector: 'second',
      );
      await tester.pump(const Duration(seconds: 30));
      update(() => y = -100);
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));
      TooltipOverlay.dismiss();
      await settle(tester);
      expect(TooltipOverlay.isShowing, false);
      expect(AnchorRegistry.instance.wasClosedSilently('second'), false);
      await tester.pump(const Duration(seconds: 9));
      expect(AnchorRegistry.instance.wasClosedSilently('second'), false);
      update(() => y = 300);
      await settle(tester);
      expect(TooltipOverlay.isShowing, true);
      expect(
        tester.widget<TooltipContent>(find.byType(TooltipContent)).registration,
        same(owner),
      );
      expect(
        events.whereType<ContentImpressionEvent>().length,
        2,
      );
      TooltipOverlay.dismiss();
      await settle(tester);
    },
  );
}
