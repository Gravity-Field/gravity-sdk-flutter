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
  for (final how in ['dismiss', 'swipe']) {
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
        await t.pump(const Duration(milliseconds: 30));
        pending.complete(cs[2]);
        await t.pumpAndSettle();
        expect(find.text('target'), findsNothing);
        expect(closed, ['source']);
        if (how == 'dismiss') expect(result, isTrue);
        await clean(t);
      },
    );
  }
  for (final method in ['snackbar', 'tooltip']) {
    for (final answer in ['content', 'null', 'late swipe']) {
      testWidgets(
        '$method waits for the step prepared past its display time: $answer',
        (t) async {
          if (method == 'tooltip' && answer == 'late swipe') return;
          final pending = Completer<CampaignContent?>.sync();
          final source = c(
            'source',
            method: method,
            step: 1,
            duration: 1,
            elements: [stepText('go', 2)],
          );
          if (method == 'tooltip') {
            (source['variables'] as Map)['tooltipConfig'] = {
              'autoDismissSeconds': 1,
            };
          }
          final campaign = campaignOf([
            c('root', method: 'inline'),
            source,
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
                    return Center(
                      child: GravityAnchor(
                        selector: 'anchor',
                        builder: (_, _) => const SizedBox(width: 40, height: 40),
                      ),
                    );
                  },
                ),
              ),
            ),
          );
          await t.pump();
          if (method == 'tooltip') {
            contents['anchor'] = [source..remove('step'), c('target', step: 2)];
            unawaited(
              sdk.fetchAnchorContent(context: context, selector: 'anchor'),
            );
            await settle(t, 100);
          } else {
            sdk.openStep(
              context: context,
              onClick: OnClick(action: Action.openStep, step: 1),
              currentContent: cs[0],
              campaign: campaign,
            );
            for (var i = 0; i < 9; i++) {
              await t.pump(const Duration(milliseconds: 50));
            }
          }
          await t.tap(find.text('go'));
          await t.pump(const Duration(seconds: 2));
          await t.pump(const Duration(seconds: 1));
          expect(find.text('go'), findsOneWidget);
          expect(closed, isEmpty);
          if (answer == 'late swipe') {
            await t.fling(find.text('go'), const Offset(0, -60), 800);
            await t.pumpAndSettle();
          }
          pending.complete(answer == 'null' ? null : cs[2]);
          await t.pumpAndSettle();
          expect(find.text('go'), findsNothing);
          final opened = answer == 'content';
          expect(find.text('target'), opened ? findsOneWidget : findsNothing);
          if (method == 'snackbar') expect(closed, opened ? [] : ['source']);
          await clean(t);
        },
      );
    }
  }
}
