import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

Map<String, dynamic> rejected(String method, {int? step}) {
  final result = c(
    'bad',
    method: method,
    step: step,
    elements: [
      {
        'type': 'text-input',
        'attributeName': 'answer',
        'style': <String, dynamic>{},
      },
    ],
  );
  if (method == 'snackbar') (result['variables'] as Map).remove('frameUI');
  return result;
}

void main() {
  setUpHarness();
  for (final method in ['snackbar', 'tooltip']) {
    for (final handler in [false, true]) {
      for (final event in [false, true]) {
        testWidgets(
          '$method server rejection continues selection event=$event handler=$handler',
          (t) async {
            contents['A'] = [rejected(method)];
            contents['B'] = [c('good')];
            if (method == 'tooltip') selectors['A'] = 'tip';
            campaigns = [
              {'campaignId': 'A', 'priority': 2},
              {'campaignId': 'B', 'priority': 1},
            ];
            if (handler) {
              await t.runAsync(() => initSdk((content, _) async => content));
            }
            late BuildContext context;
            await t.pumpWidget(
              MaterialApp(
                home: Builder(
                  builder: (x) {
                    context = x;
                    return Scaffold(
                      body: GravityAnchor(
                        selector: 'tip',
                        builder: (_, ready) =>
                            const SizedBox(width: 40, height: 40),
                      ),
                    );
                  },
                ),
              ),
            );
            await t.runAsync(
              () => event
                  ? sdk.triggerEvent(
                      context: context,
                      pageContext: page('/'),
                      events: [CustomEvent(type: 'test', name: 'test')],
                    )
                  : sdk.trackView(context: context, pageContext: page('/')),
            );
            await t.pumpAndSettle();
            expect(chosen, ['A', 'B']);
            expect(find.text('good'), findsOneWidget);
            await clean(t);
          },
        );
      }
    }
    for (final kind in ['manual', 'viewNoShow', 'eventNoShow']) {
      testWidgets('$kind preserves server $method content', (t) async {
        contents['A'] = [rejected(method)];
        campaigns = [
          {'campaignId': 'A', 'priority': 1},
        ];
        final response = await t.runAsync(() async {
          if (kind == 'manual') {
            return sdk.getContentByCampaignId(
              campaignId: 'A',
              pageContext: page('/'),
            );
          }
          if (kind == 'viewNoShow') {
            return (await sdk.trackViewNoShow(pageContext: page('/')))!.data;
          }
          return (await sdk.triggerEventNoShow(
            pageContext: page('/'),
            events: [CustomEvent(type: 'test', name: 'test')],
          ))!.data;
        });
        expect(
          response!.data.single.payload.single.contents.single.contentId,
          'bad',
        );
        expect(chosen, ['A']);
      });
    }
  }
  for (final close in [false, true]) {
    testWidgets(
      'unrenderable server step follows missing-step closeOnClick=$close',
      (t) async {
        final campaign = campaignOf([
          c('root', method: 'inline'),
          c('first', step: 1),
          rejected('snackbar', step: 2),
        ]);
        final cs = campaign.payload.single.contents;
        late BuildContext context;
        await t.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (x) {
                context = x;
                return const Scaffold(body: Text('host'));
              },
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
          onClick: OnClick(
            action: Action.openStep,
            step: 2,
            closeOnClick: close,
          ),
          currentContent: cs[1],
          campaign: campaign,
        );
        await t.pumpAndSettle();
        expect(find.text('first'), close ? findsNothing : findsOneWidget);
        await clean(t);
      },
    );
  }
}
