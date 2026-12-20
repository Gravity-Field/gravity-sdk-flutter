import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

void main() {
  setUpHarness();
  final nav = GlobalKey<NavigatorState>();
  for (final h in [false, if (hasPreparation) true]) {
    final tag = h ? '[handler]' : '[none]';

    testWidgets('$tag T1 new screen while the old screen still prepares', (
      t,
    ) async {
      contents['A'] = [c('A')];
      contents['B'] = [c('B')];
      final slow = Completer<CampaignContent?>();
      if (h) {
        await t.runAsync(
          () => initSdk(
            (x, _) => x.contentId == 'A' ? slow.future : Future.value(x),
          ),
        );
      }
      late BuildContext a, b;
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: Builder(
            builder: (x) {
              a = x;
              return const Text('pa');
            },
          ),
        ),
      );
      campaigns = [
        {'campaignId': 'A', 'priority': 1, 'delayTime': h ? 0 : 5000},
      ];
      unawaited(sdk.trackView(context: a, pageContext: page('/a')));
      await settle(t, 300);
      expect(chosen, ['A']);
      nav.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => Builder(
            builder: (x) {
              b = x;
              return const Text('pb');
            },
          ),
        ),
      );
      await settle(t, 100);
      campaigns = [
        {'campaignId': 'B', 'priority': 1, 'delayTime': 0},
      ];
      unawaited(sdk.trackView(context: b, pageContext: page('/b')));
      await settle(t, 600);
      final shownB = find.text('B').evaluate().isNotEmpty;
      slow.complete(null);
      await t.pump(const Duration(seconds: 6));
      await settle(t, 100);
      await clean(t);
      expect(chosen, ['A', 'B']);
      expect(shownB, isTrue);
    });

    testWidgets('$tag T1b trackView called twice on one screen', (t) async {
      contents['A'] = [c('A')];
      if (h) {
        await t.runAsync(
          () => initSdk((x, _) async {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            return x;
          }),
        );
      }
      late BuildContext a;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (x) {
              a = x;
              return const Text('pa');
            },
          ),
        ),
      );
      campaigns = [
        {'campaignId': 'A', 'priority': 1, 'delayTime': 0},
      ];
      await t.runAsync(() async {
        final f1 = sdk.trackView(context: a, pageContext: page('/a'));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await Future.wait([
          f1,
          sdk.trackView(context: a, pageContext: page('/a')),
        ]);
      });
      await settle(t, 100);
      final shown = find.text('A').evaluate().isNotEmpty;
      await clean(t);
      expect(shown, isTrue);
    });

    testWidgets('$tag T2 two anchors on one screen', (t) async {
      contents['t1'] = [c('t1', method: 'tooltip')];
      contents['t2'] = [c('t2', method: 'tooltip')];
      final calls = <String>[];
      if (h) {
        await t.runAsync(
          () => initSdk((x, _) async {
            calls.add(x.contentId);
            return x;
          }),
        );
      }
      Widget anchor(String s) => GravityAnchor(
        selector: s,
        builder: (_, r) => const SizedBox(width: 40, height: 40),
      );
      late BuildContext a;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (x) {
                a = x;
                return Padding(
                  padding: const EdgeInsets.all(100),
                  child: Column(
                    children: [
                      anchor('t1'),
                      const SizedBox(height: 150),
                      anchor('t2'),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await t.pump();
      unawaited(sdk.fetchAnchorContent(context: a, selector: 't1'));
      await settle(t, 150);
      expect(find.text('t1'), findsOneWidget);
      unawaited(sdk.fetchAnchorContent(context: a, selector: 't2'));
      await settle(t, 150);
      unawaited(sdk.dismissInApp('t1'));
      await settle(t, 200);
      final second = find.text('t2').evaluate().isNotEmpty;
      debugPrint('$tag T2 calls=$calls');
      await clean(t);
      expect(second, isTrue);
    });

    testWidgets(
      '$tag T3 lock while an anchor answer is on its way, then unlock',
      (t) async {
        contents['t1'] = [c('t1', method: 'tooltip')];
        final slow = Completer<void>();
        if (h) {
          await t.runAsync(
            () => initSdk((x, _) async {
              await slow.future;
              return x;
            }),
          );
        } else {
          chooseGate['t1'] = slow;
        }
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: GravityAnchor(
                  selector: 't1',
                  builder: (_, r) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => r());
                    return const SizedBox(width: 40, height: 40);
                  },
                ),
              ),
            ),
          ),
        );
        await settle(t, 150);
        expect(chosen, ['t1']);
        sdk.lockPresentation();
        slow.complete();
        await settle(t, 100);
        expect(find.text('t1'), findsNothing);
        sdk.unlockPresentation();
        await settle(t, 250);
        final shown = find.text('t1').evaluate().isNotEmpty;
        debugPrint('$tag T3 chosen=$chosen');
        await clean(t);
        expect(shown, isTrue);
      },
    );

    testWidgets('$tag T11 open_step while presentation is locked', (t) async {
      final campaign = campaignOf([
        c('root', method: 'inline'),
        c('one', step: 1),
        c('two', step: 2),
      ]);
      final cs = campaign.payload.first.contents;
      if (h) await t.runAsync(() => initSdk((x, _) async => x));
      late BuildContext a;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (x) {
                a = x;
                return const Text('pa');
              },
            ),
          ),
        ),
      );
      sdk.openStep(
        context: a,
        onClick: OnClick(action: Action.openStep, step: 1),
        currentContent: cs[0],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      expect(find.text('one'), findsOneWidget);
      sdk.lockPresentation();
      sdk.openStep(
        context: t.element(find.text('one')),
        onClick: OnClick(action: Action.openStep, step: 2),
        currentContent: cs[1],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      final shown = find.text('two').evaluate().isNotEmpty;
      await clean(t);
      expect(shown, isTrue);
    });

    testWidgets('$tag T13 modal campaign while an SDK snackbar is visible', (
      t,
    ) async {
      contents['S'] = [c('S', method: 'snackbar')];
      contents['M'] = [c('M')];
      if (h) await t.runAsync(() => initSdk((x, _) async => x));
      late BuildContext a;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (x) {
                a = x;
                return const Text('pa');
              },
            ),
          ),
        ),
      );
      campaigns = [
        {'campaignId': 'S', 'priority': 1, 'delayTime': 0},
      ];
      await t.runAsync(
        () => sdk.trackView(context: a, pageContext: page('/a')),
      );
      await settle(t, 200);
      expect(find.text('S'), findsOneWidget);
      campaigns = [
        {'campaignId': 'M', 'priority': 1, 'delayTime': 0},
      ];
      await t.runAsync(
        () => sdk.triggerEvent(
          context: a,
          pageContext: page('/a'),
          events: [CustomEvent(type: 'x', name: 'x')],
        ),
      );
      await settle(t, 800);
      final shown = find.text('M').evaluate().isNotEmpty;
      await clean(t);
      expect(chosen, ['S', 'M']);
      expect(shown, isTrue);
    });

    testWidgets(
      '$tag T15 screen unmounted during /choose: next campaign is not asked',
      (t) async {
        contents['A'] = [c('A')];
        contents['B'] = [c('B')];
        if (h) await t.runAsync(() => initSdk((x, _) async => x));
        late BuildContext a;
        chooseGate['A'] = Completer();
        await t.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (x) {
                a = x;
                return const Text('pa');
              },
            ),
          ),
        );
        campaigns = [
          {'campaignId': 'A', 'priority': 2, 'delayTime': 0},
          {'campaignId': 'B', 'priority': 1, 'delayTime': 0},
        ];
        unawaited(sdk.trackView(context: a, pageContext: page('/a')));
        await settle(t, 150);
        await t.pumpWidget(const SizedBox());
        chooseGate['A']!.complete();
        await settle(t, 200);
        expect(chosen, ['A']);
      },
    );

    testWidgets(
      '$tag T17 tooltip answer comes before its anchor is on screen',
      (t) async {
        contents['T'] = [c('T', method: 'tooltip')];
        selectors['T'] = 'tip';
        if (h) await t.runAsync(() => initSdk((x, _) async => x));
        late BuildContext a;
        late StateSetter set;
        var ready = false;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (x, s) {
                  a = x;
                  set = s;
                  return Center(
                    child: ready
                        ? GravityAnchor(
                            selector: 'tip',
                            builder: (_, r) =>
                                const SizedBox(width: 40, height: 40),
                          )
                        : const Text('loading'),
                  );
                },
              ),
            ),
          ),
        );
        campaigns = [
          {'campaignId': 'T', 'priority': 1, 'delayTime': 0},
        ];
        unawaited(sdk.trackView(context: a, pageContext: page('/a')));
        await settle(t, 200);
        set(() => ready = true);
        await settle(t, 200);
        final shown = TooltipOverlay.isShowing;
        await clean(t);
        expect(shown, isTrue);
      },
    );
  }

  if (hasPreparation) {
    testWidgets('T4 a slow refusal ages the next campaign', (t) async {
      contents['A'] = [c('A')];
      contents['B'] = [c('B')];
      sdk.staleContentTimeout = const Duration(milliseconds: 400);
      await t.runAsync(
        () => initSdk(timeout: const Duration(milliseconds: 500), (x, _) async {
          if (x.contentId == 'A') {
            await Completer<void>().future;
          }
          return x;
        }),
      );
      late BuildContext a;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (x) {
              a = x;
              return const Text('pa');
            },
          ),
        ),
      );
      campaigns = [
        {'campaignId': 'A', 'priority': 2, 'delayTime': 0},
        {'campaignId': 'B', 'priority': 1, 'delayTime': 0},
      ];
      await t.runAsync(
        () => sdk.trackView(context: a, pageContext: page('/a')),
      );
      await settle(t, 100);
      final shown = find.text('B').evaluate().isNotEmpty;
      await clean(t);
      expect(chosen, ['A', 'B']);
      expect(shown, isTrue);
    });
    testWidgets(
      'T4b a handler longer than staleContentTimeout but inside its own timeout',
      (t) async {
        contents['A'] = [c('A')];
        sdk.staleContentTimeout = const Duration(milliseconds: 300);
        await t.runAsync(
          () => initSdk(timeout: const Duration(seconds: 2), (x, _) async {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            return x;
          }),
        );
        late BuildContext a;
        await t.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (x) {
                a = x;
                return const Text('pa');
              },
            ),
          ),
        );
        campaigns = [
          {'campaignId': 'A', 'priority': 2, 'delayTime': 0},
        ];
        await t.runAsync(
          () => sdk.trackView(context: a, pageContext: page('/a')),
        );
        await settle(t, 100);
        final shown = find.text('A').evaluate().isNotEmpty;
        await clean(t);
        expect(shown, isTrue);
      },
    );
    testWidgets('T5 snackbar closed by the user while its step prepares', (
      t,
    ) async {
      final campaign = campaignOf([
        c('root', method: 'inline'),
        c('one', step: 1, method: 'snackbar'),
        c('two', step: 2, method: 'snackbar'),
      ]);
      final cs = campaign.payload.first.contents;
      final slow = Completer<CampaignContent?>();
      await t.runAsync(
        () => initSdk(
          (x, _) => x.contentId == 'two' ? slow.future : Future.value(x),
        ),
      );
      late BuildContext a;
      final events = <String>[];
      sdk.gravityEventCallback = (e) {
        if (e is ContentCloseEvent) events.add('close ${e.content.contentId}');
        if (e is ContentImpressionEvent) {
          events.add('imp ${e.content.contentId}');
        }
      };
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (x) {
                a = x;
                return const Text('pa');
              },
            ),
          ),
        ),
      );
      sdk.openStep(
        context: a,
        onClick: OnClick(action: Action.openStep, step: 1),
        currentContent: cs[0],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      expect(find.text('one'), findsOneWidget);
      sdk.openStep(
        context: t.element(find.text('one')),
        onClick: OnClick(action: Action.openStep, step: 2),
        currentContent: cs[1],
        campaign: campaign,
      );
      await t.pump();
      await t.fling(find.text('one'), const Offset(0, -60), 800);
      await t.pump(const Duration(milliseconds: 100));
      slow.complete(cs[2]);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.pump(const Duration(milliseconds: 400));
      final shown = find.text('two').evaluate().isNotEmpty;
      debugPrint('T5 events=$events');
      await clean(t);
      expect(shown, isFalse);
    });
  }
}
