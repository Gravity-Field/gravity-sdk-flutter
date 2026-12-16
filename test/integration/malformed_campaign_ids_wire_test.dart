import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final malformed = <Object?>[
    {'campaignId': 17},
    {'campaignId': 'bad-trigger', 'trigger': false},
    {'campaignId': 'bad-trigger-map', 'trigger': <String, dynamic>{}},
    null,
    false,
    42,
    'campaign',
    <Object?>[],
  ];
  Map<String, dynamic> response(Object? bad) => {
    'user': {'uid': 'server-user', 'ses': 'server-session'},
    'campaigns': [
      {'campaignId': 'first', 'priority': 7, 'delayTime': 13},
      bad,
      {'campaignId': 'last', 'trigger': 'trigger', 'priority': 2},
    ],
  };

  for (var i = 0; i < malformed.length; i++) {
    test('malformed campaign entry $i preserves valid siblings', () {
      final parsed = CampaignIdsResponse.fromJson(response(malformed[i]));
      expect(parsed.campaigns.map((e) => e.campaignId), ['first', 'last']);
      expect(parsed.campaigns.first.priority, 7);
      expect(parsed.campaigns.first.delayTime, 13);
      expect(parsed.campaigns.last.trigger, 'trigger');
      expect(parsed.user.uid, 'server-user');
    });
  }

  for (final operation in ['visit', 'event', 'visit then choose']) {
    test(
      '$operation preserves session and only selects healthy campaigns',
      () async {
        SharedPreferences.setMockInitialValues({});
        PackageInfo.setMockInitialValues(
          appName: 'test',
          packageName: 'test',
          version: '1',
          buildNumber: '1',
          buildSignature: '',
        );
        ErrorReporter.disableNetworkForTests = true;
        OutboxDispatcher.lifecycleObserverEnabled = false;
        DeviceUtils.instance.debugDevice = const Device(
          userAgent: 'malformed-wire',
          id: 'malformed-device',
        );
        final paths = <String>[];
        final choices = <String>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          paths.add(request.uri.path);
          request.response.headers.contentType = ContentType.json;
          if (request.uri.path == '/choose') {
            choices.addAll(
              (body['data'] as List).map(
                (item) => item['campaignId'] as String,
              ),
            );
            request.response.write(
              jsonEncode({
                'user': {'uid': 'server-user', 'ses': 'server-session'},
                'data': [
                  {
                    'payload': [
                      {
                        'campaignId': 'first',
                        'experienceId': 'exp',
                        'variationId': 'v',
                        'decisionId': 'd',
                        'contents': [
                          {
                            'contentId': 'healthy-content',
                            'deliveryMethod': 'json',
                            'contentType': 'native',
                            'variables': <String, dynamic>{},
                          },
                        ],
                      },
                    ],
                  },
                ],
              }),
            );
          } else {
            request.response.write(
              jsonEncode({
                ...response(null),
                'campaigns': [
                  {'campaignId': 'first'},
                  ...malformed,
                  {'campaignId': 'last'},
                ],
              }),
            );
          }
          await request.response.close();
        });
        final sdk = GravitySDK.instance;
        sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
        await sdk.initialize(apiKey: 'test', section: 'test');
        await sdk.resetUser();
        const context = PageContext(
          type: ContextType.other,
          data: [],
          location: '/test',
        );
        if (operation == 'visit then choose') {
          final result = await sdk.trackViewNoShow(pageContext: context);
          expect(
            result!.data.data.single.payload.single.contents.single.contentId,
            'healthy-content',
          );
          expect(paths, ['/visit', '/choose']);
          expect(choices, ['first']);
        } else {
          final repo = GravityRepo.instance;
          final parsed = operation == 'visit'
              ? await repo.visit(pageContext: context, options: const Options())
              : await repo.event(
                  events: [CustomEvent(type: 'custom', name: 'test')],
                  pageContext: context,
                  options: const Options(),
                );
          expect(parsed.campaigns.map((e) => e.campaignId), ['first', 'last']);
          expect(parsed.user.uid, 'server-user');
          expect(parsed.user.ses, 'server-session');
          expect(paths, ['/$operation']);
        }
        expect(SessionManager.instance.userId, 'server-user');
        expect(SessionManager.instance.sessionId, 'server-session');
      },
    );
  }
}
