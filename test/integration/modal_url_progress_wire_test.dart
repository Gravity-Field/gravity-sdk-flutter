import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/loopback_http_overrides.dart';

void main() {
  late HttpServer server;
  final received = <String>[];
  var failSecond = true;
  var switchKey = false;
  var loseResponse = false;
  final sdk = GravitySDK.instance;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    OutboxDispatcher.lifecycleObserverEnabled = false;
    OutboxDispatcher.timerFactory = (_, _) => InertTimer();
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      received.add(request.uri.path);
      if (loseResponse && request.uri.path == '/second') {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      if (switchKey && request.uri.path == '/first') {
        await sdk.initialize(apiKey: 'other', section: 'section');
      }
      request.response.statusCode =
          failSecond && request.uri.path == '/second' ? 500 : 200;
      request.response.write('ok');
      await request.response.close();
    });
  });
  tearDownAll(() => server.close(force: true));

  for (final mode in ['server', 'namespace', 'ambiguous']) {
    test('accepted URLs survive retry and reload; $mode', () async {
      final changeNamespace = mode == 'namespace';
      await sdk.initialize(apiKey: 'original', section: 'section');
      final repo = GravityRepo.instance;
      repo.outbox.didChangeAppLifecycleState(AppLifecycleState.paused);
      received.clear();
      switchKey = changeNamespace;
      failSecond = !changeNamespace;
      loseResponse = mode == 'ambiguous';
      final prefix = 'http://127.0.0.1:${server.port}';
      await repo.queueModalImpression(
        urls: ['$prefix/first', '$prefix/second'],
        scope: 'section/user', campaignId: 'campaign', user: null,
        section: 'section', apiKey: 'original',
      );
      expect(received, changeNamespace ? ['/first'] : ['/first', '/second']);
      final store = OutboxStore(prefs: Prefs.forTesting());
      await store.load();
      final entry = store.snapshot().last;
      expect(entry.body?['nextUrlIndex'], 1, reason: 'accepted prefix is durable');
      switchKey = false;
      failSecond = false;
      loseResponse = false;
      if (changeNamespace) {
        await sdk.initialize(apiKey: 'original', section: 'section');
        await repo.outbox.flush();
      } else {
        await repo.sendOutboxEntry(entry);
      }
      expect(received.where((p) => p == '/first'), hasLength(1));
      expect(received.last, '/second');
      expect(received.where((p) => p == '/second'), hasLength(changeNamespace ? 1 : 2),
          reason: 'uncertain or failed URL keeps its retry meaning');
      await repo.outbox.complete(entry.id, sentAt: DateTime.now(), isEvent: false);

      // A pre-cursor record still loads and starts with the first URL.
      final legacy = OutboxEntry.fromJson({
        ...entry.toJson(),
        'id': 'legacy-$mode',
        'body': {...entry.body!}..remove('nextUrlIndex'),
      })!;
      received.clear();
      await repo.sendOutboxEntry(legacy);
      expect(received, ['/first', '/second']);
    });
  }
}
