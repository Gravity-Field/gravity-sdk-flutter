import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:gravity_sdk/src/utils/snackbar_duration.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talker/talker.dart' as talker_lib;
import 'package:visibility_detector/visibility_detector.dart';

Map<String, dynamic> contentJson(Object? params, {String id = 'duration'}) => {
  'contentId': id,
  'deliveryMethod': 'snackbar',
  'templateSystemName': 'snackbar-1',
  'contentType': 'native',
  'step': 1,
  'variables': {
    'frameUI': {'container': <String, dynamic>{}, 'params': params},
    'elements': [
      {'type': 'text', 'text': 'Notification', 'style': <String, dynamic>{}},
    ],
  },
};

Campaign campaignWithContents(List<Map<String, dynamic>> contents) =>
    Campaign.fromJson({
      'payload': [
        {
          'campaignId': 'duration-campaign',
          'experienceId': 'e',
          'variationId': 'v',
          'decisionId': 'd',
          'contents': contents,
        },
      ],
    });

void main() {
  final sdk = GravitySDK.instance;
  final reports = <Map<String, dynamic>>[];
  final originalInterval = VisibilityDetectorController.instance.updateInterval;
  var now = DateTime(2050);

  CampaignContent content(Object? params, {String id = 'duration'}) =>
      CampaignContent.fromJson(contentJson(params, id: id));

  List<Map<String, dynamic>> durationReports() => reports
      .where(
        (report) =>
            (report['tags'] as Map)['section'] == 'FrameParams.fromJson',
      )
      .toList();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    await sdk.initialize(
      apiKey: 'test-key',
      section: 'duration',
      logLevel: LogLevel.none,
    );
    await SessionManager.instance.restoreUserId('test-uid');
  });
  setUp(() {
    now = now.add(const Duration(minutes: 5));
    Clock.now = () => now;
    reports.clear();
    ErrorReporter.sendOverride = reports.add;
    LoggerManager.instance.configure(LogLevel.warn);
    talker.configure(
      settings: talker_lib.TalkerSettings(useConsoleLogs: false),
    );
    talker.cleanHistory();
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });
  tearDown(() {
    Clock.now = DateTime.now;
    ErrorReporter.sendOverride = null;
    sdk.gravityEventCallback = null;
    VisibilityDetectorController.instance.updateInterval = originalInterval;
  });
  tearDownAll(() => OutboxDispatcher.lifecycleObserverEnabled = true);

  test('positiveDurationUsed', () {
    for (final (raw, expected) in [(1, 1), (2, 2), (2.75, 2), (15.99, 15)]) {
      expect(
        effectiveSnackbarDurationSeconds(content({'duration': raw})),
        expected,
      );
    }
    expect(reports, isEmpty);
    expect(talker.history, isEmpty);
  });

  test('absentIsFourWithoutReport', () {
    for (final params in [
      null,
      <String, dynamic>{},
      {'duration': null},
    ]) {
      expect(effectiveSnackbarDurationSeconds(content(params)), 4);
    }
    final withoutFrame = CampaignContent.fromJson({
      'contentId': 'no-frame',
      'deliveryMethod': 'snackbar',
      'contentType': 'native',
    });
    expect(effectiveSnackbarDurationSeconds(withoutFrame), 4);
    expect(reports, isEmpty);
    expect(talker.history, isEmpty);
  });

  test('zeroNegativeAndHalfAreFourWithWarning', () {
    for (final raw in [0, -2, 0.5]) {
      final id = 'nonpositive-$raw';
      expect(
        effectiveSnackbarDurationSeconds(content({'duration': raw}, id: id)),
        4,
      );
      final report = reports.last;
      expect(report['level'], 'warning');
      expect(report['tags'], {
        'section': 'FrameParams.fromJson',
        'category': 'parsing',
      });
      expect(
        report['message'],
        'Invalid snackbar duration (number) for content $id; using 4 s',
      );
      expect(report['extra'], isEmpty);
      expect(talker.history.last.message, report['message']);
      expect(talker.history.last.logLevel, talker_lib.LogLevel.warning);
    }
    expect(reports, hasLength(3));
  });

  test('stringIsFourWithWarningWithoutRawValue', () {
    const privateValue = 'private-duration-value';
    final json = contentJson({'duration': privateValue}, id: 'string-content');
    (json['variables'] as Map)['privateBody'] = 'private-content-body';
    expect(effectiveSnackbarDurationSeconds(CampaignContent.fromJson(json)), 4);
    expect(reports, hasLength(1));
    expect(reports.single['level'], 'warning');
    expect(reports.single['tags'], {
      'section': 'FrameParams.fromJson',
      'category': 'parsing',
    });
    expect(
      reports.single['message'],
      'Invalid snackbar duration (string) for content string-content; using 4 s',
    );
    expect(reports.toString(), isNot(contains(privateValue)));
    expect(reports.toString(), isNot(contains('private-content-body')));
    expect(talker.history.single.message, reports.single['message']);
    expect(talker.history.single.logLevel, talker_lib.LogLevel.warning);
  });

  test('invalidTypesWarnWithoutRejectingContent', () {
    for (final (raw, type) in <(Object, String)>[
      (true, 'boolean'),
      (<Object>[], 'array'),
      (<String, dynamic>{}, 'object'),
      (double.nan, 'number'),
      (double.infinity, 'number'),
      (double.negativeInfinity, 'number'),
    ]) {
      expect(
        effectiveSnackbarDurationSeconds(
          content({'duration': raw}, id: 'invalid-$raw'),
        ),
        4,
      );
      expect(
        reports.last['message'],
        'Invalid snackbar duration ($type) for content invalid-$raw; using 4 s',
      );
      expect(reports.last['level'], 'warning');
    }
    expect(reports, hasLength(6));
  });

  test('malformedParamsWarnWithOnlyTheJsonType', () {
    for (final (raw, type) in <(Object, String)>[
      ('private-params', 'string'),
      (2, 'number'),
      (<Object>[], 'array'),
    ]) {
      expect(
        effectiveSnackbarDurationSeconds(content(raw, id: 'params-$type')),
        4,
      );
      expect(
        reports.last['message'],
        'Invalid snackbar duration ($type) for content params-$type; using 4 s',
      );
    }
    expect(reports, hasLength(3));
    expect(reports.toString(), isNot(contains('private-params')));
  });

  test('invalidDurationsInOneResponseUseExistingMessageDeduplication', () {
    final data = campaignWithContents([
      contentJson({'duration': 'private-first'}, id: 'same-id'),
      contentJson({'duration': 'private-second'}, id: 'same-id'),
      contentJson({'duration': 'private-third'}, id: 'other-id'),
    ]);
    expect(
      reports,
      isEmpty,
      reason: 'only the snackbar duration resolver reports',
    );
    for (final entry in data.payload.first.contents) {
      expect(effectiveSnackbarDurationSeconds(entry), 4);
      expect(effectiveSnackbarDurationSeconds(entry), 4);
    }
    expect(reports, hasLength(2));
    expect(reports.map((report) => report['message']).toSet(), hasLength(2));
    expect(reports.toString(), isNot(contains('private-')));
  });

  test('hugeFiniteDurationsCannotOverflowTheTimer', () {
    for (final raw in [1e300, 9223372036854775807]) {
      final seconds = effectiveSnackbarDurationSeconds(
        content({'duration': raw}),
      );
      expect(seconds, 2147483647);
      expect(Duration(seconds: seconds).isNegative, isFalse);
    }
    expect(reports, isEmpty);
  });

  for (final (label, params, expectedSeconds) in <(String, Object, int)>[
    ('positive', {'duration': 2}, 2),
    ('zero', {'duration': 0}, 4),
    ('negative', {'duration': -2}, 4),
    ('half', {'duration': 0.5}, 4),
    ('string', {'duration': 'private-value'}, 4),
    ('bool', {'duration': true}, 4),
    ('list', {'duration': <Object>[]}, 4),
    ('map', {'duration': <String, dynamic>{}}, 4),
    ('nan', {'duration': double.nan}, 4),
    ('infinity', {'duration': double.infinity}, 4),
    ('params-string', 'private-params', 4),
    ('params-number', 2, 4),
    ('params-list', <Object>[], 4),
  ]) {
    final name = label == 'positive'
        ? 'snackbarUsesPositiveBackendDurationThroughSdk'
        : 'snackbarStaysOpenForFourSecondsOnInvalidDuration ($label)';
    testWidgets(name, (tester) async {
      final data = campaignWithContents([contentJson(params)]);
      final events = <TrackingEvent>[];
      sdk.gravityEventCallback = events.add;
      final inline = CampaignContent.fromJson({
        'contentId': 'inline',
        'deliveryMethod': 'inline',
        'contentType': 'native',
      });
      late BuildContext host;
      await tester.pumpWidget(
        MaterialApp(
          // openStep presents from the Navigator context; an outer overlay
          // keeps this harness focused on duration rather than placement.
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) {
                host = context;
                return const Scaffold();
              },
            ),
          ),
        ),
      );

      sdk.openStep(
        context: host,
        onClick: OnClick(action: Action.openStep, step: 1),
        currentContent: inline,
        campaign: data,
      );
      await tester.pump();
      await tester.pump();
      expect(reports.where((report) => report['level'] == 'error'), isEmpty);
      expect(find.text('Notification'), findsOneWidget);
      await tester.pump(
        expectedSeconds == 2
            ? const Duration(milliseconds: 1500)
            : const Duration(seconds: 3),
      );
      expect(find.text('Notification'), findsOneWidget);
      await tester.pump(
        expectedSeconds == 2
            ? const Duration(milliseconds: 500)
            : const Duration(seconds: 2),
      );
      await tester.pumpAndSettle();
      expect(find.text('Notification'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(events.whereType<ContentImpressionEvent>(), hasLength(1));
      expect(events.whereType<ContentCloseEvent>(), hasLength(1));
      expect(durationReports(), hasLength(label == 'positive' ? 0 : 1));
      expect(reports.where((report) => report['level'] == 'error'), isEmpty);
      await tester.pump(const Duration(seconds: 5));
      expect(events.whereType<ContentCloseEvent>(), hasLength(1));
    });
  }
}
