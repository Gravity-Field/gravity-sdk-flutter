import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' hide Action;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/bottom_sheet/bottom_sheet_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/full_screen/full_screen_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:gravity_sdk/src/utils/clock.dart';

import 'tooltip_geometry_runner.dart';
import 'loopback_http_overrides.dart';
import 'inert_timer.dart';

class _Request {
  _Request(this.input);
  final Map<String, dynamic> input;
  final response = Completer<Map<String, dynamic>>();
  String get selector => input['data'][0]['selector'] as String;
}

class DecisionServer {
  late HttpServer _server;
  final requests = <_Request>[];
  final exchanges = <String>[];
  String get baseUrl => 'http://127.0.0.1:${_server.port}';
  Future<void> start() async {
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'canonical',
      packageName: 'canonical',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'test',
      id: 'test',
    );
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.paceTimerFactory = immediatePaceTimer;
    Api.retryDelays = [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      final input = raw.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
      Map<String, dynamic> response = {
        'user': input['user'] ?? {'uid': 'u', 'ses': 's'},
        'data': <Object>[],
      };
      if (request.uri.path == '/choose') {
        final pending = _Request(input);
        requests.add(pending);
        response = await pending.response.future;
        exchanges.add(
          'POST /choose selector=${pending.selector} status=200 campaigns=${(response['data'] as List).length}',
        );
      } else if (request.uri.path.startsWith('/tracking/')) {
        exchanges.add('${request.method} ${request.uri.path} status=200');
      }
      request.response.headers.contentType = ContentType.json;
      request.response.persistentConnection = false;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    GravitySDK.instance.proxyUrl = baseUrl;
    await GravitySDK.instance.initialize(
      apiKey: 'local',
      section: 'canonical',
      logLevel: LogLevel.none,
    );
  }

  Future<void> close() async {
    OutboxDispatcher.paceTimerFactory = null;
    await _server.close(force: true);
  }
}

class _Anchor {
  _Anchor(Map<String, dynamic> json)
    : id = json['id'],
      selector = json['selector'],
      screen = json['screen'],
      rect = fixtureRect(json['rect']),
      clip = fixtureRect(json['clipRect'] ?? json['rect']);
  final String id, selector, screen;
  Rect rect, clip;
  final key = GlobalKey();
  VoidCallback? ready;
  AnchorData? owner;
  bool exists = true, detached = false;
}

class _Clip extends CustomClipper<Rect> {
  _Clip(this.rect);
  final Rect rect;
  @override
  Rect getClip(Size size) => rect;
  @override
  Rect getApproximateClipRect(Size size) => rect;
  @override
  bool shouldReclip(_Clip oldClipper) => rect != oldClipper.rect;
}

// A host spy observes forwarding without navigating the fixture's explicit scene.
class _HostRoute extends PageRouteBuilder<void> {
  _HostRoute(WidgetBuilder builder)
    : super(
        pageBuilder: (context, _, _) => builder(context),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        opaque: false,
      );
  @override
  RoutePopDisposition get popDisposition =>
      super.popDisposition == RoutePopDisposition.doNotPop
      ? RoutePopDisposition.doNotPop
      : RoutePopDisposition.bubble;
}

class _NavigationSpy extends NavigatorObserver {
  bool observingDismissal = false;
  int dismissalPops = 0;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (observingDismissal) dismissalPops++;
  }
}

