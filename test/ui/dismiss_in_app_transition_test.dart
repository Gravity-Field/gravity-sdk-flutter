import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import '../support/in_app_regression_harness.dart';

void main() {
  setUpHarness();
  for (final method in ['bottom_sheet', 'full_screen', 'snackbar']) {
    testWidgets(
      '$method tab hidden right after dismissInApp: the Future completes',
      (t) async {
        final campaign = campaignOf([
          c('root', method: 'inline'),
          c('one', step: 1, method: method),
        ]);
        late BuildContext inner;
        late StateSetter set;
        var on = true;
        await t.pumpWidget(
          StatefulBuilder(
            builder: (_, s) {
              set = s;
              return TickerMode(
                enabled: on,
                child: MaterialApp(
                  home: Offstage(
                    offstage: !on,
                    child: Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (x) {
                          inner = x;
                          return const Scaffold(body: Text('tab'));
                        },
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
        sdk.openStep(
          context: inner,
          onClick: OnClick(action: Action.openStep, step: 1),
          currentContent: campaign.payload.first.contents[0],
          campaign: campaign,
        );
        await t.pumpAndSettle();
        expect(find.text('one'), findsOneWidget);
        bool? r;
        unawaited(sdk.dismissInApp('one').then((v) => r = v));
        await t.pump();
        await t.pump(const Duration(milliseconds: 50));
        set(() => on = false);
        for (var i = 0; i < 40; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        final hidden = r;
        set(() => on = true);
        await t.pumpAndSettle();
        debugPrint('N4 hidden=$hidden after return=$r');
        await clean(t);
        expect(hidden, isTrue);
      },
    );
  }

  testWidgets(
    'successful snackbar hand-over removes the old snackbar and dismiss id',
    (t) async {
      final campaign = campaignOf([
        c('root', method: 'inline'),
        c('one', method: 'snackbar', step: 1),
        c('two', step: 2),
      ]);
      final cs = campaign.payload.first.contents;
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
        context: t.element(find.text('one')),
        onClick: OnClick(action: Action.openStep, step: 2),
        currentContent: cs[1],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      bool? result;
      unawaited(sdk.dismissInApp('one').then((v) => result = v));
      await t.pumpAndSettle();
      expect(result, isFalse);
      expect(find.text('one', skipOffstage: false), findsNothing);
      expect(find.text('two'), findsOneWidget);
      await clean(t);
    },
  );
  testWidgets('renderer refusal preserves the snackbar dismissal registration', (t) async {
    final invalid = c('two', method: 'snackbar', step: 2);
    (invalid['variables'] as Map).remove('frameUI');
    final campaign = campaignOf([c('root', method: 'inline'), c('one', method: 'snackbar', step: 1), invalid]);
    final cs = campaign.payload.first.contents;
    var closes = 0;
    sdk.gravityEventCallback = (event) { if (event is ContentCloseEvent) closes++; };
    late BuildContext context;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (x) { context = x; return const Text('host'); }))));
    sdk.openStep(context: context, onClick: OnClick(action: Action.openStep, step: 1), currentContent: cs[0], campaign: campaign);
    await t.pumpAndSettle();await settle(t, 100);
    sdk.openStep(context: t.element(find.text('one')), onClick: OnClick(action: Action.openStep, step: 2, closeOnClick: false), currentContent: cs[1], campaign: campaign);
    await t.pumpAndSettle();expect(find.text('one'), findsOneWidget);expect(find.text('two'), findsNothing);
    bool? dismissed;unawaited(sdk.dismissInApp('one').then((value) => dismissed = value));await t.pumpAndSettle();
    expect(dismissed, isTrue);expect(closes, 1);expect(find.text('one'), findsNothing);await clean(t);
  });

}
