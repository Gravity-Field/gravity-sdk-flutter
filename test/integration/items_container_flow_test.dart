import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import '../support/in_app_regression_harness.dart';

/// A row of two items. Tapping a name runs [onClick].
Map<String, dynamic> _items(
  String method, {
  int? step,
  Map<String, dynamic> onClick = const {'action': 'open_step', 'step': 2, 'itemId': 'template'},
  bool cardClick = false,
}) => {
  ...c(
    'list',
    method: method,
    step: step,
    elements: [
      {
        'type': 'items-container',
        'itemCard': {
          'template': {
            'frameUI': {
              'container': {
                'style': {
                  'size': {'width': 100, 'height': 60},
                },
                if (cardClick) 'onClick': onClick,
              },
            },
            'elements': [
              {'type': 'text', 'text': 'name', if (!cardClick) 'onClick': onClick},
            ],
          },
        },
      },
    ],
  ),
  'items': [
    for (final id in ['1', '2'])
      {
        'id': id,
        'values': {'name': 'Name $id', 'details': 'Details $id'},
      },
  ],
};

Map<String, dynamic> _details(String method) => c(
  'details',
  method: method,
  step: 2,
  elements: [
    {'type': 'text', 'text': 'details', 'style': <String, dynamic>{}},
  ],
);

Future<void> _open(WidgetTester tester, List<Map<String, dynamic>> contents) async {
  await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('host'))));
  sdk.openStep(
    context: tester.element(find.text('host')),
    onClick: OnClick(action: Action.openStep, step: 1),
    currentContent: CampaignContent.fromJson(c('host', method: 'inline')),
    campaign: campaignOf(contents),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  setUpHarness();

  for (final source in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final cardClick in [false, true]) {
      testWidgets('$source opens a step for the item, cardClick=$cardClick', (tester) async {
        for (final target in ['modal', 'bottom_sheet', 'full_screen']) {
          await _open(tester, [_items(source, step: 1, cardClick: cardClick), _details(target)]);
          expect(find.text('Name 1'), findsOneWidget);
          await tester.tap(find.text('Name 2'));
          await tester.pumpAndSettle();
          expect(find.text('Details 2'), findsOneWidget, reason: target);
          expect(find.text('Name 2'), findsNothing);
          await clean(tester);
        }
      });
    }
  }

  testWidgets('a snackbar step keeps its literal text', (tester) async {
    await _open(tester, [_items('modal', step: 1), _details('snackbar')]);
    await tester.tap(find.text('Name 2'));
    await settle(tester);
    expect(find.text('details'), findsOneWidget);
    await clean(tester);
  });

  for (final (action, closeOnClick, closes) in [
    ('close', false, true),
    ('cancel', false, true),
    ('copy', true, true),
    ('copy', false, false),
  ]) {
    testWidgets('a card tap with $action, closeOnClick=$closeOnClick', (tester) async {
      await _open(tester, [
        _items('modal', step: 1, cardClick: true, onClick: {'action': action, 'closeOnClick': closeOnClick}),
      ]);
      await tester.tap(find.text('Name 1'));
      await tester.pumpAndSettle();
      expect(find.text('Name 1'), closes ? findsNothing : findsOneWidget);
      await clean(tester);
    });
  }

  testWidgets('inline content opens a step for the item', (tester) async {
    contents['slot'] = [_items('inline'), _details('modal')];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GravityInlineWidget(selector: 'slot', pageContext: page('/')),
        ),
      ),
    );
    await settle(tester, 150);
    await tester.tap(find.text('Name 2'));
    await settle(tester);
    expect(find.text('Details 2'), findsOneWidget);
    expect(find.text('Name 2'), findsOneWidget);
    await clean(tester);
  });

  testWidgets('a tooltip opens a step for the item and ignores taps beside the row', (tester) async {
    contents['tip'] = [_items('tooltip'), _details('modal')];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: GravityAnchor(
              selector: 'tip',
              builder: (_, ready) {
                WidgetsBinding.instance.addPostFrameCallback((_) => ready());
                return const SizedBox(width: 40, height: 40);
              },
            ),
          ),
        ),
      ),
    );
    await settle(tester, 200);
    expect(find.text('Name 2'), findsOneWidget);
    await tester.tapAt(tester.getTopLeft(find.byType(ClipRRect).first) - const Offset(4, 4));
    await settle(tester);
    expect(TooltipOverlay.isShowing, isTrue);
    await tester.tap(find.text('Name 2'));
    await settle(tester);
    expect(find.text('Details 2'), findsOneWidget);
    await clean(tester);
  });
}
