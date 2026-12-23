import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/loopback_http_overrides.dart';

class _Routes extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previous) {
    if (previous != null) pushed.add(route);
  }
}

const _emptyShapes = <String, Map<String, Object?>>{
  '{}': {},
  'action only': {
    'onVisibleImpression': {'action': 'visible_impression'},
  },
  'framed': {
    'frameUI': {
      'close': null,
      'container': {
        'style': {
          'backgroundColor': '#FFFFFF',
          'cornerRadius': 16,
          'padding': {'left': 16, 'right': 16, 'top': 16, 'bottom': 16},
        },
      },
    },
    'elements': <Object?>[],
    'onVisibleImpression': {'action': 'visible_impression'},
  },
  'all actions': {
    'elements': null,
    'onLoad': {'action': 'load'},
    'onImpression': {'action': 'impression'},
    'onVisibleImpression': {'action': 'visible_impression'},
    'onClose': {'action': 'close'},
  },
};

/// A campaign as the server sends it; [content] is what differs.
String _answer(String content, {String campaign = ''}) =>
    '{$campaign"payload":[{"campaignId":"high","experienceId":"e",'
    '"variationId":"v","decisionId":"d","testId":"t",'
    '"contents":[{"contentId":"c1:h",$content,"events":['
    '{"type":"visible_impression","urls":["/visible_impression/high"]},'
    '{"type":"click","urls":["/click/high"]},'
    '{"type":"follow_url","urls":["/click/high"]},'
    '{"type":"follow_deeplink","urls":["/click/high"]},'
    '{"type":"request_push","urls":["/click/high"]}]}]}]}';

const _untyped = '"deliveryMethod":"","contentType":"native"';

final _emptyAnswers = {
  'without variables': _answer(
    '"deliveryMethod":"bottom_sheet","contentType":"native",'
    '"custom":{"json":"{}"}',
  ),
  'without a delivery method': _answer(_untyped),
  'with an action only': _answer(
    '"deliveryMethod":"bottom_sheet","contentType":"native",'
    '"variables":{"onVisibleImpression":{"action":"visible_impression"}},'
    r'"custom":{"json":"{\n  \"onVisibleImpression\": {\n    '
    r'\"action\": \"visible_impression\"\n  }\n}"}',
  ),
};

final _skippedAnswers = {
  'content the app draws': _answer(
    '"deliveryMethod":"modal","contentType":"banner",'
    '"variables":{"custom":"json","color_name":"blue"},'
    r'"custom":{"json":"{\r\n  \"custom\": \"json\",\r\n  '
    r'\"color_name\": \"blue\"\r\n}"}',
    campaign: '"selector":"s",',
  ),
  'an empty delivery method with a selector': _answer(
    _untyped,
    campaign: '"selector":"s",',
  ),
  'an empty delivery method with a placeholder': _answer(
    '$_untyped,"placeholderId":"p"',
  ),
  'an absent delivery method': _answer('"contentType":"native"'),
};

Map<String, Object?> _text(String text) => {
  'frameUI': {
    'container': {'style': <String, Object?>{}},
  },
  'elements': [
    {'type': 'text', 'text': text, 'style': <String, Object?>{}},
  ],
};

final _snackbar = <String, Object?>{
  'deliveryMethod': 'snackbar',
  'templateSystemName': 'snackbar-1',
  'variables': _text('Snackbar content'),
};

