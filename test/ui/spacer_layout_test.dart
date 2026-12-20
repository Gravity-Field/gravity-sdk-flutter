import 'package:flutter/material.dart' hide Action, Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/bottom_sheet/bottom_sheet_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/full_screen/full_screen_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/ui/widgets/spacer_column.dart';
import 'package:visibility_detector/visibility_detector.dart';

const _spacer = {'type': 'spacer', 'style': <String, dynamic>{}};

Map<String, dynamic> _text(String text) => {
  'type': 'text',
  'text': text,
  'style': {'fontSize': 10},
};

Future<void> _pump(WidgetTester tester, String method, List<Map<String, dynamic>> elements) async {
  final content = CampaignContent.fromJson({
    'contentId': 'c',
    'contentType': 'native',
    'deliveryMethod': method,
    'products': {
      'strategyId': 's',
      'fallback': false,
      'slots': [
        {'slotId': 'slot', 'strId': 1, 'fallback': false, 'item': <String, dynamic>{}},
      ],
    },
    'variables': {'elements': elements},
  });
  final campaign = Campaign(
    selector: null,
    payload: [
      CampaignVariation(campaignId: '1', experienceId: 'e', variationId: 'v', decisionId: 'd', contents: [content]),
    ],
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Material(
        child: switch (method) {
          'modal' => ModalContent(content: content, campaign: campaign),
          'bottom_sheet' => Align(
            alignment: Alignment.bottomCenter,
            child: BottomSheetContent(content: content, campaign: campaign),
          ),
          'full_screen' => FullScreenContent(content: content, campaign: campaign),
          _ => Center(child: InlineContent(content: content, campaign: campaign)),
        },
      ),
    ),
  );
  await tester.pump();
}

double _gap(WidgetTester tester) =>
    tester.getTopLeft(find.text('Bottom')).dy - tester.getBottomLeft(find.text('Top')).dy;

void main() {
  setUp(() => VisibilityDetectorController.instance.updateInterval = Duration.zero);

  for (final method in ['modal', 'bottom_sheet', 'inline']) {
    testWidgets('a spacer takes no space in $method', (tester) async {
      await _pump(tester, method, [_text('Top'), _spacer, _text('Bottom')]);
      expect(tester.takeException(), isNull);
      expect(_gap(tester), 0);
    });
  }

  testWidgets('a spacer beside a products grid does not break full screen', (tester) async {
    await _pump(tester, 'full_screen', [
      _text('Top'),
      _spacer,
      {
        'type': 'products-container',
        'style': {'productContainerType': 'grid'},
      },
      _text('Bottom'),
    ]);
    expect(tester.takeException(), isNull);
    expect(find.text('Bottom'), findsOneWidget);
  });

  double top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dy;
  double bottom(WidgetTester tester, String text) => tester.getBottomLeft(find.text(text)).dy;
  Map<String, dynamic> spacer(Object? weight) => {
    'type': 'spacer',
    'style': {'weight': weight},
  };

  testWidgets('a spacer fills the free height of full screen', (tester) async {
    await _pump(tester, 'full_screen', [_text('Top'), _spacer, _text('Bottom')]);
    expect(tester.takeException(), isNull);
    expect(top(tester, 'Top'), 0);
    expect(bottom(tester, 'Bottom'), 600);
  });

  testWidgets('spacers share the free height by weight', (tester) async {
    await _pump(tester, 'full_screen', [_text('Top'), spacer(1), _text('Middle'), spacer(3), _text('Bottom')]);
    final first = top(tester, 'Middle') - bottom(tester, 'Top');
    final second = top(tester, 'Bottom') - bottom(tester, 'Middle');
    expect(second, moreOrLessEquals(first * 3));
    expect(bottom(tester, 'Bottom'), moreOrLessEquals(600));
  });

  testWidgets('a spacer without a positive weight takes no space', (tester) async {
    for (final weight in [0, -1]) {
      await _pump(tester, 'full_screen', [_text('Top'), spacer(weight), _text('Bottom')]);
      expect(tester.takeException(), isNull);
      expect(_gap(tester), 0);
    }
  });

  testWidgets('content taller than full screen scrolls to its end', (tester) async {
    await _pump(tester, 'full_screen', [
      _text('Top'),
      _spacer,
      {
        'type': 'text',
        'text': 'Bottom',
        'style': {
          'fontSize': 10,
          'margin': {'left': 0, 'right': 0, 'top': 900, 'bottom': 0},
        },
      },
    ]);
    expect(_gap(tester), 900);
    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -2000));
    await tester.pump();
    expect(bottom(tester, 'Bottom'), 600);
  });

  testWidgets('content moved by a spacer takes taps where it is drawn', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 600),
            child: SpacerColumn(
              mainAxisSize: MainAxisSize.min,
              children: [
                const GravitySpacer(),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const SizedBox(width: 100, height: 50),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tapAt(const Offset(400, 590));
    await tester.tapAt(const Offset(400, 10));
    expect(taps, 1);
  });
}
