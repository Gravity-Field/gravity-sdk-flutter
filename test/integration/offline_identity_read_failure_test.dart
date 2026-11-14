import 'dart:async';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

class _UnreadableStore extends InMemorySharedPreferencesStore {
  _UnreadableStore() : super.empty();
  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) => Future.error(StateError('prefs read failed'));
}

void main() {
  test(
    'failed event snapshot is contained without an uncaught lifetime error',
    () async {
      LoggerManager.instance.initDefault();
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = _UnreadableStore();
      ErrorReporter.disableNetworkForTests = true;
      final uncaught = <Object>[];
      final done = Completer<void>();
      runZonedGuarded(() async {
        try {
          await expectLater(
            GravityRepo.instance.event(
              options: const Options(),
              events: [CustomEvent(type: 'custom-v1', name: 'unreadable')],
              pageContext: const PageContext(
                type: ContextType.other,
                data: [],
                location: '/read-failure',
              ),
            ),
            throwsStateError,
          );
          // Drain the serialized lifetime step and its completion handlers.
          await SessionManager.instance.captureEventLifetime(
            Future.value(null),
          );
          done.complete();
        } catch (e, s) {
          done.completeError(e, s);
        }
      }, (e, _) => uncaught.add(e));
      await done.future;
      expect(uncaught, isEmpty);
      expect(SessionManager.instance.isInitializing, isFalse);
    },
  );
}