void main() {
  final sdk = GravitySDK.instance;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/page',
  );
  late HttpServer server;
  final chosen = <String>[];
  final gets = <String>[];
  final callbacks = <String>[];
  final routes = _Routes();
  var serial = 0;
  // What the server answers for the campaign "high".
  var campaigns = <String>['high'];
  var delay = 0;
  var method = 'bottom_sheet';
  var wrimpStatus = 200;
  Map<String, Object?> high = {};
  var answeredId = 'high';
  var otherContents = <Object?>[];
  // Replaces the whole campaign "high"; its URLs have no host.
  String? answered;
  Future<void> Function()? onChoose;

  List<Object?> eventsOf(String id) => [
    for (final type in ['load', 'impression', 'visible_impression', 'close'])
      {
        'type': type,
        'urls': ['http://127.0.0.1:${server.port}/$type/$id'],
      },
  ];

  Future<void> configure({InAppPreparation? preparation}) async {
    await sdk.initialize(
      apiKey: 'local',
      section: 'local',
      gravityEventCallback: (event) => callbacks.add('${event.runtimeType}'),
      inAppPreparation: preparation,
    );
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  }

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
    ErrorReporter.disableNetworkForTests = true;
    Api.retryDelays = const [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        gets.add(request.uri.path);
        if (request.uri.path.startsWith('/visible_impression/')) {
          request.response.statusCode = wrimpStatus;
        }
        await request.response.close();
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      Map<String, Object?> answer;
      if (request.uri.path == '/choose') {
        final data = (body['data'] as List).single as Map<String, dynamic>;
        // An anchor asks by selector and gets the campaign "high".
        final id = data['campaignId'] as String? ?? 'high';
        chosen.add(id);
        await onChoose?.call();
        answer = {
          'data': [
            {
              'payload': [
                {
                  'campaignId': id == 'high' ? answeredId : id,
                  'experienceId': 'e',
                  'variationId': 'v',
                  'decisionId': 'd',
                  'contents': [
                    {
                      'contentId': id,
                      'contentType': 'native',
                      'deliveryMethod': id == 'high' ? method : 'bottom_sheet',
                      if (id != 'high') 'variables': _text('Low content'),
                      'events': eventsOf(id),
                      if (id == 'high') ...high,
                      if (id == 'snackbar') ..._snackbar,
                    },
                    if (id == 'high') ...otherContents,
                  ],
                },
              ],
            },
          ],
        };
        if (id == 'high' && answered != null) {
          final local = answered!.replaceAll(
            '["/',
            '["http://127.0.0.1:${server.port}/',
          );
          answer = {
            'data': [jsonDecode(local)],
          };
        }
      } else {
        var priority = campaigns.length;
        answer = {
          'campaigns': [
            for (final id in campaigns)
              {
                'campaignId': id,
                'priority': priority--,
                'delayTime': id == 'high' ? delay : 0,
              },
          ],
        };
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
          ...answer,
        }),
      );
      await request.response.close();
    });
    await configure();
  });

  setUp(() async {
    serial++;
    SessionManager.instance.resetIdentityQueueForTests();
    await sdk.resetUser();
    sdk.unlockPresentation();
    chosen.clear();
    gets.clear();
    callbacks.clear();
    routes.pushed.clear();
    campaigns = ['high'];
    delay = 0;
    method = 'bottom_sheet';
    wrimpStatus = 200;
    high = {'variables': <String, Object?>{}};
    answeredId = 'high';
    otherContents = [];
    answered = null;
    onChoose = null;
  });

  tearDownAll(() => server.close(force: true));

  Future<void> ms(int value) =>
      Future<void>.delayed(Duration(milliseconds: value));

  /// Alternates frames with real time: route animations need the first and
  /// loopback requests the second.
  Future<void> settle(WidgetTester tester, [int rounds = 40]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(() => ms(3));
    }
  }

  Future<void> show(BuildContext context, {bool event = false}) => event
      ? sdk.triggerEvent(
          context: context,
          events: [CustomEvent(type: 'custom-v1', name: 'test')],
          pageContext: page,
        )
      : sdk.trackView(context: context, pageContext: page);

  /// One entry of the app, from the call until nothing moves any more.
  Future<void> enter(
    WidgetTester tester,
    BuildContext context, {
    bool event = false,
  }) async {
    var done = false;
    await tester.runAsync(() async {
      unawaited(show(context, event: event).whenComplete(() => done = true));
      await ms(5);
    });
    for (var i = 0; !done && i < 300; i++) {
      await settle(tester, 1);
    }
    expect(done, isTrue, reason: 'the entry did not finish');
    await settle(tester);
  }

  int count(String path) => gets.where((get) => get == path).length;
  int wrimps() => count('/visible_impression/high');

  void expectNothingShown(WidgetTester tester) {
    expect(routes.pushed, isEmpty);
    expect(ModalImpression.hasLivePresentation, isFalse);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('Host page').hitTestable(), findsOneWidget);
  }

  void entryTest(
    String name,
    Future<void> Function(WidgetTester tester, BuildContext context) body,
  ) {
    testWidgets(name, (tester) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [routes],
          home: Builder(
            builder: (value) {
              context = value;
              return const Scaffold(body: Center(child: Text('Host page')));
            },
          ),
        ),
      );
      var cleared = false;
      try {
        await body(tester, context);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        // A send left behind would outlive the clock of this test and hold
        // the queue in the next one.
        final outbox = GravityRepo.instance.outbox;
        for (var i = 0; !outbox.isIdle && i < 300; i++) {
          await settle(tester, 1);
        }
        await tester.runAsync(() async {
          unawaited(
            outbox.clearAllForTests().whenComplete(() => cleared = true),
          );
          await ms(5);
        });
        for (var i = 0; !cleared && i < 300; i++) {
          await settle(tester, 1);
        }
        await tester.pump(const Duration(seconds: 30));
      }
      expect(cleared, isTrue, reason: 'the queue is still busy');
    });
  }

  for (final event in [false, true]) {
    final call = event ? 'triggerEvent' : 'trackView';
    for (final shape in _emptyShapes.entries) {
      entryTest('$call counts empty variation ${shape.key} once', (
        tester,
        context,
      ) async {
        high = {'variables': shape.value};
        campaigns = ['high', 'low'];
        await enter(tester, context, event: event);

        final loads = shape.value.containsKey('onLoad');
        expect(gets, [
          if (loads) '/load/high',
          '/visible_impression/high',
        ]);
        expect(callbacks, [if (loads) 'ContentLoadEvent']);
        expect(chosen, ['high'], reason: 'the opportunity is used');
        expectNothingShown(tester);
      });
    }
    for (final MapEntry(key: name, value: answer) in _emptyAnswers.entries) {
      entryTest('$call counts a real empty answer $name once', (
        tester,
        context,
      ) async {
        answered = answer;
        campaigns = ['high', 'low'];
        await enter(tester, context, event: event);
        expect(gets, ['/visible_impression/high']);
        expect(callbacks, isEmpty);
        expect(chosen, ['high'], reason: 'the opportunity is used');
        expectNothingShown(tester);
      });
    }
    for (final MapEntry(key: name, value: content) in {
      'variables null': {'variables': null},
      'variables missing': <String, Object?>{},
    }.entries) {
      entryTest('$call counts $name once', (tester, context) async {
        high = content;
        campaigns = ['high', 'low'];
        await enter(tester, context, event: event);
        expect(gets, ['/visible_impression/high']);
        expect(callbacks, isEmpty);
        expect(chosen, ['high']);
        expectNothingShown(tester);
      });
    }
  }

  for (final other in ['modal', 'full_screen', 'snackbar']) {
    entryTest('counts an empty $other variation once', (tester, context) async {
      method = other;
      await enter(tester, context);
      expect(gets, ['/visible_impression/high']);
      expect(callbacks, isEmpty);
      expectNothingShown(tester);
    });
  }

  entryTest('waits for the campaign delay', (tester, context) async {
    delay = 300;
    await tester.runAsync(() async {
      unawaited(show(context));
      await ms(150);
    });
    expect(chosen, ['high']);
    expect(gets, isEmpty);
    await tester.runAsync(() => ms(250));
    await settle(tester);
    expect(gets, ['/visible_impression/high']);
  });

  entryTest('the app has nothing to prepare', (tester, context) async {
    final prepared = <String>[];
    await tester.runAsync(
      () => configure(
        preparation: InAppPreparation(
          handler: (content, _) async {
            prepared.add(content.contentId);
            return null;
          },
        ),
      ),
    );
    await enter(tester, context);
    await tester.runAsync(configure);
    expect(prepared, isEmpty);
    expect(gets, ['/visible_impression/high']);
  });

  entryTest('the next entry can show another campaign', (
    tester,
    context,
  ) async {
    await enter(tester, context);
    campaigns = ['low'];
    await enter(tester, context, event: true);
    expect(chosen, ['high', 'low']);
    expect(find.text('Low content'), findsOneWidget);
    expect(wrimps(), 1);
  });

  entryTest('an undelivered impression keeps the campaign back', (
    tester,
    context,
  ) async {
    wrimpStatus = 503;
    await enter(tester, context);
    expect(wrimps(), 1);
    final queued = GravityRepo.instance.outbox.snapshot
        .where((entry) => entry.isModalImpression)
        .map((entry) => entry.id)
        .toList();
    expect(queued, hasLength(1));

    await enter(tester, context);
    expect(chosen, ['high']);
    expect(
      GravityRepo.instance.outbox.snapshot
          .where((entry) => entry.isModalImpression)
          .map((entry) => entry.id),
      queued,
    );

    wrimpStatus = 200;
    final before = wrimps();
    await tester.runAsync(() async {
      sdk.flushQueue();
      await ms(5);
    });
    await settle(tester);
    expect(wrimps(), before + 1);
    expect(GravityRepo.instance.outbox.snapshot, isEmpty);

    await enter(tester, context);
    expect(chosen, ['high', 'high']);
    expect(wrimps(), before + 2);
    expectNothingShown(tester);
  });

  entryTest('a rejected impression frees the campaign', (
    tester,
    context,
  ) async {
    wrimpStatus = 404;
    await enter(tester, context);
    expect(wrimps(), 1);
    expect(GravityRepo.instance.outbox.snapshot, isEmpty);
    wrimpStatus = 200;
    await enter(tester, context);
    expect(chosen, ['high', 'high']);
    expect(wrimps(), 2);
  });

  for (final event in [false, true]) {
    entryTest(
      'two calls at once count once (trackView + ${event ? 'triggerEvent' : 'trackView'})',
      (tester, context) async {
        await tester.runAsync(() async {
          await Future.wait([show(context), show(context, event: event)]);
        });
        await settle(tester);
        expect(gets, ['/visible_impression/high']);
        expectNothingShown(tester);
      },
    );
    entryTest(
      'a second ${event ? 'triggerEvent' : 'trackView'} during the delay counts once',
      (tester, context) async {
        delay = 100;
        await tester.runAsync(() async {
          final first = show(context);
          await ms(60);
          await Future.wait([first, show(context, event: event)]);
        });
        await settle(tester);
        expect(gets, ['/visible_impression/high']);
      },
    );
  }

  for (final event in [false, true]) {
    final call = event ? 'triggerEvent' : 'trackView';

    /// Nothing is counted in the refused entry, nothing holds the campaign
    /// back in the next one, and the refused entry asks for no other campaign.
    Future<void> expectRefused(
      WidgetTester tester,
      BuildContext context, {
      Future<void> Function()? restore,
    }) async {
      campaigns = ['high', 'low'];
      await enter(tester, context, event: event);
      expect(gets, isNot(contains('/visible_impression/high')));
      expect(chosen, ['high']);
      onChoose = null;
      delay = 0;
      await restore?.call();
      await enter(tester, context, event: event);
      expect(chosen, ['high', 'high']);
      expect(wrimps(), 1);
    }

    entryTest('$call counts nothing under a lock', (tester, context) async {
      sdk.lockPresentation();
      await expectRefused(
        tester,
        context,
        restore: () async => sdk.unlockPresentation(),
      );
    });

    entryTest('$call counts nothing when locked during the delay', (
      tester,
      context,
    ) async {
      delay = 100;
      onChoose = () async => Timer(
        const Duration(milliseconds: 40),
        sdk.lockPresentation,
      );
      await expectRefused(
        tester,
        context,
        restore: () async => sdk.unlockPresentation(),
      );
    });

    entryTest('$call counts nothing when the user changes during the delay', (
      tester,
      context,
    ) async {
      delay = 100;
      onChoose = () async => Timer(
        const Duration(milliseconds: 40),
        () => sdk.setUser('other', 'other'),
      );
      await expectRefused(
        tester,
        context,
        restore: () async => tester.runAsync(sdk.resetUser),
      );
    });

    entryTest('$call counts nothing when the screen changes during the delay', (
      tester,
      context,
    ) async {
      delay = 100;
      final navigator = Navigator.of(context);
      onChoose = () async => Timer(
        const Duration(milliseconds: 40),
        () => navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Other page')),
          ),
        ),
      );
      await expectRefused(
        tester,
        context,
        restore: () async {
          navigator.pop();
          await settle(tester);
        },
      );
    });

    entryTest('$call counts nothing for a stale answer', (
      tester,
      context,
    ) async {
      sdk.staleContentTimeout = const Duration(milliseconds: 60);
      addTearDown(() => sdk.staleContentTimeout = const Duration(seconds: 10));
      onChoose = () => ms(90);
      await expectRefused(
        tester,
        context,
        restore: () async =>
            sdk.staleContentTimeout = const Duration(seconds: 10),
      );
    });

    for (final other in [
      'bottom_sheet', 'modal', 'full_screen', 'snackbar', '', //
    ]) {
      final name = other.isEmpty ? 'untyped content' : other;
      entryTest('$call counts no empty $name while an in-app is open', (
        tester,
        context,
      ) async {
        // A Navigator's own context is not covered by the open window, so the
        // window itself is all that is in the way.
        method = other;
        if (other.isEmpty) high = {};
        campaigns = ['low'];
        final navigator = Navigator.of(context);
        await enter(tester, navigator.context);
        expect(find.text('Low content'), findsOneWidget);
        chosen.clear();
        gets.clear();
        await expectRefused(
          tester,
          navigator.context,
          restore: () async {
            expect(find.text('Low content'), findsOneWidget);
            navigator.pop();
            await settle(tester);
          },
        );
      });
    }

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.paused,
    ]) {
      entryTest('$call counts nothing while the app is ${state.name}', (
        tester,
        context,
      ) async {
        void change(List<AppLifecycleState> states) => states.forEach(
          tester.binding.handleAppLifecycleStateChanged,
        );
        change([
          AppLifecycleState.inactive,
          if (state == AppLifecycleState.paused) ...[
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
          ],
        ]);
        await expectRefused(
          tester,
          context,
          restore: () async {
            change([
              if (state == AppLifecycleState.paused) ...[
                AppLifecycleState.hidden,
                AppLifecycleState.inactive,
              ],
              AppLifecycleState.resumed,
            ]);
            // Coming back alone counts nothing: only a new entry does.
            await settle(tester);
            expect(gets, isNot(contains('/visible_impression/high')));
          },
        );
      });
    }
  }

  for (final other in ['modal', '']) {
    final name = other.isEmpty ? 'untyped content' : other;
    entryTest('an empty $name counts while a snackbar is open', (
      tester,
      context,
    ) async {
      campaigns = ['snackbar'];
      await enter(tester, context);
      expect(find.text('Snackbar content'), findsOneWidget);

      campaigns = ['high'];
      method = other;
      if (other.isEmpty) high = {};
      await enter(tester, context, event: true);
      expect(wrimps(), 1);
      expect(find.text('Snackbar content'), findsOneWidget);
      expect(routes.pushed, isEmpty);
    });
  }

  // The renderability check takes a blank image for a real one.
  const blankImage = <String, Object?>{
    'frameUI': {
      'container': {
        'style': {'backgroundImage': ''},
      },
    },
    'elements': <Object?>[],
  };
  for (final other in ['bottom_sheet', 'modal']) {
    entryTest('an anchor still opens an empty $other with a blank image', (
      tester,
      context,
    ) async {
      method = other;
      high = {'variables': blankImage};
      await tester.runAsync(() async {
        unawaited(sdk.fetchAnchorContent(context: context, selector: 'anchor'));
        await ms(5);
      });
      await settle(tester);
      expect(chosen, ['high']);
      expect(routes.pushed, hasLength(1));
    });
  }

  const url = 'http://127.0.0.1/visible_impression/high';
  final damaged = <String, Map<String, Object?>>{
    'unknown element types only': {
      'variables': {
        'elements': [
          {'type': 'future-element'},
        ],
      },
    },
    'elements of a wrong type': {
      'variables': {'elements': 'oops'},
    },
    'a products container without products': {
      'variables': {
        'elements': [
          {'type': 'products-container', 'style': <String, Object?>{}},
        ],
      },
    },
    'variables of a wrong type': {'variables': <Object?>[]},
    for (final text in ['{"a":1}', 'broken', '[]'])
      'custom json $text': {
        'custom': {'json': text},
      },
    'no impression URL without variables': {
      'events': [
        {'type': 'visible_impression', 'urls': <Object?>[]},
      ],
    },
    'an unknown delivery method without variables': {
      'deliveryMethod': 'future-method',
    },
    'an empty delivery method with variables': {
      'variables': <String, Object?>{},
      'deliveryMethod': '',
    },
    'an unknown key in variables': {
      'variables': {
        'blocks': [1],
      },
    },
    'no events': {'variables': <String, Object?>{}, 'events': null},
    'no impression URL': {
      'variables': <String, Object?>{},
      'events': [
        {'type': 'visible_impression', 'urls': <Object?>[]},
        {
          'type': 'click',
          'urls': [url],
        },
      ],
    },
    'an unknown delivery method': {
      'variables': <String, Object?>{},
      'deliveryMethod': 'future-method',
    },
    'inline delivery': {
      'variables': <String, Object?>{},
      'deliveryMethod': 'inline',
    },
    'tooltip delivery': {
      'variables': <String, Object?>{},
      'deliveryMethod': 'tooltip',
    },
  };
  final siblings = <String, Object?>{
    'a step': {
      'contentId': 'step',
      'step': 1,
      'contentType': 'native',
      'deliveryMethod': 'bottom_sheet',
      'variables': _text('Step content'),
    },
    'a damaged content': {'contentId': 'damaged'},
  };
  for (final event in [false, true]) {
    final call = event ? 'triggerEvent' : 'trackView';

    Future<void> expectSkipped(
      WidgetTester tester,
      BuildContext context,
    ) async {
      campaigns = ['high', 'low'];
      await enter(tester, context, event: event);
      expect(chosen, ['high', 'low']);
      expect(find.text('Low content'), findsOneWidget);
      expect(wrimps(), 0);
      expect(count('/visible_impression/low'), 1);
    }

    for (final MapEntry(key: name, value: content) in damaged.entries) {
      entryTest('$call skips $name for the next campaign', (
        tester,
        context,
      ) async {
        high = content;
        await expectSkipped(tester, context);
      });
    }
    for (final MapEntry(key: name, value: answer) in _skippedAnswers.entries) {
      entryTest('$call skips an answer with $name for the next campaign', (
        tester,
        context,
      ) async {
        answered = answer;
        await expectSkipped(tester, context);
      });
    }
    for (final MapEntry(key: name, value: sibling) in siblings.entries) {
      entryTest('$call skips an empty root next to $name', (
        tester,
        context,
      ) async {
        otherContents = [sibling];
        await expectSkipped(tester, context);
      });
    }

    entryTest('$call skips an empty answer for a campaign it did not ask for', (
      tester,
      context,
    ) async {
      answeredId = 'other';
      await expectSkipped(tester, context);
    });

    entryTest(
      '$call still opens a blank image of a campaign it did not ask for',
      (
        tester,
        context,
      ) async {
        answeredId = 'other';
        high = {'variables': blankImage};
        await enter(tester, context, event: event);
        expect(routes.pushed, hasLength(1));
      },
    );

    entryTest('$call still counts text content from its window', (
      tester,
      context,
    ) async {
      high = {'variables': _text('High content')};
      await enter(tester, context, event: event);
      expect(find.text('High content'), findsOneWidget);
      expect(gets, ['/visible_impression/high']);
      expect(callbacks, ['ContentVisibleImpressionEvent']);
    });
  }

  test('NoShow returns an empty variation and counts nothing', () async {
    final response = await sdk.trackViewNoShow(pageContext: page);
    expect(
      response!.data.data.single.payload.single.contents.single.contentId,
      'high',
    );
    await ms(50);
    expect(gets, isEmpty);
  });
}