class TooltipScenario {
  TooltipScenario(this.tester, this.server, this.vector)
    : input = vector['input'] as Map<String, dynamic>,
      startRequest = server.requests.length;
  final WidgetTester tester;
  final DecisionServer server;
  final Map<String, dynamic> vector, input;
  final int startRequest;
  final anchors = <String, _Anchor>{};
  final requests = <String, _Request>{};
  final labeled = <_Request>{};
  final events = <Map<String, String>>[];
  final eventDispatches = <Map<String, String>>[];
  final snapshotLabels = <String>{};
  final callbacks = <TrackingEvent>[];
  final hostSignals = <String>[];
  final actionCalls = <String>[];
  final announcements = <String>[];
  final transitions = <String>[];
  final seenOverlays = <String, Set<State>>{};
  final callbackOps = <String, List>{};
  final campaigns = <String, Campaign>{};
  final contents = <String, CampaignContent>{};
  final navigator = GlobalKey<NavigatorState>();
  final navigationSpy = _NavigationSpy();
  late BuildContext host;
  late StateSetter update;
  late Rect area;
  late Size surface;
  bool sampling = false,
      transitioning = false,
      batch = false,
      visibleFrame = false;
  bool? dismissalConsumed, backConsumed, escapeConsumed;
  int frame = 0, maximumAttached = 0, hostTaps = 0;
  bool? policyEqualToReference;
  int? firstShownFrame;
  DateTime? hiddenSince;
  String? lastTransition;
  TestGesture? pointer;
  double topBar = 0, bottomBar = 0;
  String? measuredAnchor;
  late DateTime startedAt;
  int sceneGeneration = 0;
  Duration get now => tester.binding.clock.now().difference(startedAt);

