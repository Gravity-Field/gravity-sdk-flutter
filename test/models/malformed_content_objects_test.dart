import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/api/content_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';

Map<String, dynamic> content(String id) => {
  'contentId': id,
  'deliveryMethod': 'inline',
  'contentType': 'native',
  'variables': <String, dynamic>{},
};

Map<String, dynamic> variation(String id, List<Object?> contents) => {
  'campaignId': id,
  'experienceId': 'exp',
  'variationId': 'var',
  'decisionId': 'dec',
  'contents': contents,
};

void main() {
  setUp(() => ErrorReporter.disableNetworkForTests = true);
  final cases = <String, void Function(Map<String, dynamic>, Object?)>{
    'variables': (c, bad) => c['variables'] = bad,
    'products': (c, bad) => c['products'] = bad,
    'custom': (c, bad) => c['custom'] = bad,
    'frameUI': (c, bad) => c['variables'] = {'frameUI': bad},
    'container': (c, bad) => c['variables'] = {
      'frameUI': {'container': bad},
    },
    'container style': (c, bad) => c['variables'] = {
      'frameUI': {
        'container': {'style': bad},
      },
    },
    'container onClick': (c, bad) => c['variables'] = {
      'frameUI': {
        'container': {'onClick': bad},
      },
    },
    'element style': (c, bad) => c['variables'] = {
      'elements': [
        {'type': 'text', 'style': bad},
      ],
    },
    'element onClick': (c, bad) => c['variables'] = {
      'elements': [
        {'type': 'text', 'onClick': bad},
      ],
    },
    'event item': (c, bad) => c['events'] = [bad],
    'events': (c, bad) => c['events'] = bad,
    'onLoad': (c, bad) => c['variables'] = {'onLoad': bad},
  };
  for (final entry in cases.entries) {
    for (final bad in <Object>[
      'broken',
      42,
      true,
      <Object>[42],
    ]) {
      // Restoring unchecked content parsing must fail these tests: a bad
      // nested object must never discard valid siblings or another campaign.
      test(
        '${entry.key} rejects ${bad.runtimeType} only within its content',
        () {
          final malformed = content('bad');
          entry.value(malformed, bad);
          final response = ContentResponse.fromJson({
            'user': {'uid': 'u', 'ses': 's'},
            'data': [
              {
                'payload': [
                  variation('first', [
                    content('before'),
                    malformed,
                    content('after'),
                  ]),
                ],
              },
              {
                'payload': [
                  variation('second', [content('other')]),
                ],
              },
            ],
          });
          expect(response.data, hasLength(2));
          expect(
            response.data.first.payload.single.contents.map((c) => c.contentId),
            // Elements already recover locally by becoming unknown.
            entry.key.startsWith('element ') || entry.key == 'event item' || (entry.key == 'events' && bad is List)
                ? ['before', 'bad', 'after']
                : ['before', 'after'],
          );
          expect(
            response.data.last.payload.single.contents.single.contentId,
            'other',
          );
        },
      );
    }
  }

  test('non-object contents are skipped and an all-invalid list is empty', () {
    final response = ContentResponse.fromJson({
      'user': <String, dynamic>{},
      'data': [
        {
          'payload': [
            variation('empty', [null, 'bad', 4, false, <Object>[]]),
          ],
        },
        {
          'payload': [
            variation('valid', [content('ok')]),
          ],
        },
      ],
    });
    expect(response.data.first.payload.single.contents, isEmpty);
    expect(response.data.last.payload.single.contents.single.contentId, 'ok');
  });

  test('absent optional objects keep valid content', () {
    final valid = content('ok')
      ..addAll({'products': null, 'custom': null, 'events': null});
    final response = ContentResponse.fromJson({
      'user': <String, dynamic>{},
      'data': [
        {
          'payload': [
            variation('valid', [valid]),
          ],
        },
      ],
    });
    expect(response.data.single.payload.single.contents.single.contentId, 'ok');
  });
}
