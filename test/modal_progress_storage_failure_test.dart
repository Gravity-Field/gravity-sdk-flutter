import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/inert_timer.dart';
import 'support/loopback_http_overrides.dart';

class _RefusingProgressPrefs extends Prefs {
  _RefusingProgressPrefs() : super.forTesting();
  bool refuse = false;

  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    if (refuse) throw StateError('storage unavailable');
    return super.writeOutboxEntry(key, json);
  }
}

void main() {
  late HttpServer server;
  final prefs = _RefusingProgressPrefs();
  final received = <String>[];
  final reports = <({String section, Map<String, dynamic> payload})>[];
  var refuseAfter = 1;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    Prefs.instance = prefs;
    ErrorReporter.disableNetworkForTests = true;
    ErrorReporter.sendOverride = (_) {};
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      received.add(request.uri.path);
      if (received.length == refuseAfter) prefs.refuse = true;
      request.response.statusCode = 204;
      await request.response.close();
    });
    await GravitySDK.instance.initialize(apiKey: 'local', section: 'storage');
  });
  tearDownAll(() => server.close(force: true));
  setUp(() async {
    prefs.refuse = false;
    await GravityRepo.instance.outbox.clearAllForTests();
    received.clear();
    reports.clear();
    ErrorReporter.observer = (section, payload) => reports.add((section: section, payload: payload));
  });
  tearDown(() {
    ErrorReporter.observer = null;
    prefs.refuse = false;
  });

  for (final (urlCount, failedWrite) in [(3, 1), (3, 3), (1, 1)]) {
    test('refused progress write after URL $failedWrite of $urlCount still acknowledges all URLs', () async {
      refuseAfter = failedWrite;
      final gate = InAppPresentationGate.instance;
      final scope = 'scope-$urlCount-$failedWrite';
      final request = gate.beginRequest('/before-$scope', IdentityVersion.current);
      final reservation = gate.reserve(scope, 'campaign', request)!;
      gate.visible(reservation);
      final paths = [for (var i = 1; i <= urlCount; i++) '/url-$i'];
      final prefix = 'http://127.0.0.1:${server.port}';
      await GravityRepo.instance.queueModalImpression(
        urls: paths.map((path) => '$prefix$path').toList(),
        scope: scope, campaignId: 'campaign', user: null,
        section: 'storage', apiKey: 'local', reservationToken: reservation.token,
      );
      expect(received, paths, reason: 'storage failure must not stop network delivery');
      expect(reports.any((r) => r.section == 'OutboxStore.write'), isTrue);
      expect(reports.where((r) => (r.payload['tags'] as Map?)?['outcome'] == 'rejected'), isEmpty);
      expect(gate.reserve(scope, 'campaign', request),
          isNull, reason: 'confirmed delivery acknowledges rather than rejects the opening');
      prefs.refuse = false;
      await GravityRepo.instance.outbox.flush();
      expect(received, paths, reason: 'recovery must not replay accepted URLs');
    });
  }
}
