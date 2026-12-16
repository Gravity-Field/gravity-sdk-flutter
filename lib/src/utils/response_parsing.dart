import 'logger.dart';

/// Isolates malformed entries at their own level of a choose response.
List<T> parseResponseEntries<T>(
  List<dynamic> entries,
  T Function(Map<String, dynamic>) parse, {
  required String unit,
}) {
  final parsed = <T>[];
  for (final entry in entries) {
    try {
      parsed.add(parse(entry as Map<String, dynamic>));
    } catch (_) {
      if (LoggerManager.instance.isInitialized) {
        talker.warning('Skipping malformed $unit');
      }
    }
  }
  return parsed;
}
