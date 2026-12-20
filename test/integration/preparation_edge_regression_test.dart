import 'dart:async';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

void main() {
  setUpHarness();
  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    test(
      'visible $method releases preparation hold after normal protection',
      () {
        var now = DateTime(2026);
        final gate = InAppPresentationGate(now: () => now);
        final request = gate.beginRequest('screen', 1);
        final held = gate.reserve('scope', method, request)!;
        gate.hold(held);
        gate.visible(held);
        now = now.add(const Duration(minutes: 2));
        expect(
          gate.reserve('scope', method, gate.beginRequest('screen', 1)),
          isNotNull,
        );
      },
    );
  }
  testWidgets('busy isolate cannot accept expired handler result', (t) async {
    talker.cleanHistory();
    contents['A'] = [c('A')];
    contents['B'] = [c('B')];
    campaigns = [
      {'campaignId': 'A', 'priority': 2},
      {'campaignId': 'B', 'priority': 1},
    ];
    await t.runAsync(
      () => initSdk(timeout: const Duration(milliseconds: 5), (x, _) async {
        if (x.contentId == 'A') {
          final watch = Stopwatch()..start();
          while (watch.elapsedMilliseconds < 25) {}
        }
        return x;
      }),
    );
    late BuildContext context;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (x) {
            context = x;
            return const Text('host');
          },
        ),
      ),
    );
    await t.runAsync(
      () => sdk.trackView(context: context, pageContext: page('/')),
    );
    await t.pumpAndSettle();
    expect(
      talker.history.where(
        (e) =>
            e.message?.contains('In-app preparation refused candidate A') ??
            false,
      ),
      hasLength(1),
    );
    expect(chosen, ['A', 'B']);
    expect(find.text('B'), findsOneWidget);
    await clean(t);
  });
  for (final mode in ['snackbar', 'tooltip']) {
    testWidgets('renderer rejects prepared $mode and selection continues', (
      t,
    ) async {
      if (mode == 'tooltip') selectors['A'] = 'tip';
      contents['A'] = [c('A')];
      contents['B'] = [c('B')];
      campaigns = [
        {'campaignId': 'A', 'priority': 2},
        {'campaignId': 'B', 'priority': 1},
      ];
      await t.runAsync(
        () => initSdk((x, _) async {
          if (x.contentId != 'A') return x;
          final json = c(
            'bad',
            method: mode,
            elements: [
              {'type': 'text-input', 'attributeName': 'answer'},
            ],
          );
          if (mode == 'snackbar') (json['variables'] as Map).remove('frameUI');
          return CampaignContent.fromJson(json);
        }),
      );
      late BuildContext context;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (x) {
              context = x;
              return Scaffold(
                body: GravityAnchor(
                  selector: 'tip',
                  builder: (_, ready) => const SizedBox(width: 40, height: 40),
                ),
              );
            },
          ),
        ),
      );
      await t.runAsync(
        () => sdk.trackView(context: context, pageContext: page('/')),
      );
      await t.pumpAndSettle();
      expect(chosen, ['A', 'B']);
      expect(find.text('B'), findsOneWidget);
      await clean(t);
    });
  }
  testWidgets('whole navigator chain remains current before prepared step', (
    t,
  ) async {
    final root = GlobalKey<NavigatorState>();
    late BuildContext inner;
    final slow = Completer<CampaignContent?>();
    final campaign = campaignOf([
      c('root', method: 'inline'),
      c('first', method: 'bottom_sheet', step: 1),
      c('second', step: 2),
    ]);
    final cs = campaign.payload.first.contents;
    await t.runAsync(
      () => initSdk(
        (x, _) => x.contentId == 'second' ? slow.future : Future.value(x),
      ),
    );
    await t.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (x) {
              inner = x;
              return const Text('host');
            },
          ),
        ),
      ),
    );
    sdk.openStep(
      context: inner,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: cs[0],
      campaign: campaign,
    );
    await t.pumpAndSettle();
    sdk.openStep(
      context: t.element(find.text('first')),
      onClick: OnClick(action: Action.openStep, step: 2),
      currentContent: cs[1],
      campaign: campaign,
    );
    await t.pump();
    root.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Text('new-page')),
    );
    await t.pumpAndSettle();
    slow.complete(cs[2]);
    await t.pumpAndSettle();
    expect(find.text('second'), findsNothing);
    expect(find.text('new-page'), findsOneWidget);
    await clean(t);
  });
  testWidgets('snackbar closing animation never opens prepared step', (
    t,
  ) async {
    final slow = Completer<CampaignContent?>();
    final campaign = campaignOf([
      c('root', method: 'inline'),
      c('first', method: 'snackbar', step: 1),
      c('second', method: 'snackbar', step: 2),
    ]);
    final cs = campaign.payload.first.contents;
    await t.runAsync(
      () => initSdk(
        (x, _) => x.contentId == 'second' ? slow.future : Future.value(x),
      ),
    );
    late BuildContext context;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (x) {
              context = x;
              return const Text('host');
            },
          ),
        ),
      ),
    );
    sdk.openStep(
      context: context,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: cs[0],
      campaign: campaign,
    );
    await t.pumpAndSettle();
    await settle(t, 100);
    final opening = ModalImpressionScope.maybeOf(
      t.element(find.text('first')),
    )!;
    opening.appeared();
    expect(opening.fired, isTrue);
    sdk.openStep(
      context: t.element(find.text('first')),
      onClick: OnClick(action: Action.openStep, step: 2),
      currentContent: cs[1],
      campaign: campaign,
    );
    await t.pump();
    unawaited(sdk.dismissInApp('first'));
    await t.pump(const Duration(milliseconds: 30));
    slow.complete(cs[2]);
    await t.pumpAndSettle();
    expect(find.text('second'), findsNothing);
    await clean(t);
  });
  testWidgets('first form on prepared later step protects draft', (t) async {
    final replacement = CampaignContent.fromJson(
      c(
        'second',
        step: 2,
        elements: [
          {'type': 'text-input', 'attributeName': 'answer'},
          {
            'type': 'button',
            'text': 'unknown',
            'style': {'fontSize': 16},
            'onClick': {'action': 'future', 'closeOnClick': true},
          },
        ],
      ),
    );
    final campaign = campaignOf([
      c('root', method: 'inline'),
      c('first', step: 1),
      c('second', step: 2),
    ]);
    final cs = campaign.payload.first.contents;
    await t.runAsync(
      () => initSdk((x, _) async => x.contentId == 'second' ? replacement : x),
    );
    late BuildContext context;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (x) {
              context = x;
              return const Text('host');
            },
          ),
        ),
      ),
    );
    sdk.openStep(
      context: context,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: cs[0],
      campaign: campaign,
    );
    await t.pumpAndSettle();
    sdk.openStep(
      context: t.element(find.text('first')),
      onClick: OnClick(action: Action.openStep, step: 2),
      currentContent: cs[1],
      campaign: campaign,
      session: t.widget<ModalContent>(find.byType(ModalContent)).session,
    );
    await t.pumpAndSettle();
    final modal = t.widget<ModalContent>(find.byType(ModalContent));
    expect(modal.session!.protectsUnknownAction, isTrue);
    await t.enterText(find.byType(TextField), 'draft');
    await t.tap(find.text('unknown'));
    await t.pumpAndSettle();
    expect(find.byType(ModalContent), findsOneWidget);
    await clean(t);
  });
  testWidgets('plain anchor refusal is not retried when presentation also locks', (t) async {
    contents['tip'] = [c('tip', method: 'tooltip')];
    await t.runAsync(() => initSdk((content, campaign) async { sdk.lockPresentation(); return null; }));
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: GravityAnchor(selector: 'tip', builder: (_, ready) {
      WidgetsBinding.instance.addPostFrameCallback((_) => ready());
      return const SizedBox(width: 40, height: 40);
    })))));
    await settle(t, 150);expect(chosen, ['tip']);
    sdk.unlockPresentation();await settle(t, 200);
    expect(chosen, ['tip']);await clean(t);
  });

}
