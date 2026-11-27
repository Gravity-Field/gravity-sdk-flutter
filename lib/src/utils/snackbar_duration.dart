import '../data/error_reporting/error_reporter.dart';
import '../models/internal/campaign_content.dart';
import 'logger.dart';

const _defaultDurationSeconds = 4;
// About 68 years, safely below Duration's int64 microsecond overflow bound.
const _maxDurationSeconds = 2147483647;

int effectiveSnackbarDurationSeconds(CampaignContent content) {
  final params = content.variables.frameUI?.params;
  final duration = params?.duration;
  if (params?.durationInvalid == true || (duration != null && duration <= 0)) {
    final rawType = params!.durationInvalid
        ? params.rawDurationType ?? 'unknown'
        : 'num';
    final type = switch (rawType) {
      'String' => 'string',
      'bool' => 'boolean',
      'List' => 'array',
      'Map' => 'object',
      'num' => 'number',
      _ => 'unknown',
    };
    final message =
        'Invalid snackbar duration ($type) for content ${content.contentId}; using 4 s';
    if (LoggerManager.instance.isInitialized) talker.warning(message);
    ErrorReporter.instance.report(
      message: message,
      level: 'warning',
      section: 'FrameParams.fromJson',
      tags: {'category': 'parsing'},
    );
    return _defaultDurationSeconds;
  }
  if (duration == null) return _defaultDurationSeconds;
  return duration > _maxDurationSeconds ? _maxDurationSeconds : duration;
}
