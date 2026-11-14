import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'a custom user set before initialization prevents binding a loaded anonymous event',
    () async {
      final body = <String, dynamic>{
        'sec': 'section',
        'user': <String, dynamic>{},
        'data': <Object>[],
      };
      SharedPreferences.setMockInitialValues({
        'gravity_outbox': jsonEncode([
          OutboxEntry(
            id: 'persisted',
            kind: OutboxKind.event,
            createdAt: DateTime.now().toUtc(),
            body: body,
            eventLifetime: 'restart-lifetime',
            anonymousGeneration: 43,
          ).toJson(),
        ]),
        'gravity_user_id': 'same-lifetime-uid',
      });
      await Prefs.instance.setUserIdentity(
        'same-lifetime-uid',
        'restart-lifetime',
      );
      ErrorReporter.disableNetworkForTests = true;
      OutboxDispatcher.lifecycleObserverEnabled = false;
      final requests = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>,
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'user': {'uid': 'ignored-response', 'ses': 'ignored-session'},
            'campaigns': <Object>[],
            'data': <Object>[],
          }),
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final sdk = GravitySDK.instance;
      sdk.setOptions(
        proxyUrl: 'http://127.0.0.1:${server.port}',
        offlineQueue: const OfflineQueueSettings(enabled: false),
      );

      sdk.setUser('new-custom', 'session');
      await sdk.initialize(apiKey: 'key', section: 'section');
      sdk.setOptions(offlineQueue: const OfflineQueueSettings());
      await sdk.flushQueue();
      expect(requests.single['user'], isEmpty);
      expect(await sdk.getUserId(), 'same-lifetime-uid');
      expect(
        await Prefs.instance.getUserId(),
        'same-lifetime-uid',
      );
    },
  );
}
