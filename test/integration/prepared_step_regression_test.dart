import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

Future<BuildContext> host(WidgetTester t) async {
  late BuildContext page;
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (x) {
            page = x;
            return const Text('host');
          },
        ),
      ),
    ),
  );
  return page;
}

void main() {
  setUpHarness();

  void openStep(BuildContext context, Campaign campaign, int step, {int from = 0}) =>
      sdk.openStep(
        context: context,
        onClick: OnClick(action: Action.openStep, step: step),
        currentContent: campaign.payload.single.contents[from],
        campaign: campaign,
      );

  for (final answer in ['null', 'error', 'timeout', 'tooltip', 'empty']) {
    for (final close in [true, false]) {
      testWidgets('a step answered with $answer obeys closeOnClick=$close', (
        t,
      ) async {
        var calls = 0;
        var pending = Completer<CampaignContent?>();
        await t.runAsync(
          () => initSdk(timeout: const Duration(milliseconds: 500), (x, _) {
            if (x.contentId != 'next') return Future.value(x);
            calls++;
            return pending.future;
          }),
        );
        void reply() {
          final previous = pending;
          pending = Completer();
          switch (answer) {
            case 'null':
              previous.complete(null);
            case 'error':
              previous.completeError('unavailable');
            case 'tooltip':
              previous.complete(
                CampaignContent.fromJson(c('next', method: 'tooltip')),
              );
            case 'empty':
              previous.complete(
                CampaignContent.fromJson(c('next', elements: [])),
              );
          }
        }

        final campaign = campaignOf([
          c('root', method: 'inline'),
          c(
            'source',
            step: 1,
            elements: [
              {
                'type': 'text',
                'text': 'go',
                'style': {'fontSize': 16},
                'onClick': {
                  'action': 'open_step',
                  'step': 2,
                  'closeOnClick': close,
                },
              },
            ],
          ),
          c('next', step: 2),
        ]);
        openStep(await host(t), campaign, 1);
        await t.pumpAndSettle();
        await t.tap(find.text('go'));
        await t.pump();
        await t.tap(find.text('go'));
        await t.pump();
        expect(calls, 1, reason: 'one step at a time');
        expect(find.text('go'), findsOneWidget);
        reply();
        await settle(t, 300);
        expect(find.text('next'), findsNothing);
        expect(find.text('go'), close ? findsNothing : findsOneWidget);
        if (!close) {
          await t.tap(find.text('go'));
          await settle(t, 300);
          expect(calls, 2, reason: 'the source stays usable');
        }
        await clean(t);
      });
    }
  }

  testWidgets('a step chosen by the user goes before a campaign in preparation', (
    t,
  ) async {
    final slow = Completer<CampaignContent?>();
    final other = Completer<CampaignContent?>();
    final calls = <String>[];
    await t.runAsync(
      () => initSdk((x, _) {
        calls.add(x.contentId);
        return switch (x.contentId) {
          'campaign' => slow.future,
          'details' => other.future,
          _ => Future.value(x),
        };
      }),
    );
    contents['campaign'] = [c('campaign')];
    campaigns = [
      {'campaignId': 'campaign', 'priority': 1, 'delayTime': 0},
    ];
    final page0 = await host(t);
    unawaited(sdk.trackView(context: page0, pageContext: page('/a')));
    await settle(t, 200);
    expect(calls, ['campaign']);
    final steps = campaignOf([
      c('root', method: 'inline'),
      c('details', step: 2),
      c('second', step: 3),
    ]);
    openStep(page0, steps, 2);
    openStep(page0, steps, 3);
    await t.pump();
    expect(calls, ['campaign', 'details'], reason: 'one step at a time');
    slow.complete(CampaignContent.fromJson(c('campaign')));
    await settle(t, 100);
    expect(find.text('campaign'), findsNothing);
    other.complete(steps.payload.single.contents[1]);
    await settle(t, 100);
    expect(find.text('details'), findsOneWidget);
    expect(find.text('campaign'), findsNothing);
    await clean(t);
  });

  for (final blocker in ['window', 'later window', 'lock', 'preparation']) {
    for (final ends in [true, false]) {
      testWidgets('a delayed campaign meets a $blocker, ends=$ends', (t) async {
        final slow = Completer<CampaignContent?>();
        await t.runAsync(
          () => initSdk(
            timeout: const Duration(minutes: 1),
            (x, _) => x.contentId == 'other' ? slow.future : Future.value(x),
          ),
        );
        final page0 = await host(t);
        final steps = campaignOf([
          c('root', method: 'inline'),
          c('welcome', step: 1),
          c('other', step: 2),
        ]);
        if (blocker == 'window') openStep(page0, steps, 1);
        if (blocker == 'lock') sdk.lockPresentation();
        if (blocker == 'preparation') openStep(page0, steps, 2);
        await settle(t, 50);
        final id = 'delayed-$blocker-$ends';
        contents[id] = [c('delayed')];
        campaigns = [
          {'campaignId': id, 'priority': 1, 'delayTime': 8000},
        ];
        final answer = chooseGate[id] = Completer<void>();
        unawaited(sdk.trackView(context: page0, pageContext: page('/d')));
        await settle(t, 100);
        expect(chosen, [id]);
        if (blocker == 'later window') openStep(page0, steps, 1);
        await settle(t, 50);
        answer.complete();
        await settle(t, 200);
        if (ends) {
          if (blocker.endsWith('window')) unawaited(sdk.dismissInApp('welcome'));
          if (blocker == 'lock') sdk.unlockPresentation();
          if (blocker == 'preparation') slow.complete(null);
        }
        await settle(t, 50);
        expect(find.text('delayed'), findsNothing);
        await t.pump(const Duration(seconds: 9));
        await settle(t, 100);
        expect(find.text('delayed'), ends ? findsOneWidget : findsNothing);
        if (!slow.isCompleted) slow.complete(null);
        await settle(t, 50);
        await clean(t);
      });
    }
  }
}
