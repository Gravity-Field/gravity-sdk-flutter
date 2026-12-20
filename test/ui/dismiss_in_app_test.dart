import 'dart:async';

import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

const _windows = ['modal', 'bottom_sheet', 'full_screen', 'snackbar-1', 'snackbar-2'];
const _routes = ['modal', 'bottom_sheet', 'full_screen'];

void main() {
  final sdk = GravitySDK.instance;
  final log = <String>[];
  final originalInterval = VisibilityDetectorController.instance.updateInterval;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    sdk.apiKey = 'local';
    sdk.section = 'local';
    log.clear();
    sdk.gravityEventCallback = (event) {
      if (event is ContentCloseEvent) log.add('close');
    };
    GravityRepo.triggerEventUrlsObserver = log.addAll;
    GravityRepo.eventOverride = (_, _) async => const CampaignIdsResponse(user: User());
  });
  tearDown(() {
    sdk.gravityEventCallback = null;
    GravityRepo.triggerEventUrlsObserver = null;
    GravityRepo.eventOverride = null;
    VisibilityDetectorController.instance.updateInterval = originalInterval;
  });

  Map<String, dynamic> content(
    String window, {
    String? id,
    int? step = 1,
    List<Map<String, dynamic>> elements = const [],
  }) => {
    'contentId': id ?? window,
    'contentType': 'native',
    'deliveryMethod': window.startsWith('snackbar') ? 'snackbar' : window,
    if (window.startsWith('snackbar')) 'templateSystemName': window,
    'step': step,
    'variables': {
      'frameUI': {
        'container': {'style': <String, dynamic>{}},
        'close': <String, dynamic>{},
        'params': {'duration': 30},
      },
      'onClose': {'action': 'close'},
      'elements': [
        {
          'type': 'text',
          'text': 'body-${id ?? window}',
          'style': {'fontSize': 20},
        },
        ...elements,
      ],
    },
    'events': [
      {
        'type': 'close',
        'urls': ['https://tracking.example.test/close/${id ?? window}'],
      },
    ],
  };

  Map<String, dynamic> button(String text, Map<String, dynamic> onClick) => {
    'type': 'button',
    'text': text,
    'style': {'fontSize': 20},
    'onClick': onClick,
  };

  Finder body(String id) => find.text('body-$id');

  Future<BuildContext> host(WidgetTester tester, {TargetPlatform? platform}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: platform),
        home: const Scaffold(body: Text('host')),
      ),
    );
    return tester.element(find.text('host'));
  }

  Campaign campaignOf(List<Map<String, dynamic>> contents) => Campaign.fromJson({
    'payload': [
      {
        'campaignId': 'c',
        'experienceId': 'e',
        'variationId': 'v',
        'decisionId': 'd',
        'contents': contents,
      },
    ],
  });

  Future<void> show(
    WidgetTester tester,
    BuildContext context,
    List<Map<String, dynamic>> contents,
  ) async {
    final campaign = campaignOf([content('inline', step: null), ...contents]);
    sdk.openStep(
      context: context,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: campaign.payload.single.contents.first,
      campaign: campaign,
    );
    await tester.pumpAndSettle();
  }

  Future<void> userClose(WidgetTester tester, String window) async {
    if (window.startsWith('snackbar')) {
      await tester.fling(body(window), const Offset(0, -100), 1000);
    } else {
      await tester.binding.handlePopRoute();
    }
    await tester.pumpAndSettle();
  }

  /// The result after everything has settled, null when it never completed.
  Future<bool?> settled(WidgetTester tester, Future<bool> dismissal) async {
    bool? result;
    unawaited(dismissal.then((value) => result = value));
    await tester.pumpAndSettle();
    await tester.pump();
    return result;
  }

  Future<bool?> dismiss(WidgetTester tester, String id) => settled(tester, sdk.dismissInApp(id));

  List<String> closeLog(String id) => [
    'https://tracking.example.test/close/$id',
    'close',
  ];

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  }

  for (final window in _windows) {
    testWidgets('$window closes once, as a user close, and can be shown again', (tester) async {
      final context = await host(tester);
      await show(tester, context, [content(window)]);
      log.clear();
      await userClose(tester, window);
      expect(body(window), findsNothing);
      expect(log, closeLog(window));
      expect(await dismiss(tester, window), isFalse, reason: 'a user close unregisters');

      await show(tester, context, [content(window)]);
      log.clear();
      expect(await dismiss(tester, 'unknown'), isFalse);
      expect(await dismiss(tester, 'inline'), isFalse);
      var completed = false;
      var shownOnCompletion = false;
      final first = sdk.dismissInApp(window).whenComplete(() {
        completed = true;
        shownOnCompletion = body(window).evaluate().isNotEmpty;
      });
      final second = sdk.dismissInApp(window);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(completed, isFalse, reason: 'the closing animation is running');
      expect(body(window), findsOneWidget);
      await tester.pumpAndSettle();
      expect(await settled(tester, first), isTrue);
      expect(shownOnCompletion, isFalse);
      expect(await settled(tester, second), isFalse);
      expect(log, closeLog(window));
      expect(find.text('host'), findsOneWidget);
      expect(await dismiss(tester, window), isFalse);

      await show(tester, context, [content(window)]);
      expect(body(window), findsOneWidget, reason: 'the slot is free');
      expect(await dismiss(tester, window), isTrue);
      await finish(tester);
    });

    testWidgets('$window dismissal completes when its navigator is disposed', (tester) async {
      var context = await host(tester);
      await show(tester, context, [content(window)]);
      log.clear();
      final dismissed = sdk.dismissInApp(window);
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(await settled(tester, dismissed), isTrue);
      expect(log, closeLog(window));

      context = await host(tester);
      await show(tester, context, [content(window)]);
      await tester.pumpWidget(const SizedBox());
      expect(await dismiss(tester, window), isFalse);
      await finish(tester);
    });

    testWidgets('$window dismissal completes while a page covers its navigator', (tester) async {
      final root = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: root,
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('host')),
            ),
          ),
        ),
      );
      final context = tester.element(find.text('host'));
      if (window.startsWith('snackbar')) {
        // A step snackbar uses the root overlay; the first one uses this screen's.
        final campaign = campaignOf([content(window)]);
        final snackbar = campaign.payload.single.contents.single;
        SnackBarContent.show(
          context: context,
          snackBarContent: SnackBarContent.getSnackBar(
            template: snackbar.templateSystemName!,
            content: snackbar,
            campaign: campaign,
          ),
          durationSeconds: 30,
        );
        await tester.pumpAndSettle();
      } else {
        await show(tester, context, [content(window)]);
      }
      log.clear();
      root.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Text('page')),
      );
      await tester.pumpAndSettle();
      expect(await dismiss(tester, window), isTrue);
      expect(log, closeLog(window));
      expect(find.text('page'), findsOneWidget);
      root.currentState!.pop();
      await tester.pumpAndSettle();
      expect(body(window), findsNothing);
      expect(find.text('host'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('$window dismissed from its close callback is closed once', (tester) async {
      final context = await host(tester);
      await show(tester, context, [content(window)]);
      log.clear();
      final nested = <Future<bool>>[];
      sdk.gravityEventCallback = (event) {
        if (event is! ContentCloseEvent) return;
        log.add('close');
        nested.add(sdk.dismissInApp(window));
      };
      expect(await dismiss(tester, window), isTrue);
      expect(await Future.wait(nested), [false]);
      expect(log, closeLog(window));
      expect(find.text('host'), findsOneWidget);
      await finish(tester);
    });
  }

  for (final window in _routes) {
    for (final above in ['page', 'dialog']) {
      testWidgets('$window is removed under an app $above', (tester) async {
        final context = await host(tester);
        final navigator = Navigator.of(context);
        await show(tester, context, [content(window)]);
        log.clear();
        if (above == 'page') {
          navigator.push(
            MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('above'))),
          );
        } else {
          showDialog<void>(context: context, builder: (_) => const AlertDialog(title: Text('above')));
        }
        await tester.pumpAndSettle();
        expect(await dismiss(tester, window), isTrue);
        expect(log, closeLog(window));
        expect(find.text('above'), findsOneWidget);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(body(window), findsNothing);
        expect(find.text('host'), findsOneWidget);
        await finish(tester);
      });
    }

    testWidgets('$window removed by the host during closing completes', (tester) async {
      final context = await host(tester);
      final navigator = Navigator.of(context);
      await show(tester, context, [content(window)]);
      log.clear();
      final dismissed = sdk.dismissInApp(window);
      await tester.pump(const Duration(milliseconds: 50));
      navigator.pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('next'))),
        (_) => false,
      );
      await tester.pumpAndSettle();
      expect(await settled(tester, dismissed), isTrue);
      expect(log, closeLog(window));
      expect(find.text('next'), findsOneWidget);

      await show(tester, tester.element(find.text('next')), [content(window)]);
      navigator.popUntil((route) => route.isFirst);
      await tester.pumpAndSettle();
      expect(await dismiss(tester, window), isFalse);
      await finish(tester);
    });

    testWidgets('$window reopened while closing keeps its own registration', (tester) async {
      final context = await host(tester);
      await show(tester, context, [content(window)]);
      final old = sdk.dismissInApp(window);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await show(tester, context, [content(window)]);
      expect(await settled(tester, old), isTrue);
      expect(body(window), findsOneWidget);
      expect(await dismiss(tester, window), isTrue);
      expect(body(window), findsNothing);
      expect(find.text('host'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('a control tapped while $window closes tracks nothing more', (tester) async {
      final context = await host(tester);
      await show(tester, context, [content(window)]);
      log.clear();
      final dismissed = sdk.dismissInApp(window);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.close), warnIfMissed: false);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(await settled(tester, dismissed), isTrue);
      expect(log, closeLog(window));
      expect(find.text('host'), findsOneWidget);

      await show(tester, context, [content(window)]);
      log.clear();
      await tester.tap(find.byIcon(Icons.close));
      expect(await dismiss(tester, window), isFalse);
      expect(log, closeLog(window));
      await finish(tester);
    });

    for (final next in _windows) {
      testWidgets('$window to $next step moves the dismissal to the new step', (tester) async {
        final context = await host(tester);
        await show(tester, context, [
          content(
            window,
            id: 'old',
            elements: [
              button('Next', {'action': 'open_step', 'step': 2}),
            ],
          ),
          content(next, id: 'new', step: 2),
        ]);
        log.clear();
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        expect(log, isEmpty, reason: 'a step is not a close');
        expect(await dismiss(tester, 'old'), isFalse);
        expect(body('new'), findsOneWidget);
        expect(await dismiss(tester, 'new'), isTrue);
        expect(body('new'), findsNothing);
        expect(log, closeLog('new'));
        expect(find.text('host'), findsOneWidget);
        await finish(tester);
      });
    }

    testWidgets('$window with a form closes once after an accepted submit', (tester) async {
      final context = await host(tester);
      final form = content(
        window,
        elements: [
          {'type': 'text-input', 'attributeName': 'answer', 'style': <String, dynamic>{}},
          button('Send', {
            'action': 'submit_form',
            'event': {'type': 'test', 'name': 'sent'},
            'default': {
              'do': [
                {'effect': 'none'},
              ],
            },
          }),
        ],
      );
      for (final submit in [false, true]) {
        await show(tester, context, [form]);
        await tester.enterText(find.byType(TextField), 'draft');
        if (submit) await tester.tap(find.text('Send'));
        await tester.pumpAndSettle();
        log.clear();
        expect(await dismiss(tester, window), isTrue);
        expect(body(window), findsNothing);
        expect(log, closeLog(window));
      }
      await finish(tester);
    });

    testWidgets('$window dismissed before its first paint tracks nothing', (tester) async {
      final context = await host(tester);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await show(tester, context, [content(window)]);
      log.clear();
      expect(await dismiss(tester, window), isTrue);
      expect(log, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await show(tester, context, [content(window)]);
      expect(body(window), findsOneWidget);
      await finish(tester);
    });
  }

  testWidgets('full screen dismissal completes during a held back swipe', (tester) async {
    final context = await host(tester, platform: TargetPlatform.iOS);
    await show(tester, context, [content('full_screen')]);
    log.clear();
    final swipe = await tester.startGesture(const Offset(5, 300));
    await swipe.moveBy(const Offset(100, 0));
    await tester.pump();
    await swipe.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(Navigator.of(context).userGestureInProgress, isTrue);
    final dismissed = sdk.dismissInApp('full_screen');
    await tester.pump();
    await swipe.moveBy(const Offset(20, 0));
    await swipe.up();
    await tester.pumpAndSettle();
    expect(await settled(tester, dismissed), isTrue);
    expect(body('full_screen'), findsNothing);
    expect(Navigator.of(context).userGestureInProgress, isFalse);
    expect(log, closeLog('full_screen'));
    await finish(tester);
  });

  testWidgets('a snackbar and a modal are dismissed independently', (tester) async {
    final context = await host(tester);
    await show(tester, context, [content('snackbar-1')]);
    await show(tester, context, [content('modal')]);
    log.clear();
    expect(await dismiss(tester, 'snackbar-1'), isTrue);
    expect(body('modal'), findsOneWidget);
    expect(await dismiss(tester, 'modal'), isTrue);
    expect(log, [...closeLog('snackbar-1'), ...closeLog('modal')]);
    await finish(tester);
  });

  testWidgets('a snackbar that timed out is not dismissed again', (tester) async {
    final context = await host(tester);
    await show(tester, context, [content('snackbar-1')]);
    log.clear();
    await tester.pump(const Duration(seconds: 30));
    expect(await dismiss(tester, 'snackbar-1'), isFalse);
    expect(log, closeLog('snackbar-1'));
    await finish(tester);
  });

  testWidgets('inline content is never dismissed', (tester) async {
    final campaign = campaignOf([content('inline', step: null)]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InlineContent(content: campaign.payload.single.contents.single, campaign: campaign),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(await dismiss(tester, 'inline'), isFalse);
    expect(body('inline'), findsOneWidget);
    await finish(tester);
  });
}
