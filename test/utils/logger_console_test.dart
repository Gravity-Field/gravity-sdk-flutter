import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:talker/talker.dart' show TalkerData;

/// flutter_test_config.dart turns console output of the SDK logger off for
/// the whole suite. Tests still observe every log line through the stream
/// and history; only the printing to the test output is gone.
void main() {
  late bool saved;

  setUp(() => saved = LoggerManager.consoleLogsEnabled);
  tearDown(() {
    LoggerManager.consoleLogsEnabled = saved;
    LoggerManager.instance.configure(LogLevel.none);
  });

  test('the suite runs with console output of the SDK logger off', () {
    expect(LoggerManager.consoleLogsEnabled, isFalse);
  });

  for (final configure in <String, void Function()>{
    'initDefault': LoggerManager.instance.initDefault,
    'configure(debug)': () => LoggerManager.instance.configure(LogLevel.debug),
  }.entries) {
    test('${configure.key} keeps console output off but still logs', () async {
      LoggerManager.consoleLogsEnabled = false;
      configure.value();
      final talker = LoggerManager.instance.talker;
      final seen = <TalkerData>[];
      final subscription = talker.stream.listen(seen.add);

      talker.warning('silenced line');
      await Future<void>.delayed(Duration.zero);
      await subscription.cancel();

      expect(talker.settings.useConsoleLogs, isFalse);
      expect(seen.map((d) => d.message), contains('silenced line'));
      expect(talker.history.map((d) => d.message), contains('silenced line'));
    });

    test('${configure.key} prints again once a test turns it back on', () {
      LoggerManager.consoleLogsEnabled = true;
      configure.value();

      expect(LoggerManager.instance.talker.settings.useConsoleLogs, isTrue);
    });
  }
}
