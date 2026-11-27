import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/template_system_name.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

Campaign _campaign() => Campaign.fromJson({
  'payload': [
    {
      'campaignId': 'snackbar-step-overlay',
      'experienceId': 'e',
      'variationId': 'v',
      'decisionId': 'd',
      'contents': [
        {
          'contentId': 'modal',
          'deliveryMethod': 'modal',
          'contentType': 'native',
          'variables': {
            'frameUI': {
              'container': {
                'style': {'backgroundColor': '#ffffffff'},
              },
            },
            'elements': [
              {
                'type': 'button',
                'text': 'Next step',
                'style': {
                  'textStyle': {'fontSize': 16},
                },
                'onClick': {'action': 'open_step', 'step': 2},
              },
            ],
          },
        },
        {
          'contentId': 'snackbar',
          'step': 2,
          'deliveryMethod': 'snackbar',
          'contentType': 'native',
          'templateSystemName': 'snackbar-1',
          'variables': {
            'frameUI': {
              'container': {
                'style': {'backgroundColor': '#ffffffff'},
              },
            },
            'elements': [
              {
                'type': 'text',
                'text': 'Snackbar step',
                'style': {'fontSize': 20},
              },
            ],
          },
        },
      ],
    },
  ],
});

SnackBarContent _snackBar() {
  final campaign = _campaign();
  return SnackBarContent.getSnackBar(
    template: TemplateSystemName.snackbar1,
    content: campaign.payload.single.contents.last,
    campaign: campaign,
  );
}

Future<void> _paintSnackbar(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  final reports = <Map<String, dynamic>>[];
  final events = <TrackingEvent>[];
  final originalInterval = VisibilityDetectorController.instance.updateInterval;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SessionManager.instance.restoreUserId('snackbar-overlay-test');
    LoggerManager.instance.configure(LogLevel.none);
  });

  setUp(() {
    reports.clear();
    events.clear();
    ErrorReporter.disableNetworkForTests = true;
    ErrorReporter.sendOverride = reports.add;
    GravitySDK.instance.gravityEventCallback = events.add;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });

  tearDown(() {
    ErrorReporter.sendOverride = null;
    GravitySDK.instance.gravityEventCallback = null;
    VisibilityDetectorController.instance.updateInterval = originalInterval;
  });

  testWidgets('snackbarStepAfterOpenStepIsShownInPlainMaterialApp', (
    tester,
  ) async {
    final campaign = _campaign();
    var visibleOpenings = 0;
    final opening = ModalImpression(
      onVisible: () async => visibleOpenings++,
    );
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold();
          },
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    showDialog<void>(
      context: host,
      builder: (_) => ModalContent(
        content: campaign.payload.single.contents.first,
        campaign: campaign,
        impression: opening,
      ),
    );
    await tester.pumpAndSettle();
    expect(visibleOpenings, 1);

    await tester.tap(find.text('Next step'));
    await tester.pumpAndSettle();

    expect(find.byType(ModalContent), findsNothing);
    expect(reports, isEmpty);
    expect(find.byType(GravityElementsColumn), findsOneWidget);
    expect(find.text('Snackbar step'), findsOneWidget);
    expect(
      events.whereType<ContentImpressionEvent>().where(
        (event) => event.content.contentId == 'snackbar',
      ),
      hasLength(1),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(visibleOpenings, 1, reason: 'open_step reuses the modal opening');
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Snackbar step'), findsNothing);
    expect(events.whereType<ContentCloseEvent>(), hasLength(1));
    expect(visibleOpenings, 1);
    expect(reports, isEmpty);
  });

  testWidgets('showWithNavigatorContextUsesNavigatorOverlay', (tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    final navigator = navigatorKey.currentState!;
    SnackBarContent.show(
      context: navigator.context,
      snackBarContent: _snackBar(),
      durationSeconds: 4,
      impression: ModalImpression(onVisible: () async {}),
    );
    await _paintSnackbar(tester);

    expect(reports, isEmpty);
    expect(find.text('Snackbar step'), findsOneWidget);
    expect(
      Overlay.of(tester.element(find.text('Snackbar step'))),
      same(navigator.overlay),
    );
    expect(SnackBarContent.isShowing, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('showWithoutOverlayOrNavigatorClosesImpressionAndReportsOnce', (
    tester,
  ) async {
    var releases = 0;
    var visible = 0;
    final opening = ModalImpression(
      onVisible: () async => visible++,
      onUnshownClose: () => releases++,
    );
    late BuildContext host;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) {
            host = context;
            return const SizedBox();
          },
        ),
      ),
    );
    SnackBarContent.show(
      context: host,
      snackBarContent: _snackBar(),
      durationSeconds: 4,
      impression: opening,
    );
    await _paintSnackbar(tester);

    expect(tester.takeException(), isNull);
    expect(opening.closedBeforeAppearance, isTrue);
    expect(releases, 1);
    expect(visible, 0);
    expect(SnackBarContent.isShowing, isFalse);
    expect(reports, hasLength(1));
    expect(reports.single['level'], 'error');
    expect(reports.single['tags'], {
      'category': 'ui',
      'section': 'SnackBarContent.show',
    });
    await tester.pump(const Duration(seconds: 5));
    expect(releases, 1);
    expect(reports, hasLength(1));
  });

  testWidgets('nestedNavigatorUsesNearestOverlay', (tester) async {
    final rootKey = GlobalKey<NavigatorState>();
    final nestedKey = GlobalKey<NavigatorState>();
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootKey,
        home: Navigator(
          key: nestedKey,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (context) {
              host = context;
              return const Scaffold();
            },
          ),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    SnackBarContent.show(
      context: host,
      snackBarContent: _snackBar(),
      durationSeconds: 4,
      impression: ModalImpression(onVisible: () async {}),
    );
    await _paintSnackbar(tester);

    expect(find.text('Snackbar step'), findsOneWidget);
    final overlay = Overlay.of(tester.element(find.text('Snackbar step')));
    expect(overlay, same(nestedKey.currentState!.overlay));
    expect(overlay, isNot(same(rootKey.currentState!.overlay)));
    expect(reports, isEmpty);
  });

  testWidgets('nestedNavigatorContextPreservesExistingAncestorOverlay', (
    tester,
  ) async {
    final rootKey = GlobalKey<NavigatorState>();
    final nestedKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootKey,
        home: Navigator(
          key: nestedKey,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(),
          ),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    SnackBarContent.show(
      context: nestedKey.currentContext!,
      snackBarContent: _snackBar(),
      durationSeconds: 4,
      impression: ModalImpression(onVisible: () async {}),
    );
    await _paintSnackbar(tester);

    expect(find.text('Snackbar step'), findsOneWidget);
    expect(
      Overlay.of(tester.element(find.text('Snackbar step'))),
      same(rootKey.currentState!.overlay),
      reason: 'an existing ancestor Overlay still takes precedence',
    );
    expect(reports, isEmpty);
  });

  testWidgets('navigatorContextPositionsSnackbarBelowCurrentAppBar', (
    tester,
  ) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: Scaffold(
          appBar: AppBar(toolbarHeight: 80, title: const Text('Current route')),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    SnackBarContent.show(
      context: navigatorKey.currentContext!,
      snackBarContent: _snackBar(),
      durationSeconds: 4,
      impression: ModalImpression(onVisible: () async {}),
    );
    await _paintSnackbar(tester);

    expect(find.text('Snackbar step'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Snackbar step')).dy,
      tester.getBottomLeft(find.byType(AppBar)).dy + 8,
    );
    expect(reports, isEmpty);
  });
}
