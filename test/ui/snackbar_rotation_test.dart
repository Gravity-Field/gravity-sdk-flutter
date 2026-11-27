import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:visibility_detector/visibility_detector.dart';

const _message = 'Rotation notification';

class _TestSnackBar extends SnackBarContent {
  int builds = 0;

  @override
  Widget buildContent(BuildContext context, {VoidCallback? onDismiss}) {
    builds++;
    return SizedBox(
      height: 80,
      child: TextButton(onPressed: onDismiss, child: const Text(_message)),
    );
  }
}

class _PlainSnackBar extends SnackBarContent {
  @override
  Widget buildContent(BuildContext context, {VoidCallback? onDismiss}) =>
      const SizedBox(height: 80, child: Text(_message));
}

Positioned _placement(WidgetTester tester) => tester.widget<Positioned>(
  find
      .ancestor(of: find.text(_message), matching: find.byType(Positioned))
      .first,
);

Future<void> _show(
  WidgetTester tester,
  BuildContext origin,
  SnackBarContent snackbar,
) async {
  SnackBarContent.show(
    context: origin,
    snackBarContent: snackbar,
    durationSeconds: 60,
  );
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  final originalInterval = VisibilityDetectorController.instance.updateInterval;
  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });
  tearDown(() {
    VisibilityDetectorController.instance.updateInterval = originalInterval;
  });

  void portrait(WidgetTester tester) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.reset);
  }

  for (final ancestor in [true, false]) {
    testWidgets('topOffsetFollowsRotation (ancestor=$ancestor)', (
      tester,
    ) async {
      portrait(tester);
      late BuildContext origin;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              if (!ancestor) origin = context;
              return Scaffold(
                appBar: AppBar(title: const Text('App bar')),
                body: Builder(
                  builder: (context) {
                    if (ancestor) origin = context;
                    return const SizedBox();
                  },
                ),
              );
            },
          ),
        ),
      );
      await _show(tester, origin, _TestSnackBar());
      expect(_placement(tester).top, 111); // 47 status + 56 bar + 8 gap.

      tester.view.physicalSize = const Size(874, 402);
      tester.view.padding = const FakeViewPadding(bottom: 21);
      await tester.pumpAndSettle();
      expect(_placement(tester).top, 64); // 56 bar + 8 gap.

      tester.view.physicalSize = const Size(402, 874);
      tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
      await tester.pumpAndSettle();
      expect(_placement(tester).top, 111);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('unmountedOriginContextFallsBackToOverlayPadding', (
    tester,
  ) async {
    portrait(tester);
    final showOrigin = ValueNotifier(true);
    addTearDown(showOrigin.dispose);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('App bar')),
          body: ValueListenableBuilder<bool>(
            valueListenable: showOrigin,
            builder: (_, visible, child) => visible
                ? Builder(
                    builder: (context) {
                      origin = context;
                      return const SizedBox();
                    },
                  )
                : const SizedBox(),
          ),
        ),
      ),
    );
    await _show(tester, origin, _TestSnackBar());
    expect(_placement(tester).top, 111);
    showOrigin.value = false;
    await tester.pump();
    expect(origin.mounted, isFalse);

    tester.view.physicalSize = const Size(874, 402);
    tester.view.padding = const FakeViewPadding(top: 12);
    await tester.pumpAndSettle();
    expect(_placement(tester).top, 20); // Overlay safe top + 8 gap.
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('customOverlayWithoutMediaQueryUsesZeroSafePadding', (
    tester,
  ) async {
    portrait(tester);
    final showOrigin = ValueNotifier(true);
    addTearDown(showOrigin.dispose);
    late BuildContext origin;
    await tester.pumpWidget(
      RawView(
        view: tester.view,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Theme(
            data: ThemeData(),
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => ValueListenableBuilder<bool>(
                    valueListenable: showOrigin,
                    builder: (_, visible, _) => visible
                        ? MediaQuery(
                            data: const MediaQueryData(
                              padding: EdgeInsets.only(top: 47),
                            ),
                            child: Builder(
                              builder: (context) {
                                origin = context;
                                return const SizedBox();
                              },
                            ),
                          )
                        : const SizedBox(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      wrapWithView: false,
    );
    await _show(tester, origin, _PlainSnackBar());
    expect(tester.takeException(), isNull);
    expect(_placement(tester).top, 55);
    expect(_placement(tester).left, 16);
    expect(_placement(tester).right, 16);

    showOrigin.value = false;
    await tester.pump();
    expect(origin.mounted, isFalse);
    tester.binding.handleMetricsChanged();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(_placement(tester).top, 8);
    await tester.pumpWidget(const SizedBox());
  });

  // Preservation guard: keyboard positioning also passes on origin/main.
  testWidgets('keyboardInsetsDoNotMoveSnackbar', (tester) async {
    portrait(tester);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            origin = context;
            return const Scaffold();
          },
        ),
      ),
    );
    final snackbar = _TestSnackBar();
    await _show(tester, origin, snackbar);
    final builds = snackbar.builds;
    expect(_placement(tester).top, 55);
    for (final bottom in [80.0, 160.0, 240.0, 320.0, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: bottom);
      await tester.pumpAndSettle();
      expect(_placement(tester).top, 55);
      expect(snackbar.builds, builds);
    }
    await tester.pumpWidget(const SizedBox());
  });

  // Preservation guard: dismissal/disposal also passes on origin/main.
  testWidgets('noSetStateAfterDispose', (tester) async {
    portrait(tester);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            origin = context;
            return const Scaffold();
          },
        ),
      ),
    );
    await _show(tester, origin, _TestSnackBar());
    await tester.tap(find.text(_message));
    tester.view.physicalSize = const Size(874, 402);
    tester.view.padding = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(find.text(_message), findsNothing);
    tester.binding.handleMetricsChanged();
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Also remove the entire overlay with a metrics callback still pending.
    await _show(tester, origin, _TestSnackBar());
    tester.binding.handleMetricsChanged();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('sideMarginsStayInsideSafeArea', (tester) async {
    portrait(tester);
    final padding = ValueNotifier(const EdgeInsets.only(top: 47));
    addTearDown(padding.dispose);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        // Override MediaQuery above the Navigator's Overlay, as a host can.
        builder: (context, child) => ValueListenableBuilder<EdgeInsets>(
          valueListenable: padding,
          builder: (_, insets, _) => MediaQuery(
            data: MediaQuery.of(context).copyWith(padding: insets),
            child: child!,
          ),
        ),
        home: Builder(
          builder: (context) {
            origin = context;
            return const Scaffold();
          },
        ),
      ),
    );
    await _show(tester, origin, _TestSnackBar());
    expect(_placement(tester).left, 16);
    expect(_placement(tester).right, 16);

    padding.value = const EdgeInsets.only(left: 59, right: 59);
    await tester.pumpAndSettle();
    expect(_placement(tester).left, 75);
    expect(_placement(tester).right, 75);

    padding.value = const EdgeInsets.only(left: 59);
    await tester.pumpAndSettle();
    expect(_placement(tester).left, 75);
    expect(_placement(tester).right, 16);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('portraitWithoutSideInsetsKeepsSixteen', (tester) async {
    portrait(tester);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            origin = context;
            return const Scaffold();
          },
        ),
      ),
    );
    await _show(tester, origin, _TestSnackBar());
    expect(_placement(tester).left, 16);
    expect(_placement(tester).right, 16);
    tester.view.physicalSize = const Size(874, 402);
    tester.view.padding = const FakeViewPadding(left: 59, right: 59);
    await tester.pumpAndSettle();
    expect(_placement(tester).left, 75);
    tester.view.physicalSize = const Size(402, 874);
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    await tester.pumpAndSettle();
    expect(_placement(tester).left, 16);
    expect(_placement(tester).right, 16);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('freshShowInLandscapeUsesCurrentMetrics', (tester) async {
    portrait(tester);
    tester.view.physicalSize = const Size(874, 402);
    tester.view.padding = const FakeViewPadding(
      left: 59,
      right: 59,
      bottom: 21,
    );
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            origin = context;
            return Scaffold(appBar: AppBar(title: const Text('App bar')));
          },
        ),
      ),
    );
    SnackBarContent.show(
      context: origin,
      snackBarContent: _TestSnackBar(),
      durationSeconds: 60,
    );
    await tester.pump();
    await tester.pump();
    expect(_placement(tester).top, 64);
    expect(_placement(tester).left, 75);
    expect(_placement(tester).right, 75);
    await tester.pumpWidget(const SizedBox());
  });

  for (final fromNavigator in [true, false]) {
    testWidgets(
      'shellWithoutAppBarFindsInnerPageAppBar (fromNavigator=$fromNavigator)',
      (tester) async {
        portrait(tester);
        tester.view.physicalSize = const Size(874, 402);
        tester.view.padding = const FakeViewPadding(left: 59, right: 59);
        late BuildContext navigatorContext;
        late BuildContext innerPageContext;
        const appBarKey = ValueKey('inner page app bar');
        await tester.pumpWidget(
          MaterialApp(
            // An ancestor Overlay lets this branch test a Navigator's own
            // context independently of the separate F-OS lookup fix.
            home: Navigator(
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (context) {
                  navigatorContext = Navigator.of(context).context;
                  return Scaffold(
                    body: Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          appBar: AppBar(
                            key: appBarKey,
                            toolbarHeight: 56,
                            title: const Text('Inner page'),
                          ),
                          body: Builder(
                            builder: (context) {
                              innerPageContext = context;
                              return const SizedBox();
                            },
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await _show(
          tester,
          fromNavigator ? navigatorContext : innerPageContext,
          _TestSnackBar(),
        );
        expect(tester.getRect(find.byKey(appBarKey)).bottom, 56);
        expect(_placement(tester).top, 64);

        tester.view.physicalSize = const Size(402, 874);
        tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
        await tester.pumpAndSettle();
        expect(tester.getRect(find.byKey(appBarKey)).bottom, 103);
        expect(_placement(tester).top, 111);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final duringTransition in [false, true]) {
    testWidgets(
      'navigatorContextUsesOnlyTheCurrentRouteAppBar (transition=$duringTransition)',
      (tester) async {
        portrait(tester);
        final navigator = GlobalKey<NavigatorState>();
        late BuildContext currentRouteContext;
        await tester.pumpWidget(
          MaterialApp(
            // The nested Navigator has an ancestor Overlay on this branch too;
            // the root Navigator fallback is implemented separately in F-OS.
            home: Navigator(
              key: navigator,
              onGenerateRoute: (settings) => MaterialPageRoute<void>(
                settings: settings,
                builder: (context) {
                  if (settings.name == '/current') {
                    currentRouteContext = context;
                  }
                  return Scaffold(
                    appBar: AppBar(
                      toolbarHeight: settings.name == '/current' ? 56 : 80,
                      title: Text(
                        settings.name == '/current' ? 'Current' : 'Old',
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        navigator.currentState!.pushNamed('/current');
        if (duringTransition) {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('Old'), findsOneWidget);
        } else {
          await tester.pumpAndSettle();
          expect(find.text('Old'), findsNothing);
        }
        expect(find.text('Old', skipOffstage: false), findsOneWidget);
        await _show(
          tester,
          Navigator.of(currentRouteContext).context,
          _TestSnackBar(),
        );
        expect(
          _placement(tester).top,
          111,
        ); // Current 47 + 56 + 8, not 47 + 80 + 8.

        tester.view.physicalSize = const Size(874, 402);
        tester.view.padding = const FakeViewPadding(left: 59, right: 59);
        await tester.pumpAndSettle();
        expect(_placement(tester).top, 64);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final retainedOldRoute in [false, true]) {
    for (final shownBeforeDialog in [false, true]) {
      testWidgets(
        'onstageAppBarUnderHostDialog (shownBeforeDialog=$shownBeforeDialog, retainedOldRoute=$retainedOldRoute)',
        (tester) async {
          portrait(tester);
          final navigator = GlobalKey<NavigatorState>();
          late BuildContext page;
          await tester.pumpWidget(
            MaterialApp(
              // As in the review probe, the nested Navigator context has an
              // ancestor Overlay without requiring the independent F-OS fix.
              home: Navigator(
                key: navigator,
                onGenerateRoute: (settings) => MaterialPageRoute<void>(
                  settings: settings,
                  builder: (context) {
                    final current =
                        !retainedOldRoute || settings.name == '/page';
                    if (current) page = context;
                    return Scaffold(
                      appBar: AppBar(
                        toolbarHeight: current ? 56 : 80,
                        title: Text(current ? 'Page' : 'Retained old page'),
                      ),
                    );
                  },
                ),
              ),
            ),
          );
          if (retainedOldRoute) {
            navigator.currentState!.pushNamed('/page');
            await tester.pumpAndSettle();
            expect(find.text('Retained old page'), findsNothing);
            expect(
              find.text('Retained old page', skipOffstage: false),
              findsOneWidget,
            );
          }
          final origin = Navigator.of(page).context;
          if (shownBeforeDialog) {
            await _show(tester, origin, _TestSnackBar());
            expect(_placement(tester).top, 111);
          }
          showDialog<void>(
            context: page,
            useRootNavigator: false,
            builder: (_) => const AlertDialog(title: Text('Host dialog')),
          );
          await tester.pumpAndSettle();
          expect(find.text('Host dialog'), findsOneWidget);
          if (!shownBeforeDialog) {
            await _show(tester, origin, _TestSnackBar());
          }
          expect(_placement(tester).top, 111); // Visible page: 47 + 56 + 8.

          tester.view.physicalSize = const Size(874, 402);
          tester.view.padding = const FakeViewPadding(left: 59, right: 59);
          await tester.pumpAndSettle();
          expect(
            _placement(tester).top,
            64,
          ); // Dialog has no AppBar; page does.
          expect(find.text('Host dialog'), findsOneWidget);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
  }

  testWidgets('offstageScaffoldOutsideRouteIsIgnored', (tester) async {
    portrait(tester);
    late BuildContext origin;
    await tester.pumpWidget(
      MaterialApp(
        // Replace the Navigator so neither Scaffold belongs to a ModalRoute.
        builder: (_, _) => Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) {
                origin = context;
                return Column(
                  children: [
                    Offstage(
                      child: SizedBox(
                        height: 200,
                        child: Scaffold(
                          appBar: AppBar(toolbarHeight: 80),
                        ),
                      ),
                    ),
                    Expanded(child: Scaffold(appBar: AppBar())),
                  ],
                );
              },
            ),
          ],
        ),
        home: const SizedBox(),
      ),
    );
    expect(ModalRoute.of(origin), isNull);
    await _show(tester, origin, _TestSnackBar());
    expect(_placement(tester).top, 111);
    await tester.pumpWidget(const SizedBox());
  });
}
