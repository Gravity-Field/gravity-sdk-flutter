import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/api/content_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/gravity_sdk.dart';
import 'package:gravity_sdk/src/models/external/log_level.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _content(String id) => {
  'contentId': id,
  'deliveryMethod': 'inline',
  'contentType': 'native',
  'variables': <String, dynamic>{},
};

Map<String, dynamic> _variation(String id) => {
  'campaignId': id,
  'experienceId': 'exp',
  'variationId': 'var',
  'decisionId': 'dec',
  'contents': [_content(id)],
};

Map<String, dynamic> _campaign(String selector) => {
  'selector': selector,
  'payload': [_variation(selector)],
};

void main() {
  setUp(() {
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
  });

  final badVariations = <String, Object?>{
    'null entry': null,
    'string entry': 'private-server-value',
    'number entry': 42,
    'bool entry': false,
    'array entry': <Object>[],
    for (final field in [
      'campaignId',
      'experienceId',
      'variationId',
      'decisionId',
      'contents',
    ])
      'missing $field': _variation('bad')..remove(field),
    for (final value in <Object?>[
      null,
      42,
      true,
      <Object>[],
      <String, dynamic>{},
    ])
      'campaignId is $value': _variation('bad')..['campaignId'] = value,
    for (final value in <Object?>[
      null,
      'private-server-value',
      42,
      true,
      <String, dynamic>{},
    ])
      'contents is $value': _variation('bad')..['contents'] = value,
  };
  for (final entry in badVariations.entries) {
    test(
      'malformed variation ${entry.key} preserves sibling variations and campaigns',
      () {
        final response = ContentResponse.fromJson({
          'user': <String, dynamic>{},
          'data': [
            {
              'selector': 'first',
              'payload': [
                _variation('before'),
                entry.value,
                _variation('after'),
              ],
            },
            _campaign('other'),
          ],
        });
        expect(response.data.map((c) => c.selector), ['first', 'other']);
        expect(response.data.first.payload.map((v) => v.campaignId), [
          'before',
          'after',
        ]);
        expect(
          response.data.last.payload.single.contents.single.contentId,
          'other',
        );
      },
    );
  }

  final badCampaigns = <String, Object?>{
    'null entry': null,
    'string entry': 'private-server-value',
    'number entry': 42,
    'bool entry': true,
    'array entry': <Object>[],
    'missing payload': _campaign('bad')..remove('payload'),
    'non-string selector': _campaign('bad')..['selector'] = 42,
    for (final value in <Object?>[
      null,
      'private-server-value',
      42,
      false,
      <String, dynamic>{},
    ])
      'payload is $value': _campaign('bad')..['payload'] = value,
  };
  for (final entry in badCampaigns.entries) {
    test(
      'malformed campaign ${entry.key} preserves before and after campaigns',
      () {
        final response = ContentResponse.fromJson({
          'user': <String, dynamic>{},
          'data': [_campaign('before'), entry.value, _campaign('after')],
        });
        expect(response.data.map((c) => c.selector), ['before', 'after']);
        expect(
          response.data.last.payload.single.contents.single.contentId,
          'after',
        );
      },
    );
  }

  test('all-invalid lists remain empty at their own level', () {
    final response = ContentResponse.fromJson({
      'user': <String, dynamic>{},
      'data': [
        {
          'selector': 'empty',
          'payload': [null, 'bad', _variation('bad')..['contents'] = 'bad'],
        },
        _campaign('other'),
      ],
    });
    expect(response.data.first.payload, isEmpty);
    expect(response.data.last.payload.single.campaignId, 'other');
    expect(
      ContentResponse.fromJson({
        'user': <String, dynamic>{},
        'data': [null, 42],
      }).data,
      isEmpty,
    );
    expect(
      ContentResponse.fromJson({'user': <String, dynamic>{}}).data,
      isEmpty,
    );
    expect(
      ContentResponse.fromJson({
        'user': <String, dynamic>{},
        'data': null,
      }).data,
      isEmpty,
    );
  });

  test(
    'dropped units emit one local warning each without remote reports or server values',
    () async {
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.restoreUserId('diagnostic-uid');
      GravitySDK.instance.section = 'parse-test';
      LoggerManager.instance.configure(LogLevel.warn);
      final reports = <Map<String, dynamic>>[];
      ErrorReporter.sendOverride = reports.add;
      addTearDown(() {
        ErrorReporter.sendOverride = null;
        LoggerManager.instance.configure(LogLevel.none);
      });
      final logStart = talker.history.length;
      final response = ContentResponse.fromJson({
        'user': <String, dynamic>{},
        'data': [
          {
            'selector': 'good',
            'payload': [
              _variation('bad')
                ..['contents'] = [
                  _content('private-server-value')
                    ..['variables'] = 'private-server-value',
                  _content('survivor'),
                ],
              _variation('bad')..['contents'] = 'private-server-value',
            ],
          },
          {
            'selector': 'private-server-value',
            'payload': 'private-server-value',
          },
        ],
      });
      expect(
        response.data.single.payload.single.contents.single.contentId,
        'survivor',
      );
      final warnings = talker.history.skip(logStart).toList();
      expect(warnings, hasLength(3));
      expect(warnings.every((w) => w.logLevel?.name == 'warning'), isTrue);
      expect(
        warnings.map((w) => w.message).join(),
        isNot(contains('private-server-value')),
      );
      expect(reports, isEmpty);
    },
  );
}
