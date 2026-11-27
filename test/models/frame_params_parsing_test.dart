import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/models/internal/frame_params.dart';
import 'package:gravity_sdk/src/models/internal/frame_ui.dart';

void main() {
  setUpAll(() => ErrorReporter.disableNetworkForTests = true);

  test('absentAndNullGiveNullDuration', () {
    for (final json in [
      <String, dynamic>{},
      {'duration': null},
    ]) {
      final params = FrameParams.fromJson(json);
      expect(params.duration, isNull);
      expect(params.durationInvalid, isFalse);
      expect(params.rawDurationType, isNull);
    }
    expect(FrameUI.fromJson({'container': <String, dynamic>{}}).params, isNull);
    expect(
      FrameUI.fromJson({
        'container': <String, dynamic>{},
        'params': null,
      }).params,
      isNull,
    );
  });

  test('integerAndFractionTruncate', () {
    for (final raw in [2, 2.75]) {
      final params = FrameParams.fromJson({'duration': raw});
      expect(params.duration, 2);
      expect(params.durationInvalid, isFalse);
      expect(params.rawDurationType, isNull);
    }
  });

  test('stringBoolListMapAreInvalidNotThrown', () {
    for (final entry in <Object, String>{
      'private-value': 'String',
      true: 'bool',
      <Object>[]: 'List',
      <String, dynamic>{}: 'Map',
    }.entries) {
      final params = FrameParams.fromJson({'duration': entry.key});
      expect(params.duration, isNull);
      expect(params.durationInvalid, isTrue);
      expect(params.rawDurationType, entry.value);
    }
  });

  test('paramsNotAnObjectIsIgnored', () {
    for (final entry in <Object, String>{
      'private-value': 'String',
      true: 'bool',
      2: 'num',
      <Object>[]: 'List',
    }.entries) {
      final frame = FrameUI.fromJson({
        'container': <String, dynamic>{},
        'params': entry.key,
      });
      expect(frame.params?.duration, isNull);
      expect(frame.params?.durationInvalid, isTrue);
      expect(frame.params?.rawDurationType, entry.value);
    }
  });

  test('nanAndInfinityAreInvalid', () {
    for (final raw in [double.nan, double.infinity, double.negativeInfinity]) {
      final params = FrameParams.fromJson({'duration': raw});
      expect(params.duration, isNull);
      expect(params.durationInvalid, isTrue);
      expect(params.rawDurationType, 'num');
    }
  });
}
