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
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/inert_timer.dart';
import '../support/loopback_http_overrides.dart';

void main() {
  late HttpServer server;
  final received = <String>[];
  var failSecond = true;
  var switchKey = false;
  var loseResponse = false;
  var failFirstStatus = 0;
  var rejectAll = false;
  final sdk = GravitySDK.instance;

  Future<void> restoreDiskEntry(OutboxEntry entry) async {
    final outbox = GravityRepo.instance.outbox;
    await outbox.discard(entry.id);
    expect(outbox.snapshot.where((current) => current.id == entry.id), isEmpty);
    expect(await outbox.enqueue(entry), isTrue);
  }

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
          rejectAll ? 400 :
          failFirstStatus != 0 && request.uri.path == '/first' ? failFirstStatus :
          failSecond && request.uri.path == '/second' ? 500 : 200;
      request.response.write('ok');
      await request.response.close();
    });
  });
  tearDownAll(() => server.close(force: true));
  tearDown(() {
    failFirstStatus = 0;
    failSecond = false;
    rejectAll = false;
    switchKey = false;
    loseResponse = false;
  });

  test('all permanently rejected WRIMP URLs release without acknowledging', () async {
    await sdk.initialize(apiKey: 'original', section: 'section');
    final repo = GravityRepo.instance;
    repo.outbox.didChangeAppLifecycleState(AppLifecycleState.paused);
    received.clear();
    rejectAll = true;
    final gate = InAppPresentationGate.instance;
    final request = gate.currentRequest(IdentityVersion.current);
    final reservation = gate.reserve('reject-scope', 'reject-campaign', request)!;
    final concurrent = gate.currentRequest(IdentityVersion.current);
    final prefix = 'http://127.0.0.1:${server.port}';
    await repo.queueModalImpression(urls: ['$prefix/first', '$prefix/second'],
      scope: 'reject-scope', campaignId: 'reject-campaign', user: null,
      section: 'section', apiKey: 'original', reservationToken: reservation.token);
    expect(received, ['/first', '/second']);
    expect(repo.outbox.snapshot, isEmpty);
    final retry = gate.reserve('reject-scope', 'reject-campaign', concurrent);
    expect(retry, isNotNull, reason: 'rejection must not stale concurrent choose responses');
    if (retry != null) gate.cancel(retry);
  });

  for (final status in [400, 500]) {
    test('independent WRIMP URLs continue after first URL HTTP $status', () async {
      await sdk.initialize(apiKey: 'original', section: 'section');
      final repo = GravityRepo.instance;
      repo.outbox.didChangeAppLifecycleState(AppLifecycleState.paused);
      received.clear();
      switchKey = false;
      failSecond = false;
      loseResponse = false;
      failFirstStatus = status;
      final prefix = 'http://127.0.0.1:${server.port}';
      await repo.queueModalImpression(
        urls: ['$prefix/first', '$prefix/second'], scope: 'section/user',
        campaignId: 'independent-$status', user: null, section: 'section', apiKey: 'original',
      );
      expect(received, ['/first', '/second']);
      if (status == 500) {
        final store = OutboxStore(prefs: Prefs.forTesting());
        await store.load();
        final entry = store.snapshot().single;
        await restoreDiskEntry(entry);
        failFirstStatus = 0;
        await repo.sendOutboxEntry(entry);
        expect(received, ['/first', '/second', '/first']);
        await repo.outbox.complete(entry.id, sentAt: DateTime.now(), isEvent: false);
      } else {
        expect(repo.outbox.snapshot, isEmpty);
      }
      failFirstStatus = 0;
    });
  }

  test('rejected and delivered WRIMP URLs stay completed while another URL retries', () async {
    await sdk.initialize(apiKey: 'original', section: 'section');
    final repo = GravityRepo.instance;
    repo.outbox.didChangeAppLifecycleState(AppLifecycleState.paused);
    received.clear();
    switchKey = false;
    loseResponse = false;
    failFirstStatus = 400;
    failSecond = true;
    final prefix = 'http://127.0.0.1:${server.port}';
    await repo.queueModalImpression(
      urls: ['$prefix/first', '$prefix/second', '$prefix/third'], scope: 'section/user',
      campaignId: 'mixed', user: null, section: 'section', apiKey: 'original',
    );
    expect(received, ['/first', '/second', '/third']);
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    final entry = store.snapshot().single;
    await restoreDiskEntry(entry);
    failFirstStatus = 0;
    failSecond = false;
    await repo.sendOutboxEntry(entry);
    expect(received, ['/first', '/second', '/third', '/second']);
    await repo.outbox.complete(entry.id, sentAt: DateTime.now(), isEvent: false);
  });

  test('a host that does not answer is asked once per attempt', () async {
    await sdk.initialize(apiKey: 'original', section: 'section');
    final repo = GravityRepo.instance;
    repo.outbox.didChangeAppLifecycleState(AppLifecycleState.paused);
    received.clear();
    loseResponse = true;
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    final reached = <String>[];
    other.listen((request) async {
      reached.add(request.uri.path);
      await request.response.close();
    });
    final prefix = 'http://127.0.0.1:${server.port}';
    await repo.queueModalImpression(
      urls: ['$prefix/first', '$prefix/second', '$prefix/third', 'http://127.0.0.1:${other.port}/other', '$prefix/fourth'],
      scope: 'section/user', campaignId: 'unreachable', user: null, section: 'section', apiKey: 'original',
    );
    expect(received, ['/first', '/second']);
    expect(reached, ['/other']);
    final store = OutboxStore(prefs: Prefs.forTesting());
    await store.load();
    final entry = store.snapshot().last;
    await restoreDiskEntry(entry);
    loseResponse = false;
    await repo.sendOutboxEntry(entry);
    expect(received, ['/first', '/second', '/second', '/third', '/fourth']);
    expect(reached, ['/other']);
    await repo.outbox.complete(entry.id, sentAt: DateTime.now(), isEvent: false);
  });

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
      await restoreDiskEntry(entry);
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
        'body': {...entry.body!}..remove('nextUrlIndex')..remove('completedUrlIndexes')..remove('hasDeliveredUrl'),
      })!;
      received.clear();
      await repo.sendOutboxEntry(legacy);
      expect(received, ['/first', '/second']);
    });
  }
}
