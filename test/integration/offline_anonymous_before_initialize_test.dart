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
    'restore before initialize durably closes the persisted anonymous lifetime',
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
            eventLifetime: 'before-init-lifetime',
          ).toJson(),
        ]),
      });
      await Prefs.instance.setUserIdentity(null, 'before-init-lifetime');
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
      await sdk.restoreUserId('later-uid');
      await sdk.initialize(apiKey: 'key', section: 'section');
      sdk.setOptions(offlineQueue: const OfflineQueueSettings());
      await sdk.flushQueue();
      expect(requests.single['user'], isEmpty);
      expect(await sdk.getUserId(), 'later-uid');
      expect(
        await Prefs.instance.getUserId(),
        'later-uid',
      );
    },
  );
}
