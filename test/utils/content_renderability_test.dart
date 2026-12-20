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
}
