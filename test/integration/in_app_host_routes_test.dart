import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

/// Like the toast packages: a route that does not block touches below it.
class ToastRoute extends OverlayRoute<void> {
  @override
  Iterable<OverlayEntry> createOverlayEntries() => [
    OverlayEntry(
      builder: (_) => const Align(
        alignment: Alignment.topCenter,
        child: Material(child: Text('toast')),
      ),
    ),
  ];
}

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

Map<String, dynamic> button(String text, Map<String, dynamic> onClick) => {
  'type': 'button',
  'text': text,
  'style': {'fontSize': 16},
  'onClick': onClick,
};

void main() {
  setUpHarness();

  Future<Campaign> open(
    WidgetTester t,
    BuildContext page0,
    List<Map<String, dynamic>> steps,
  ) async {
    final campaign = campaignOf([c('root', method: 'inline'), ...steps]);
    sdk.openStep(
      context: page0,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: campaign.payload.single.contents.first,
      campaign: campaign,
    );
    await t.pumpAndSettle();
    return campaign;
  }

  for (final handler in [false, true]) {
    final tag = handler ? '[handler]' : '[none]';

    testWidgets('$tag a step replaces the dialog the app drew itself', (
      t,
    ) async {
      if (handler) await t.runAsync(() => initSdk((x, _) async => x));
      final campaign = campaignOf([c('root'), c('next', step: 2)]);
      final page0 = await host(t);
      late BuildContext dialog;
      unawaited(
        showDialog<void>(
          context: page0,
          builder: (_) => Builder(
            builder: (x) {
              dialog = x;
              return const Dialog(child: Text('app dialog'));
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      sdk.openStep(
        context: dialog,
        onClick: OnClick(action: Action.openStep, step: 2),
        currentContent: campaign.payload.single.contents.first,
        campaign: campaign,
      );
      await t.pumpAndSettle();
      expect(find.text('next'), findsOneWidget);
      expect(find.text('app dialog'), findsNothing);
      await clean(t);
    });

    for (final close in [true, false]) {
      testWidgets('$tag a button works under a toast, closeOnClick=$close', (
        t,
      ) async {
        if (handler) await t.runAsync(() => initSdk((x, _) async => x));
        final urls = <String>[];
        sdk.gravityEventCallback = (event) {
          if (event is FollowUrlEvent) urls.add(event.url);
        };
        final page0 = await host(t);
        await open(t, page0, [
          c(
            'window',
            step: 1,
            elements: [
              button('link', {
                'action': 'follow_url',
                'url': 'https://example.com',
                'type': 'browser',
                'closeOnClick': close,
              }),
            ],
          ),
        ]);
        unawaited(Navigator.of(page0).push(ToastRoute()));
        await t.pumpAndSettle();
        await t.tap(find.text('link'));
        await t.pumpAndSettle();
        expect(urls, ['https://example.com']);
        expect(find.text('link'), close ? findsNothing : findsOneWidget);
        expect(find.text('toast'), findsOneWidget);
        await clean(t);
      });
    }

    testWidgets('$tag steps open under a toast', (t) async {
      if (handler) await t.runAsync(() => initSdk((x, _) async => x));
      final page0 = await host(t);
      unawaited(Navigator.of(page0).push(ToastRoute()));
      await t.pumpAndSettle();
      await open(t, page0, [
        c('first', step: 1, elements: [stepText('go', 2)]),
        c('second', step: 2),
      ]);
      expect(find.text('go'), findsOneWidget);
      unawaited(Navigator.of(page0).push(ToastRoute()));
      await t.pumpAndSettle();
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.text('second'), findsOneWidget);
      expect(find.text('go'), findsNothing);
      await clean(t);
    });

    testWidgets('$tag a form is sent and replaced by its step under a toast', (
      t,
    ) async {
      if (handler) await t.runAsync(() => initSdk((x, _) async => x));
      final page0 = await host(t);
      await open(t, page0, [
        c(
          'form',
          step: 1,
          elements: [
            {
              'type': 'text-input',
              'attributeName': 'answer',
              'style': <String, dynamic>{},
            },
            button('send', {
              'action': 'submit_form',
              'event': {'type': 'form', 'name': 'form'},
              'default': {
                'do': [
                  {'effect': 'open_step', 'step': 2},
                ],
              },
            }),
          ],
        ),
        c('thanks', step: 2),
      ]);
      await t.enterText(find.byType(TextField), 'text');
      unawaited(Navigator.of(page0).push(ToastRoute()));
      await t.pumpAndSettle();
      await t.tap(find.text('send'));
      await t.pumpAndSettle();
      expect(find.text('thanks'), findsOneWidget);
      expect(find.text('send'), findsNothing);
      await clean(t);
    });
  }
}
