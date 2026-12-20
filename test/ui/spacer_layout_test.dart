import 'package:flutter/material.dart' hide Action, Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/bottom_sheet/bottom_sheet_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/full_screen/full_screen_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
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

  for (final method in ['modal', 'bottom_sheet', 'full_screen', 'inline']) {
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
}
