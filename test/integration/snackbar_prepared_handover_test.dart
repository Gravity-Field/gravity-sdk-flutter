import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import '../support/snackbar_handover_cases.dart';
import '../support/preparation_regression_init.dart';
import '../support/in_app_regression_harness.dart';

void main() {
  snackbarHandoverCases(
    label: 'with handler',
    configure: (t) => t.runAsync(() => initSdk((content, _) async => content)),
  );
  for (final how in ['dismiss', 'swipe', 'timeout']) {
    testWidgets(
      'source $how while preparing finishes once and prevents hand-over',
      (t) async {
        final pending = Completer<CampaignContent?>.sync();
        final campaign = campaignOf([
          c('root', method: 'inline'),
          c('source', method: 'snackbar', step: 1, duration: 1),
          c('target', step: 2),
        ]);
        final cs = campaign.payload.single.contents;
        await t.runAsync(
          () => initSdk(
            (content, _) => content.contentId == 'target'
                ? pending.future
                : Future.value(content),
          ),
        );
        final closed = <String>[];
        sdk.gravityEventCallback = (event) {
          if (event is ContentCloseEvent) closed.add(event.content.contentId);
        };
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
          context: t.element(find.text('source')),
          onClick: OnClick(action: Action.openStep, step: 2),
          currentContent: cs[1],
          campaign: campaign,
        );
        await t.pump();
        bool? result;
        if (how == 'dismiss') {
          unawaited(sdk.dismissInApp('source').then((v) => result = v));
        }
        if (how == 'swipe') {
          await t.fling(find.text('source'), const Offset(0, -60), 800);
        }
        await t.pump(
          how == 'timeout'
              ? const Duration(seconds: 2)
              : const Duration(milliseconds: 30),
        );
        pending.complete(cs[2]);
        await t.pumpAndSettle();
        expect(find.text('target'), findsNothing);
        expect(closed, ['source']);
        if (how == 'dismiss') expect(result, isTrue);
        await clean(t);
      },
    );
  }
}
