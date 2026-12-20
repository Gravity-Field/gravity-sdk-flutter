import 'dart:async';
import 'package:gravity_sdk/src/forms/form_session.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/snackbar/snack_bar_content.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'in_app_regression_harness.dart';

void snackbarHandoverCases({
  required String label,
  Future<void> Function(WidgetTester)? configure,
}) {
  setUpHarness();
  for (final method in [
    'modal',
    'bottom_sheet',
    'full_screen',
    'snackbar',
    'same-id snackbar',
  ]) {
    testWidgets(
      '$label snackbar hands over to $method without closing the showing',
      (t) async {
        if (configure != null) await configure(t);
        final sameId = method == 'same-id snackbar';
        final source = c(
          'source',
          method: 'snackbar',
          step: 1,
          duration: 2,
          elements: [
            {
              'type': 'text',
              'text': 'source body',
              'style': {'fontSize': 16},
            },
          ],
        );
        final target = c(
          sameId ? 'source' : 'target',
          method: sameId ? 'snackbar' : method,
          step: 2,
          elements: [
            {
              'type': 'text',
              'text': 'target body',
              'style': {'fontSize': 16},
            },
          ],
        );
        final campaign = campaignOf([
          c('root', method: 'inline'),
          source,
          target,
        ]);
        final contents = campaign.payload.single.contents;
        final session = FormSession(
          pageContext: page('/steps'),
          hasFormElements: true,
        )..setValue('draft', 'kept');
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
          currentContent: contents[0],
          campaign: campaign,
        );
        await t.pumpAndSettle();
        final opening = ModalImpressionScope.maybeOf(
          t.element(find.text('source body')),
        );
        sdk.openStep(
          context: t.element(find.text('source body')),
          onClick: OnClick(action: Action.openStep, step: 2),
          currentContent: contents[1],
          campaign: campaign,
          session: session,
        );
        await t.pumpAndSettle();
        expect(find.text('source body', skipOffstage: false), findsNothing);
        expect(find.text('target body'), findsOneWidget);
        expect(
          ModalImpressionScope.maybeOf(t.element(find.text('target body'))),
          same(opening),
        );
        expect(SnackBarContent.isShowing, method.endsWith('snackbar'));
        expect(session.isFinished, isFalse);
        expect(session.valueOf('draft'), 'kept');
        if (method == 'modal') {
          expect(
            t.widget<ModalContent>(find.byType(ModalContent)).session,
            same(session),
          );
        }
        await t.pump(const Duration(seconds: 3));
        expect(closed, isEmpty);
        if (!sameId) expect(await sdk.dismissInApp('source'), isFalse);
        bool? dismissed;
        unawaited(
          sdk.dismissInApp(contents[2].contentId).then((v) => dismissed = v),
        );
        await t.pumpAndSettle();
        expect(dismissed, isTrue);
        expect(closed, [contents[2].contentId]);
        await clean(t);
      },
    );
  }
  testWidgets(
    '$label refused step leaves snackbar timer and dismissal active',
    (t) async {
      if (configure != null) await configure(t);
      final bad = c('bad', method: 'snackbar', step: 2);
      (bad['variables'] as Map).remove('frameUI');
      final campaign = campaignOf([
        c('root', method: 'inline'),
        c('source', method: 'snackbar', step: 1, duration: 2),
        bad,
      ]);
      final contents = campaign.payload.single.contents;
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
        currentContent: contents[0],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      sdk.openStep(
        context: t.element(find.text('source')),
        onClick: OnClick(action: Action.openStep, step: 2, closeOnClick: false),
        currentContent: contents[1],
        campaign: campaign,
      );
      await t.pumpAndSettle();
      expect(find.text('source'), findsOneWidget);
      expect(closed, isEmpty);
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(closed, ['source']);
      expect(await sdk.dismissInApp('source'), isFalse);
      await clean(t);
    },
  );
  testWidgets('$label form draft crosses a snackbar step through UI clicks', (
    t,
  ) async {
    if (configure != null) await configure(t);
    Map<String, dynamic> advance(String text, int step) => {
      'type': 'text',
      'text': text,
      'style': {'fontSize': 16},
      'onClick': {'action': 'open_step', 'step': step},
    };
    final input = {
      'type': 'text-input',
      'attributeName': 'answer',
      'style': <String, dynamic>{},
    };
    final campaign = campaignOf([
      c('root', method: 'inline'),
      c('first', step: 1, elements: [input, advance('bridge', 2)]),
      c('snack', method: 'snackbar', step: 2, elements: [advance('next', 3)]),
      c('last', step: 3, elements: [input]),
    ]);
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
      currentContent: campaign.payload.single.contents.first,
      campaign: campaign,
    );
    await t.pumpAndSettle();
    final session = t.widget<ModalContent>(find.byType(ModalContent)).session!;
    await t.enterText(find.byType(TextField), 'draft');
    await t.tap(find.text('bridge'));
    await t.pumpAndSettle();
    expect(session.isFinished, isFalse);
    await t.tap(find.text('next'));
    await t.pumpAndSettle();
    expect(find.text('next', skipOffstage: false), findsNothing);
    expect(
      t.widget<ModalContent>(find.byType(ModalContent)).session,
      same(session),
    );
    expect(session.valueOf('answer'), 'draft');
    expect(session.isFinished, isFalse);
    await clean(t);
  });
}
