import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await SessionManager.instance.restoreUserId('diagnostic-test');
  });
  test('throwing identity listener is diagnosed without its payload', () {
    ErrorReporter.disableNetworkForTests = true;
    final reports = <Map<String, dynamic>>[];
    ErrorReporter.sendOverride = (_) {};
    ErrorReporter.observer = (section, payload) { if (section == 'IdentityVersion.bump') reports.add(payload); };
    void broken() => throw StateError('sensitive-listener-value');
    IdentityVersion.addListener(broken);
    addTearDown(() {
      IdentityVersion.removeListener(broken);
      ErrorReporter.observer = null;
      ErrorReporter.sendOverride = null;
    });
    IdentityVersion.bump();
    expect(reports, hasLength(1));
    expect(reports.single.toString(), isNot(contains('sensitive-listener-value')));
  });
  test('identity notification continues after a throwing listener', () {
    var notified = false;
    void broken() => throw StateError('listener failed');
    void later() => notified = true;
    IdentityVersion.addListener(broken);
    IdentityVersion.addListener(later);
    addTearDown(() {
      IdentityVersion.removeListener(broken);
      IdentityVersion.removeListener(later);
    });
    expect(IdentityVersion.bump, returnsNormally);
    expect(notified, isTrue);
  });
}
