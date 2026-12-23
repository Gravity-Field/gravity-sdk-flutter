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
    bool emptyOnPurpose(
      Map<String, Object?>? variables, {
      String method = 'bottom_sheet',
      int? step,
      List<Object?> urls = const ['http://127.0.0.1/shown'],
      Map<String, Object?> data = const {},
    }) => CampaignVariation.fromJson({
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
    }).contents.any(isEmptyOnPurpose);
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
      expect(emptyOnPurpose(null), isFalse);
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
