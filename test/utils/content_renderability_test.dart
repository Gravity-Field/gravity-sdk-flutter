import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/content_renderability.dart';

void main() {
  for (final method in ['modal', 'tooltip', 'inline', 'json', 'snackbar']) {
    test(method == 'tooltip' ? 'tooltip rejects unsupported elements' : '$method keeps uncertain renderer cases', () {
      for (final type in ['text', 'image', 'spacer', 'webview', 'text-input']) {
        final content = CampaignContent.fromJson({
          'contentId': 'c',
          'contentType': 'native',
          'deliveryMethod': method,
          'templateSystemName': 'snackbar-1',
          'variables': {
            if (method == 'snackbar')
              'frameUI': {'container': <String, dynamic>{}},
            'elements': [
              {
                'type': type,
                'attributeName': 'answer',
                if (method == 'tooltip') 'style': <String, dynamic>{},
                'visibleWhen': {
                  'attributeName': 'missing',
                  'operator': 'is_not_empty',
                },
              },
            ],
          },
        });
        expect(
          isContentRenderable(content, hasProductBuilder: false),
          method == 'tooltip' && ['spacer', 'text-input'].contains(type)
              ? isFalse
              : isTrue,
        );
      }
    });
  }
  for (final method in ['modal', 'tooltip', 'inline', 'json']) {
    test(method == 'tooltip' ? 'tooltip rejects background-only content' : '$method preserves image-only content even with invalid size', () {
      for (final height in [0, -1, 90]) {
        final content = CampaignContent.fromJson({
          'contentId': 'c',
          'contentType': 'native',
          'deliveryMethod': method,
          'variables': {
            'frameUI': {
              'container': {
                'style': {
                  'backgroundImage': 'http://127.0.0.1/image',
                  'size': {'width': 160, 'height': height},
                },
              },
            },
          },
        });
        expect(
          isContentRenderable(content, hasProductBuilder: false),
          method == 'tooltip' ? isFalse : isTrue,
        );
      }
    });
  }

  group('empty on purpose', () {
    bool campaignEmptyOnPurpose(
      Map<String, Object?> variation,
      String? selector,
    ) {
      final campaign = Campaign.fromJson({
        'selector': selector,
        'payload': [variation],
      });
      return campaign.payload.single.contents.any(
        (content) => isEmptyOnPurpose(content, campaign),
      );
    }

    bool emptyOnPurpose(
      Map<String, Object?>? variables, {
      String method = 'bottom_sheet',
      int? step,
      String? selector,
      List<Object?> urls = const ['http://127.0.0.1/shown'],
      Map<String, Object?> data = const {},
    }) => campaignEmptyOnPurpose({
      'campaignId': 'c',
      'experienceId': 'e',
      'variationId': 'v',
      'decisionId': 'd',
      'contents': [
        {
          'contentId': 'c',
          'contentType': 'native',
          'deliveryMethod': method,
          'step': ?step,
          'variables': ?variables,
          'events': [
            {'type': 'visible_impression', 'urls': urls},
          ],
          ...data,
        },
      ],
    }, selector);
    Map<String, Object?> background(String? image) => {
      'frameUI': {
        'container': {
          'style': {'backgroundImage': image},
        },
      },
    };

    test('only in-apps with a window or a snackbar', () {
      expect(
        [
          for (final method in [
            'modal', 'bottom_sheet', 'full_screen', 'snackbar', //
            'inline', 'json', 'tooltip', 'future-method',
          ])
            if (emptyOnPurpose({}, method: method)) method,
        ],
        ['modal', 'bottom_sheet', 'full_screen', 'snackbar'],
      );
    });

    test('needs variables without elements or keys of the app', () {
      expect(emptyOnPurpose({}), isTrue);
      expect(emptyOnPurpose({'elements': null}), isTrue);
      expect(emptyOnPurpose({'elements': <Object?>[]}), isTrue);
      for (final key in ['Elements', 'title', 'index']) {
        expect(emptyOnPurpose({key: null}), isFalse, reason: key);
      }
      expect(
        emptyOnPurpose({
          'elements': [
            {'type': 'future-element'},
          ],
        }),
        isFalse,
      );
    });

    test('without variables needs an empty custom json', () {
      bool withCustom(Object? custom) =>
          emptyOnPurpose(null, data: {'custom': custom});
      expect(emptyOnPurpose(null), isTrue);
      expect(emptyOnPurpose(null, data: {'variables': null}), isTrue);
      expect(withCustom(null), isTrue);
      expect(withCustom(<String, Object?>{}), isTrue);
      for (final json in [null, '', ' \r\n', '{}', ' {\r\n\t} \n']) {
        expect(withCustom({'json': json}), isTrue, reason: '$json');
      }
      for (final json in [
        '{"a":1}', 'broken', '[]', 'null', '{', '{}{}', '{} x', //
        <String, Object?>{},
      ]) {
        expect(withCustom({'json': json}), isFalse, reason: '$json');
      }
      expect(withCustom('{}'), isFalse);
      for (final variables in ['', <Object?>[]]) {
        expect(emptyOnPurpose(null, data: {'variables': variables}), isFalse);
      }
    });

    test('without variables an empty delivery method is an in-app', () {
      expect(
        [
          for (final method in [
            'modal', 'bottom_sheet', 'full_screen', 'snackbar', '', //
            ' ', 'unknown', 'inline', 'json', 'tooltip', 'future-method', null,
          ])
            if (emptyOnPurpose(null, data: {'deliveryMethod': method})) method,
        ],
        ['modal', 'bottom_sheet', 'full_screen', 'snackbar', ''],
      );
      expect(emptyOnPurpose({}, method: ''), isFalse);
    });

    test('a selector or a placeholder may mean inline', () {
      for (final method in ['', 'modal']) {
        final typed = method.isNotEmpty;
        expect(emptyOnPurpose(null, method: method, selector: 's'), typed);
        expect(
          emptyOnPurpose(null, method: method, data: {'placeholderId': 'p'}),
          typed,
        );
      }
    });

    test('needs a frame without a background image', () {
      expect(emptyOnPurpose(background(null)), isTrue);
      expect(emptyOnPurpose(background(' ')), isTrue);
      expect(emptyOnPurpose(background('http://127.0.0.1/image')), isFalse);
    });

    test('a damaged frame is not empty on purpose', () {
      for (final key in ['tooltipConfig', 'positioning', 'onLoad']) {
        expect(
          emptyOnPurpose({
            'frameUI': 'damaged',
            key: <String, Object?>{},
          }),
          isFalse,
          reason: key,
        );
      }
    });

    test('products and items may be drawn by the app', () {
      Map<String, Object?> products(List<Object?> slots) => {
        'products': {'strategyId': 's', 'fallback': false, 'slots': slots},
      };
      expect(emptyOnPurpose({}, data: {'products': null, 'items': null}), isTrue);
      expect(emptyOnPurpose({}, data: products([])), isFalse);
      expect(
        emptyOnPurpose(
          {},
          data: products([
            {'item': <String, Object?>{}, 'fallback': false, 'strId': 1},
          ]),
        ),
        isFalse,
      );
      expect(emptyOnPurpose({}, data: {'items': <Object?>[]}), isFalse);
      expect(
        emptyOnPurpose(
          {},
          data: {
            'items': [
              {'id': 'i'},
            ],
          },
        ),
        isFalse,
      );
    });

    test('needs an impression URL', () {
      expect(emptyOnPurpose({}, urls: []), isFalse);
      expect(emptyOnPurpose({}, urls: [' ']), isFalse);
      expect(emptyOnPurpose({}, urls: ['', 'http://127.0.0.1/shown']), isTrue);
    });

    test('a step is not a root', () {
      expect(emptyOnPurpose({}, step: 1), isFalse);
    });

    test('every key an in-app is drawn from is known', () {
      expect(
        emptyOnPurpose({
          'tooltipConfig': <String, Object?>{},
          'positioning': <String, Object?>{},
          for (final action in [
            'onLoad', 'onImpression', 'onVisibleImpression', 'onClose', //
          ])
            action: {'action': 'load'},
        }),
        isTrue,
      );
    });
  });
}