  Future<void> mount() async {
    startedAt = tester.binding.clock.now();
    surface = input['screenRect'] == null
        ? const Size(400, 800)
        : fixtureRect(input['screenRect']).size;
    area = input['visibleArea'] == null
        ? Offset.zero & surface
        : fixtureRect(input['visibleArea']);
    await tester.binding.setSurfaceSize(surface);
    // The test view and logical surface must describe the same window.
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = surface;
    TooltipOverlay.monotonicNow = () => now;
    Clock.now = () => DateTime.utc(2026, 12, 6).add(now);
    TooltipOverlay.frameIsVisible = () => visibleFrame;
    TooltipContent.sampleFrame = () => sampling;
    TooltipContent.transitionRunning = () => transitioning;
    GravitySDK.instance.unlockPresentation();
    GravitySDK.instance.setUser(
      'canonical-${vector['id']}-${sceneGeneration++}',
      'scenario',
    );
    GravitySDK.instance.gravityEventCallback = (event) {
      callbacks.add(event);
      final (type, content) = switch (event) {
        ContentImpressionEvent e => ('impression', e.content.contentId),
        ContentVisibleImpressionEvent e => (
          'visible_impression',
          e.content.contentId,
        ),
        ContentCloseEvent e => ('close', e.content.contentId),
        _ => ('', ''),
      };
      if (type.isNotEmpty) {
        events.add({'type': type, 'content': content});
        for (final dynamic op in callbackOps[type] ?? []) {
          if (op['verb'] == 'change-identity') {
            GravitySDK.instance.setUser(op['user'], op['session']);
          } else {
            fail('Unknown synchronous callback verb ${op['verb']}');
          }
        }
      }
    };
    GravityRepo.triggerEventUrlsObserver = (urls) {
      for (final url in urls) {
        final segments = Uri.parse(url).pathSegments;
        if (segments.length == 3 && segments.first == 'tracking') {
          eventDispatches.add({'type': segments[2], 'content': segments[1]});
        }
      }
    };
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<dynamic>(
      SystemChannels.accessibility,
      (message) async {
        if (message is Map && message['type'] == 'announce') {
          announcements.add(message['data']['message'] as String);
        }
        return null;
      },
    );
    for (final dynamic json in input['anchors'] ?? []) {
      final anchor = _Anchor(Map<String, dynamic>.from(json));
      anchors[anchor.id] = anchor;
    }
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [navigationSpy],
        builder: (context, child) => Localizations.override(
          context: context,
          locale: Locale(input['locale'] as String? ?? 'en'),
          child: child!,
        ),
        onGenerateRoute: (_) => _HostRoute(
          (context) => StatefulBuilder(
            builder: (context, set) {
              host = context;
              update = set;
              return Scaffold(
                extendBody: true,
                extendBodyBehindAppBar: true,
                appBar: topBar == 0 ? null : AppBar(toolbarHeight: topBar),
                bottomNavigationBar: bottomBar == 0
                    ? null
                    : SizedBox(height: bottomBar),
                body: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => hostTaps++,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      for (final a in anchors.values.where((a) => a.exists))
                        Positioned.fill(
                          key: ValueKey(a.id),
                          child: Offstage(
                            offstage: a.detached,
                            child: ClipRect(
                              clipper: _Clip(a.clip.intersect(area)),
                              child: Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  Positioned(
                                    left: a.rect.left,
                                    top: a.rect.top,
                                    width: a.rect.width,
                                    height: a.rect.height,
                                    child: GravityAnchor(
                                      key: a.key,
                                      selector: a.selector,
                                      builder: (context, ready) {
                                        a.ready = ready;
                                        return SizedBox(
                                          width: a.rect.width,
                                          height: a.rect.height,
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await drain();
    rememberOwners();
  }

  void rememberOwners() {
    for (final a in anchors.values.where((a) => a.exists)) {
      final context = a.key.currentContext;
      if (context != null) {
        a.owner ??= AnchorRegistry.instance.requestOwner(a.selector, context);
      }
    }
  }

  Future<void> drain({bool build = true}) async {
    // IO and asynchronous SDK work are drained without observing geometry frames.
    for (var i = 0; i < 100; i++) {
      await tester.idle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      if (build) await tester.pump();
      if (i >= 4 && GravityRepo.instance.outbox.isIdle) break;
    }
    expect(
      GravityRepo.instance.outbox.isIdle,
      true,
      reason: 'Callback and wire delivery did not drain',
    );
    record();
  }

  void record() {
    for (final element
        in find.byType(TooltipContent, skipOffstage: false).evaluate()) {
      final widget = element.widget as TooltipContent;
      seenOverlays
          .putIfAbsent(widget.content.contentId, () => <State>{})
          .add((element as StatefulElement).state);
    }
    final state = TooltipOverlay.debugDecisionState;
    final attached = state['attached'] == true;
    maximumAttached = mathMax(maximumAttached, attachedContentIds.length);
    if (attached && !TooltipOverlay.isShowing) {
      hiddenSince ??= tester.binding.clock.now();
    }
    if (TooltipOverlay.isShowing) hiddenSince = null;
    final next = attached
        ? (TooltipOverlay.isShowing ? 'shown' : 'hidden')
        : endedSilently
        ? 'ended_silently'
        : null;
    if (next != null && next != lastTransition) {
      transitions.add(next);
      lastTransition = next;
    }
    if (TooltipOverlay.isShowing) firstShownFrame ??= frame;
  }

  int mathMax(int a, int b) => a > b ? a : b;
  bool get endedSilently => anchors.values.any(
    (a) => AnchorRegistry.instance.wasClosedSilently(a.selector),
  );

  List<String> get attachedContentIds => [
    ...TooltipOverlay.debugDecisionState['attachedContents'] as List<String>,
    ...tester
        .widgetList<ModalContent>(find.byType(ModalContent))
        .map((w) => w.content.contentId),
    ...tester
        .widgetList<BottomSheetContent>(find.byType(BottomSheetContent))
        .map((w) => w.content.contentId),
    ...tester
        .widgetList<FullScreenContent>(find.byType(FullScreenContent))
        .map((w) => w.content.contentId),
  ];

  Future<void> sample({int milliseconds = 0, bool visible = true}) async {
    if (milliseconds != 0) {
      await tester.pump(
        Duration(milliseconds: milliseconds),
        EnginePhase.build,
      );
    }
    frame++;
    visibleFrame = visible;
    sampling = true;
    try {
      await tester.pump();
    } finally {
      sampling = false;
    }
    await drain();
    visibleFrame = false;
  }

  Future<void> mutate(VoidCallback change) async {
    update(change);
    if (!batch) {
      await drain();
      rememberOwners();
      AnchorRegistry.instance.notifyVisibilityChanged();
      await drain();
    }
  }

  Map<String, dynamic> campaignJson(
    String content,
    String delivery, {
    Map<String, dynamic>? config,
    Map<String, dynamic>? next,
  }) {
    final settings = {...?input['config'] as Map<String, dynamic>?, ...?config};
    Map<String, dynamic> body(String id, String method, int step) => {
      'contentId': id,
      'deliveryMethod': switch (method) {
        'sheet' => 'bottom_sheet',
        'fullscreen' => 'full_screen',
        _ => method,
      },
      if (method == 'snackbar') 'templateSystemName': 'snackbar-1',
      'contentType': 'native',
      if (step > 1) 'step': step,
      'variables': {
        ...settings,
        'frameUI': <String, dynamic>{
          ...?settings['frameUI'] as Map<String, dynamic>?,
          'container': {
            'style': {
              'backgroundColor': '#ffffff',
              'size': {'height': 80},
              'padding': {'left': 0, 'right': 0, 'top': 0, 'bottom': 0},
            },
          },
        },
        'elements': [
          {
            'type': 'text',
            'text': input['text'] ?? 'Tooltip text',
            'style': <String, dynamic>{},
          },
          for (final dynamic e in input['elements'] ?? [])
            {
              'type': 'button',
              'text': e['id'],
              'style': <String, dynamic>{},
              'onClick': {
                'action': 'copy',
                'copyData': e['action']['name'],
                'closeOnClick': e['action']['closeOnClick'],
              },
            },
          if (next != null && step == 1)
            {
              'type': 'button',
              'text': 'canonical-next',
              'style': <String, dynamic>{},
              'onClick': {
                'action': 'open_step',
                'step': next['step'],
                'closeOnClick': next['closeOnClick'],
              },
            },
        ],
        'onImpression': {'action': 'impression'},
        'onVisibleImpression': {'action': 'visible_impression'},
        'onClose': {'action': 'close'},
      },
      'events': [
        for (final type in ['impression', 'visible_impression', 'close'])
          {
            'type': type,
            'urls': ['${server.baseUrl}/tracking/$id/$type'],
          },
      ],
    };
    return {
      'selector': 'tip',
      'payload': [
        {
          'campaignId': '${vector['id']}-$content',
          'experienceId': 'e',
          'variationId': 'v',
          'decisionId': 'd',
          'contents': [
            body(content, delivery, 1),
            if (next != null)
              body(next['nextContent'], next['nextDelivery'], next['step']),
          ],
        },
      ],
    };
  }

  Future<void> labelRequest(String label) async {
    await drain();
    final available = server.requests
        .skip(startRequest)
        .where((r) => !labeled.contains(r))
        .toList();
    expect(
      available,
      isNotEmpty,
      reason:
          '${vector['id']} capture-request $label requires an outgoing choose',
    );
    requests[label] = available.first;
    labeled.add(available.first);
  }

  Future<void> operations(List operations) async {
    for (final dynamic raw in operations) {
      final op = Map<String, dynamic>.from(raw as Map);
      final verb = op['verb'];
      switch (verb) {
        case 'evaluate-request':
        case 'fetch-anchor':
          final a = anchors[op['anchor']]!;
          final before = server.requests.length;
          if (verb == 'fetch-anchor') {
            unawaited(
              GravitySDK.instance.fetchAnchorContent(
                context: a.key.currentContext!,
                selector: a.selector,
              ),
            );
          } else {
            a.ready!();
          }
          await drain();
          if (server.requests.length > before && op['request'] != null) {
            await labelRequest(op['request']);
          }
        case 'begin-public-request':
          unawaited(
            GravitySDK.instance.fetchAnchorContent(
              context: host,
              selector: op['selector'],
            ),
          );
          await labelRequest(op['request']);
        case 'capture-request':
          await labelRequest(op['request']);
        case 'deliver-response':
        case 'deliver-empty-response':
          final request = requests[op['request']];
          expect(
            request,
            isNotNull,
            reason: 'Response cannot create request ${op['request']}',
          );
          final data = <Map<String, dynamic>>[];
          if (verb == 'deliver-response') {
            final next = (input['operations'] as List)
                .where(
                  (o) =>
                      o['verb'] == 'open-step' && o['source'] == op['content'],
                )
                .firstOrNull;
            final json = campaignJson(
              op['content'],
              op['delivery'],
              config: op['config'] as Map<String, dynamic>?,
              next: next as Map<String, dynamic>?,
            );
            json['selector'] = request!.selector;
            final campaign = Campaign.fromJson(json);
            for (final content in campaign.payload.first.contents) {
              campaigns[content.contentId] = campaign;
              contents[content.contentId] = content;
            }
            data.add(json);
          }
          request!.response.complete({
            'user': request.input['user'] ?? {'uid': 'u', 'ses': 's'},
            'data': data,
          });
          await drain();
        case 'register-anchor':
          final a = _Anchor(Map<String, dynamic>.from(op['anchor']));
          expect(anchors.containsKey(a.id), false);
          await mutate(() => anchors[a.id] = a);
        case 'remove-anchor':
          await mutate(() => anchors[op['anchor']]!.exists = false);
        case 'detach-anchor':
          await mutate(() => anchors[op['anchor']]!.detached = true);
        case 'reattach-anchor':
          await mutate(() => anchors[op['anchor']]!.detached = false);
        case 'set-anchor-clip':
          await mutate(
            () => anchors[op['anchor']]!.clip = fixtureRect(op['rect']),
          );
        case 'move-anchor':
        case 'sample-frame':
          final a = anchors[op['anchor']]!;
          await mutate(() {
            a.rect = fixtureRect(op['rect']);
            a.clip = a.rect;
          });
          if (verb == 'sample-frame') {
            transitioning = op['transitioning'];
            await sample();
          }
        case 'move-anchor-over-frames':
          final a = anchors[op['anchor']]!;
          for (var i = 0; i < op['count']; i++) {
            await mutate(() {
              a.rect = a.rect.shift(
                Offset((op['deltaX'] as num).toDouble(), 0),
              );
              a.clip = a.rect;
            });
            await sample(milliseconds: op['intervalMs']);
          }
        case 'render-frames':
          for (var i = 0; i < op['count']; i++) {
            await sample(
              milliseconds: op['intervalMs'],
              visible: op['visible'] != false,
            );
          }
        case 'advance-time':
          await tester.pump(
            Duration(milliseconds: op['milliseconds']),
            EnginePhase.build,
          );
          await drain();
        case 'set-transition':
          transitioning = op['running'];
        case 'set-screen-current':
          if (op['current'] == false) {
            navigator.currentState!.push(
              _HostRoute(
                (context) => Scaffold(
                  body: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => hostTaps++,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            );
          } else {
            navigator.currentState!.pop();
          }
          await drain();
        case 'set-visible-area':
          final rect = fixtureRect(op['rect']);
          surface = Size(rect.right, rect.bottom);
          tester.view.physicalSize = surface;
          tester.view.viewPadding = FakeViewPadding(
            top: rect.top,
            left: rect.left,
          );
          await tester.binding.setSurfaceSize(surface);
          await mutate(() => area = rect);
        case 'set-hosting-bars':
          await mutate(() {
            topBar = (op['top'] as num).toDouble();
            bottomBar = (op['bottom'] as num).toDouble();
          });
        case 'measure-visibility':
          measuredAnchor = op['anchor'];
          assertSnapshot(op['label']);
        case 'snapshot':
          assertSnapshot(op['label']);
        case 'dismiss':
          await dismiss(op['reason']);
        case 'dismiss-content':
          if ((TooltipOverlay.debugDecisionState['attachedContents'] as List)
              .contains(op['content'])) {
            GravitySDK.instance.dismissInApp(op['content']);
          } else {
            await tester.binding.handlePopRoute();
          }
          await drain();
        case 'pointer-down':
          pointer = await tester.startGesture(
            Offset(
              (op['point']['x'] as num).toDouble(),
              (op['point']['y'] as num).toDouble(),
            ),
          );
        case 'pointer-move':
          await pointer!.moveTo(
            Offset(
              (op['point']['x'] as num).toDouble(),
              (op['point']['y'] as num).toDouble(),
            ),
          );
        case 'pointer-up':
          await pointer!.moveTo(
            Offset(
              (op['point']['x'] as num).toDouble(),
              (op['point']['y'] as num).toDouble(),
            ),
          );
          await pointer!.up();
          pointer = null;
          await drain();
        case 'activate-element':
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.setData') {
                actionCalls.add(call.arguments['text'] as String);
              }
              return null;
            },
          );
          await tester.tap(find.text(op['element']));
          await drain();
        case 'open-step':
          await tester.tap(find.text('canonical-next'));
          await drain();
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          await drain();
        case 'set-lock':
          if (op['locked']) {
            GravitySDK.instance.lockPresentation();
          } else {
            GravitySDK.instance.unlockPresentation();
          }
          await drain();
        case 'attempt-resolved-presentation':
          final json = campaignJson(op['content'], op['delivery']);
          final campaign = Campaign.fromJson(json);
          TooltipOverlay.show(
            context: host,
            content: campaign.payload.first.contents.first,
            campaign: campaign,
            config:
                campaign.payload.first.contents.first.variables.tooltipConfig ??
                TooltipConfig(),
            selector: anchors.values.first.selector,
          );
          await drain();
        case 'mark-instance-user-closed':
          anchors[op['anchor']]!.owner!.userClosedIdentity =
              IdentityVersion.current;
        case 'begin-turn':
          batch = true;
        case 'end-turn':
          batch = false;
          await drain();
          rememberOwners();
          AnchorRegistry.instance.notifyVisibilityChanged();
          await drain();
        case 'drain-tasks':
          await drain();
        case 'on-callback':
          callbackOps[op['type']] = op['operations'];
        case 'change-identity':
          GravitySDK.instance.setUser(op['user'], op['session']);
          await drain();
        case 'present-format':
          await presentFormat(op['delivery'], op['content']);
        case 'compare-format-policy':
          final outcomes = <String, List<bool>>{};
          for (final format in [
            op['reference'] as String,
            op['subject'] as String,
          ]) {
            for (final order in op['orders'] as List) {
              // Each comparison uses a new navigator, registrations and identity.
              await dispose();
              anchors.clear();
              callbacks.clear();
              events.clear();
              eventDispatches.clear();
              seenOverlays.clear();
              await mount();
              final first = order == 'subject-first'
                  ? format
                  : op['other'] as String;
              final second = order == 'subject-first'
                  ? op['other'] as String
                  : format;
              await presentFormat(first, '$format-$order-first');
              final before = [
                attachedContentIds.isNotEmpty,
                SnackBarContent.isShowing,
              ];
              await presentFormat(second, '$format-$order-second');
              outcomes['$format-$order'] = [
                ...before,
                attachedContentIds.isNotEmpty,
                SnackBarContent.isShowing,
              ];
            }
          }
          policyEqualToReference = (op['orders'] as List).every(
            (order) => listEquals(
              outcomes['${op['reference']}-$order'],
              outcomes['${op['subject']}-$order'],
            ),
          );
        default:
          fail('Unsupported canonical operation $verb');
      }
      if (!batch) {
        await tester.idle();
        record();
      }
    }
  }

  Future<void> presentFormat(String delivery, String id) async {
    final before = server.requests.length;
    // Explicit anchor fetching uses the same successful-campaign presentation
    // admission path for all in-app formats.
    unawaited(
      GravitySDK.instance.fetchAnchorContent(
        context: host,
        selector: anchors.values.first.selector,
      ),
    );
    await drain();
    expect(server.requests.length, before + 1);
    final request = server.requests.last;
    labeled.add(request);
    final json = campaignJson(id, delivery)..['selector'] = request.selector;
    request.response.complete({
      'user': request.input['user'],
      'data': [json],
    });
    await drain();
    for (var i = 0; i < 3; i++) {
      await sample();
    }
    if (delivery != 'tooltip') {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await drain();
    }
  }

  Future<void> dismiss(String reason) async {
    switch (reason) {
      case 'body-tap':
        final render = find.byType(TooltipLayout);
        if (render.evaluate().isNotEmpty) {
          final rect = tester
              .renderObject<TooltipRender>(render)
              .geometry
              ?.rect;
          if (rect != null) {
            await tester.tapAt(rect.topLeft + const Offset(5, 5));
          }
        }
      case 'dismiss-in-app':
        TooltipOverlay.dismiss();
      case 'back':
        navigationSpy.observingDismissal = true;
        final consumed = await navigator.currentState!.maybePop();
        navigationSpy.observingDismissal = false;
        backConsumed = dismissalConsumed = consumed;
        if (!consumed) hostSignals.add(reason);
      case 'keyboard-escape':
        final consumed = await tester.sendKeyDownEvent(
          LogicalKeyboardKey.escape,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
        escapeConsumed = dismissalConsumed = consumed;
        if (!consumed) hostSignals.add(reason);
      case 'accessibility-escape':
        final nodes = find
            .byWidgetPredicate(
              (w) => w is Semantics && w.properties.onDismiss != null,
            )
            .evaluate();
        final visible = nodes.where((e) {
          final render = e.findRenderObject();
          return render?.owner != null &&
              (e.widget as Semantics).properties.onDismiss != null;
        }).toList();
        var consumed = false;
        if (visible.isNotEmpty) {
          final node = tester.getSemantics(find.byWidget(visible.first.widget));
          if (node.getSemanticsData().hasAction(SemanticsAction.dismiss)) {
            tester.binding.performSemanticsAction(
              SemanticsActionEvent(
                type: SemanticsAction.dismiss,
                viewId: tester.view.viewId,
                nodeId: node.id,
              ),
            );
            consumed = true;
          }
        }
        escapeConsumed = dismissalConsumed = consumed;
        if (!consumed) hostSignals.add(reason);
      default:
        fail('Unknown dismissal reason $reason');
    }
    await drain();
  }

  void assertSnapshot(String label) {
    expect(
      snapshotLabels.add(label),
      true,
      reason: 'Snapshot labels must be unique',
    );
    final expected =
        vector['expectedOutcome']['snapshots']?[label] as Map<String, dynamic>?;
    if (expected != null) assertFields(expected);
  }

  void assertFields(Map<String, dynamic> expected) {
    record();
    final state = TooltipOverlay.debugDecisionState;
    for (final field in expected.keys) {
      dynamic actual;
      switch (field) {
        case 'snapshots':
          expect(snapshotLabels, containsAll((expected[field] as Map).keys));
          continue;
        case 'events':
          actual = eventDispatches;
        case 'chooseRequestsTotal':
          actual = server.requests.length - startRequest;
        case 'shown':
          actual = TooltipOverlay.isShowing;
        case 'attached':
          actual = state['attached'];
        case 'attachedContents':
          actual = attachedContentIds;
        case 'boundTo':
          actual = anchors.values
              .where((a) => identical(a.owner, state['registration']))
              .firstOrNull
              ?.id;
        case 'queue':
          actual = state['queue'];
        case 'endedSilently':
          actual = endedSilently;
        case 'closeCallbacks':
          actual = callbacks.whereType<ContentCloseEvent>().length;
        case 'impressionCallbacks':
          actual = callbacks.whereType<ContentImpressionEvent>().length;
        case 'visibleImpressionCallbacks':
          actual = callbacks.whereType<ContentVisibleImpressionEvent>().length;
        case 'closeEvents':
          actual = eventDispatches.where((e) => e['type'] == 'close').length;
        case 'userClosedInstances':
          actual = anchors.values
              .where(
                (a) => a.owner?.userClosedIdentity == IdentityVersion.current,
              )
              .map((a) => a.id)
              .toList();
        case 'navigationCount':
          actual = navigationSpy.dismissalPops;
        case 'hostTapCount':
          actual = hostTaps;
        case 'hostHandlerCalls':
          actual = hostSignals.length;
        case 'hostDismissalSignals':
          actual = hostSignals;
        case 'backConsumed':
          actual = backConsumed;
        case 'escapeConsumed':
          actual = escapeConsumed;
        case 'dismissalConsumed':
          actual = dismissalConsumed;
        case 'hiddenBudgetRemainingMs':
          actual = hiddenSince == null
              ? null
              : 10000 -
                    tester.binding.clock
                        .now()
                        .difference(hiddenSince!)
                        .inMilliseconds;
        case 'firstShownFrame':
          actual = firstShownFrame;
        case 'maximumSimultaneouslyAttached':
          actual = maximumAttached;
        case 'transitions':
          actual = transitions;
        case 'actionCalls':
          actual = actionCalls;
        case 'pendingBudgetRemainingMs':
          actual = state[field];
        case 'eligible':
          actual = AnchorRegistry.instance.isVisible(
            anchors[measuredAnchor]!.owner!,
          );
        case 'impressionsBeforeSecondDismissal':
          actual = events
              .where((e) => e['type'] == 'impression')
              .map((e) => e['content'])
              .toList();
        case 'sourceOverlayInstances':
          actual = seenOverlays['one']?.length ?? 0;
        case 'sourceImpressions':
          actual = events
              .where((e) => e['type'] == 'impression' && e['content'] == 'one')
              .length;
        case 'sourceCloseEvents':
          actual = eventDispatches
              .where((e) => e['type'] == 'close' && e['content'] == 'one')
              .length;
        case 'sourceCloseCount':
          actual = events
              .where((e) => e['type'] == 'close' && e['content'] == 'one')
              .length;
        case 'sourceEndedSilently':
          actual =
              seenOverlays['one']?.isNotEmpty == true &&
              !find
                  .byType(TooltipContent)
                  .evaluate()
                  .any(
                    (e) =>
                        (e.widget as TooltipContent).content.contentId == 'one',
                  ) &&
              !events.any((e) => e['type'] == 'close' && e['content'] == 'one');
        case 'sourceAttached':
          actual = (state['attachedContents'] as List).contains('one');
        case 'secondNotAttached':
          actual = !attachedContentIds.contains('two');
        case 'policyEqualToReference':
          actual = policyEqualToReference;
        case 'finalCloseCount':
          actual = events
              .where((e) => e['type'] == 'close' && e['content'] == 'two')
              .length;
        case 'announcement':
          actual = announcements.single;
        case 'announcementCount':
          actual = announcements.length;
        case 'closeAction':
          actual = tester
              .widgetList<Semantics>(find.byType(Semantics))
              .expand(
                (s) =>
                    s.properties.customSemanticsActions?.keys ??
                    <CustomSemanticsAction>[],
              )
              .single
              .label;
        case 'accessibilityModal':
          actual =
              tester
                  .widgetList<BlockSemantics>(find.byType(BlockSemantics))
                  .any((s) => s.blocking) &&
              tester
                  .widgetList<Semantics>(find.byType(Semantics))
                  .any((s) => s.properties.scopesRoute == true) &&
              tester
                  .widgetList<Focus>(find.byType(Focus))
                  .any(
                    (w) =>
                        w.focusNode?.debugLabel == 'Gravity tooltip' &&
                        w.focusNode!.hasFocus,
                  );
        case 'arrowTip':
        case 'bodyFrame':
        case 'side':
          final render = tester.renderObject<TooltipRender>(
            find.byType(TooltipLayout),
          );
          final g = render.geometry!;
          if (field == 'bodyFrame') {
            expectRect(g.rect!, expected[field]);
            continue;
          }
          if (field == 'side') {
            actual = g.direction.name;
          } else {
            expect(g.rect!.left + g.tip!.dx, closeTo(expected[field]['x'], .5));
            expect(g.rect!.top + g.tip!.dy, closeTo(expected[field]['y'], .5));
            continue;
          }
        case 'trackingIfPerFrame':
          final dynamic contentState = tester.state(
            find.byType(TooltipContent),
          );
          actual = contentState.debugTracking;
        default:
          fail('Unsupported canonical expectation $field');
      }
      expect(actual, expected[field], reason: '${vector['id']} $field');
    }
  }

  Future<void> dispose() async {
    for (final request in server.requests.skip(startRequest)) {
      if (!request.response.isCompleted) {
        request.response.complete({
          'user': request.input['user'] ?? <String, dynamic>{},
          'data': <Object>[],
        });
      }
    }
    await drain();
    await tester.pumpWidget(const SizedBox());
    VisibilityDetectorController.instance.notifyNow();
    AnchorRegistry.instance.clear();
    GravitySDK.instance.unlockPresentation();
    TooltipOverlay.dismiss();
    await drain();
    TooltipContent.sampleFrame = null;
    TooltipContent.transitionRunning = null;
    TooltipOverlay.frameIsVisible = null;
    GravityRepo.triggerEventUrlsObserver = null;
    Clock.now = DateTime.now;
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.view.resetViewPadding();
    await tester.binding.setSurfaceSize(null);
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<dynamic>(
      SystemChannels.accessibility,
      null,
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  }
}
