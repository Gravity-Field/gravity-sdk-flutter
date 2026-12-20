import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/content_renderability.dart';

const _noItems = Object();

CampaignContent _content({
  Object? items = _noItems,
  List<Object?> elements = const [],
  String method = 'modal',
  Map<String, dynamic>? products,
}) => CampaignContent.fromJson({
  'contentId': 'c',
  'contentType': 'native',
  'deliveryMethod': method,
  'products': products,
  if (!identical(items, _noItems)) 'items': items,
  'variables': {'elements': elements.map((e) => e as Map<String, dynamic>).toList()},
});

Map<String, dynamic> _row({
  Object? card = const {
    'template': {'elements': <Object>[]},
  },
  Map<String, dynamic> style = const {},
  String type = 'items-container',
}) => {'type': type, 'style': style, 'itemCard': card};

void main() {
  for (final type in ['itemsContainer', 'items-container', 'items_container']) {
    test('$type is an items container', () {
      final element = Element.fromJson(_row(type: type, style: {'rowSpacing': '12px'}));
      expect(element.type, ElementType.itemsContainer);
      expect(element.itemCard!.template.elements, isEmpty);
      expect(element.style!.rowSpacing, 12);
    });
  }

  test('malformed items are skipped one by one', () {
    final content = _content(
      items: [
        null,
        'text',
        {'values': <String, dynamic>{}},
        {'id': 4},
        {
          'id': 'bad-value',
          'values': {'price': 10},
        },
        {'id': 'bad-values', 'values': 'text'},
        {'id': 'no-values'},
        {'id': 'empty-list', 'values': <Object>[]},
        {
          'id': '004',
          'values': {'name': 'Four'},
        },
      ],
    );
    expect(content.items!.map((item) => item.id), ['no-values', 'empty-list', '004']);
    expect(content.items!.map((item) => item.values), [
      isEmpty,
      isEmpty,
      {'name': 'Four'},
    ]);
  });

  test('absent, null and non-list items', () {
    expect(_content().items, isNull);
    expect(_content(items: null).items, isNull);
    expect(_content(items: {'id': '1'}).items, isEmpty);
  });

  for (final card in <Object>[
    'text',
    4,
    <Object>[],
    <String, dynamic>{},
    {'template': 'text'},
    {
      'template': {'elements': 'text'},
    },
    {
      'template': {
        'frameUI': {'container': 'text'},
      },
    },
  ]) {
    test('malformed card $card keeps the sibling elements', () {
      final content = _content(
        elements: [
          _row(card: card),
          {'type': 'text', 'text': 'sibling'},
        ],
      );
      expect(content.variables.elements!.first.itemCard, isNull);
      expect(content.variables.elements!.last.text, 'sibling');
    });
  }

  test('malformed card elements are skipped one by one', () {
    final element = Element.fromJson(
      _row(
        card: {
          'template': {
            'elements': [
              null,
              4,
              {'type': 'text', 'text': 'name'},
            ],
          },
        },
      ),
    );
    expect(element.itemCard!.template.elements.single.text, 'name');
  });

  test('a malformed itemId keeps the action', () {
    for (final id in [null, 4, true, <Object>[]]) {
      final onClick = OnClick.fromJson({'action': 'open_step', 'step': 2, 'itemId': id});
      expect(onClick.step, 2);
      expect(onClick.itemId, isNull);
    }
    expect(OnClick.fromJson({'action': 'open_step', 'itemId': 'a'}).itemId, 'a');
  });

  test('withItemId copies the rest of the action', () {
    final original = OnClick(
      action: Action.openStep,
      copyData: 'copy',
      step: 3,
      url: 'http://127.0.0.1/',
      deeplink: 'app://x',
      type: FollowUrlType.webview,
      closeOnClick: false,
      itemId: 'template',
    );
    final copy = original.withItemId('004');
    expect(copy.itemId, '004');
    expect(copy.action, original.action);
    expect(copy.copyData, original.copyData);
    expect(copy.step, original.step);
    expect(copy.url, original.url);
    expect(copy.deeplink, original.deeplink);
    expect(copy.type, original.type);
    expect(copy.closeOnClick, original.closeOnClick);
    expect(original.itemId, 'template');
  });

  test('filtering products keeps the items', () {
    final content = _content(
      items: [
        {'id': 'one'},
      ],
      products: {
        'strategyId': 's',
        'fallback': false,
        'slots': [
          {'slotId': 'slot', 'strId': 1, 'fallback': false, 'item': <String, dynamic>{}},
        ],
      },
    );
    expect(content.filteringProducts((_) => true)!.items, same(content.items));
  });

  for (final method in ['modal', 'bottom_sheet', 'full_screen', 'inline', 'tooltip']) {
    test('$method is renderable with items and a card only', () {
      bool renderable(Object? items, Map<String, dynamic> row) => isContentRenderable(
        _content(items: items, elements: [row], method: method),
        hasProductBuilder: false,
      );
      const one = [
        {'id': 'one'},
      ];
      expect(renderable(one, _row()), isTrue);
      expect(renderable(one, _row(card: null)), isFalse);
      expect(renderable(null, _row()), isFalse);
      expect(renderable(const <Object>[], _row()), isFalse);
      expect(
        renderable(
          const <Object>[],
          _row(
            style: {
              'size': {'height': 40},
            },
          ),
        ),
        isTrue,
      );
    });
  }

  test('a snackbar with an items container only is empty', () {
    CampaignContent snackbar(List<Map<String, dynamic>> elements) => CampaignContent.fromJson({
      'contentId': 'c',
      'contentType': 'native',
      'deliveryMethod': 'snackbar',
      'templateSystemName': 'snackbar-1',
      'items': [
        {'id': 'one'},
      ],
      'variables': {
        'frameUI': {'container': <String, dynamic>{}},
        'elements': elements,
      },
    });
    bool renderable(CampaignContent content) => isContentRenderable(content, hasProductBuilder: false);
    expect(renderable(snackbar([_row()])), isFalse);
    expect(
      renderable(
        snackbar([
          _row(),
          {'type': 'text', 'text': 'Text'},
        ]),
      ),
      isTrue,
    );
  });
}
