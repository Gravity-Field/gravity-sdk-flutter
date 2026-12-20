import 'package:flutter/material.dart' hide Action, Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_image.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';

void main() {
  for (final type in ['text', 'image', 'button']) {
    for (final json in [
      {'type': type, 'text': 'Label'},
      {'type': type, 'text': 'Label', 'style': null},
    ]) {
      testWidgets('$type renders with style ${json.containsKey('style') ? 'null' : 'missing'}', (tester) async {
        final content = CampaignContent.fromJson({
          'contentId': 'c',
          'contentType': 'native',
          'deliveryMethod': 'modal',
          'variables': {
            'elements': [json],
          },
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: GravityElementsColumn(
                content: content,
                campaign: Campaign(selector: null, payload: const []),
                onClickCallback: (_, _) {},
              ),
            ),
          ),
        );
        if (type == 'image') {
          // The image has no source, so only loading it may fail, not the build.
          expect(tester.takeException(), isNot(isA<TypeError>()));
          expect(find.byType(GravityImageWidget), findsOneWidget);
        } else {
          expect(tester.takeException(), isNull);
          expect(find.text('Label'), findsOneWidget);
        }
      });
    }
  }
}
