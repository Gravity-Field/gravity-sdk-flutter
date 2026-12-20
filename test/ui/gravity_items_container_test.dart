import 'package:flutter/material.dart' hide Action, Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/models/internal/item_card.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_items_container.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';

const _cardStyle = {
  'size': {'width': 100, 'height': 80},
};

Map<String, dynamic> _text(String key, {Map<String, dynamic>? onClick}) => {
  'type': 'text',
  'text': key,
  'style': {'fontSize': 10},
  'onClick': ?onClick,
};

/// The row as every delivery method hosts it: in a column that gives it no
/// height limit.
Future<void> _pump(
  WidgetTester tester, {
  required List<ContentItem> items,
  required List<Map<String, dynamic>> children,
  Map<String, dynamic> rowStyle = const {},
  Map<String, dynamic> cardStyle = _cardStyle,
  Map<String, dynamic>? cardClick,
  void Function(Element, OnClick)? onClick,
}) async {
  final content = CampaignContent(
    contentId: 'c',
    templateSystemName: null,
    deliveryMethod: DeliveryMethod.modal,
    contentType: 'native',
    variables: Variables(
      elements: [
        Element.fromJson({
          'type': 'items-container',
          'style': rowStyle,
          'itemCard': {
            'template': {
              'frameUI': {
                'container': {'style': cardStyle, 'onClick': cardClick},
              },
              'elements': children,
            },
          },
        }),
      ],
    ),
    products: null,
    events: null,
    items: items,
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: GravityElementsColumn(
            content: content,
            campaign: Campaign(selector: null, payload: const []),
            onClickCallback: onClick ?? (_, _) {},
          ),
        ),
      ),
    ),
  );
}

ContentItem _item(String id) => ContentItem(id: id, values: {'name': 'Name $id'});

void main() {
  testWidgets('draws one card per item with the item values', (tester) async {
    await _pump(
      tester,
      items: [_item('1'), _item('2')],
      rowStyle: {
        'rowSpacing': 10,
        'padding': {'left': 5, 'top': 3, 'bottom': 4},
        'margin': {'top': 7},
      },
      children: [
        _text('name'),
        {'type': 'button', 'text': 'name', 'style': <String, dynamic>{}},
        _text('missing'),
        // A template element without a style is still drawn.
        {'type': 'text', 'text': 'name'},
      ],
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Name 1'), findsNWidgets(3));
    expect(find.text('Name 2'), findsNWidgets(3));
    expect(find.text('name'), findsNothing);
    expect(find.text('missing'), findsNothing);
    expect(tester.getRect(find.byType(ClipRRect).at(0)), const Rect.fromLTWH(5, 10, 100, 80));
    expect(tester.getRect(find.byType(ClipRRect).at(1)), const Rect.fromLTWH(115, 10, 100, 80));
    // No configured height: margin, padding and the card.
    expect(tester.getSize(find.byType(GravityItemsContainer)).height, 94);
    // Like on Android and iOS, the card centers its texts by default.
    expect(tester.getCenter(find.text('Name 1').first).dx, 55);
  });

  testWidgets('binds the image source and requests nothing without one', (tester) async {
    await _pump(
      tester,
      items: [
        const ContentItem(id: '1', values: {'photo': 'http://127.0.0.1:1/1.png'}),
        const ContentItem(id: '2'),
      ],
      children: [
        {
          'type': 'image',
          'src': 'photo',
          'style': {
            'size': {'width': 40, 'height': 40},
          },
        },
      ],
    );
    final image = tester.widget<Image>(find.byType(Image)).image;
    expect((image as NetworkImage).url, 'http://127.0.0.1:1/1.png');
    // The test binding answers every request with status 400.
    await tester.pump();
    expect(tester.takeException(), isA<NetworkImageLoadException>());
  });

  testWidgets('a configured height wins and cards keep their own size', (tester) async {
    await _pump(
      tester,
      items: [_item('1')],
      rowStyle: {
        'size': {'height': 200},
      },
      children: [_text('name')],
    );
    expect(tester.getSize(find.byType(GravityItemsContainer)).height, 200);
    expect(tester.getRect(find.byType(ClipRRect)), const Rect.fromLTWH(0, 0, 100, 80));
  });

  testWidgets('a long row without a height builds only the cards in view', (tester) async {
    await _pump(
      tester,
      items: List.generate(500, (index) => _item('$index')),
      children: [_text('name')],
    );
    expect(find.byType(ClipRRect, skipOffstage: false).evaluate().length, lessThan(30));
  });

  testWidgets('a card shorter than its content clips it, a spacer fills a taller one', (tester) async {
    await _pump(
      tester,
      items: [_item('1')],
      cardStyle: {
        'size': {'width': 100, 'height': 10},
      },
      children: [_text('name'), _text('name')],
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(ClipRRect)), const Size(100, 10));

    await _pump(
      tester,
      items: [_item('1')],
      children: [
        {'type': 'spacer'},
        _text('name'),
      ],
    );
    expect(tester.takeException(), isNull);
    expect(tester.getRect(find.text('Name 1')).bottom, 80);
  });

  testWidgets('a card with a spacer clips content taller than the card', (tester) async {
    await _pump(
      tester,
      items: [_item('1')],
      cardStyle: {
        'size': {'width': 100, 'height': 10},
      },
      children: [
        _text('name'),
        {'type': 'spacer'},
        _text('name'),
      ],
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(ClipRRect)), const Size(100, 10));
  });

  testWidgets('a spacer without weight keeps the vertical alignment of the card', (tester) async {
    await _pump(
      tester,
      items: [_item('1')],
      cardStyle: {..._cardStyle, 'verticalAlignment': 'end'},
      children: [
        _text('name'),
        {
          'type': 'spacer',
          'style': {'weight': 0},
        },
      ],
    );
    expect(tester.takeException(), isNull);
    expect(tester.getRect(find.text('Name 1')).bottom, 80);
  });

  testWidgets('taps carry the id of the tapped item', (tester) async {
    final clicks = <OnClick>[];
    await _pump(
      tester,
      items: [_item('1'), _item('2')],
      cardClick: {'action': 'open_step', 'step': 1, 'itemId': 'template'},
      children: [
        _text('name', onClick: {'action': 'open_step', 'step': 2, 'itemId': 'template'}),
        {
          'type': 'button',
          'text': 'name',
          'style': {
            'size': {'height': 20},
          },
          'onClick': {'action': 'copy', 'copyData': 'x'},
        },
      ],
      onClick: (_, onClick) => clicks.add(onClick),
    );
    await tester.tap(find.text('Name 2').first);
    await tester.tap(find.byType(FilledButton).last);
    await tester.tapAt(tester.getRect(find.byType(ClipRRect).last).bottomLeft + const Offset(2, -2));
    expect(clicks.map((click) => (click.action, click.step, click.itemId)), [
      (Action.openStep, 2, '2'),
      (Action.copy, null, '2'),
      (Action.openStep, 1, '2'),
    ]);
  });
}
