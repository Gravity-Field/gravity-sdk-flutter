import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../support/loopback_http_overrides.dart';

void main() {
  final interval = VisibilityDetectorController.instance.updateInterval;
  final events = <TrackingEvent>[];
  final tracking = <String>[];
  late HttpServer server;
  var loads = 0;
  var requests = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(appName: 'inline', packageName: 'test.inline', version: '1', buildNumber: '1', buildSignature: '');
    DeviceUtils.instance.debugDevice = const Device(userAgent: 'inline', id: 'inline');
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        tracking.add(request.uri.path);
        request.response.statusCode = 204;
      } else {
        await utf8.decoder.bind(request).join();
        requests++;
        final prefix = 'http://127.0.0.1:${server.port}';
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'user': {'uid': 'inline', 'ses': 'session'},
          'data': [{
            'selector': 'slot',
            'payload': [{
              'campaignId': 'inline', 'experienceId': 'e', 'variationId': 'v', 'decisionId': 'd',
              'contents': [for (final placeholder in [null, '/first', '/second']) {
                'placeholderId': placeholder, 'contentId': placeholder ?? 'default', 'contentType': 'native', 'deliveryMethod': 'inline',
                'variables': {
                  'frameUI': {'container': {'style': {'size': {'height': 60}}}},
                  'elements': [{'type': 'text', 'text': 'inline', 'style': <String, dynamic>{}}],
                  'onImpression': {'action': 'impression'},
                  'onVisibleImpression': {'action': 'visible_impression'},
                },
                'events': [
                  {'type': 'impression', 'urls': ['$prefix/imp']},
                  {'type': 'visible_impression', 'urls': ['$prefix/vis']},
                ],
              }],
            }],
          }],
        }));
      }
      await request.response.close();
    });
    await GravitySDK.instance.initialize(apiKey: 'local', section: 'inline', gravityEventCallback: events.add);
    GravitySDK.instance.setUser('inline', 'session');
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  tearDownAll(() => server.close(force: true));

  for (final values in [['/first', '/second'], [null, '/second'], ['/first', null]]) {
    final first = values[0];
    final second = values[1];
    testWidgets('default detector interval counts each placeholder $first to $second load once through remount and scroll', (tester) async {
      expect(interval, const Duration(milliseconds: 500));
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      events.clear();
      tracking.clear();
      loads = 0;
      requests = 0;
      Future<void> drive(bool Function() done) async {
        for (var i = 0; i < 150 && !done(); i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(done(), isTrue);
      }
      Future<void> mount(String? value, {bool constrained = false}) => tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SizedBox(height: 160, child: SingleChildScrollView(
          controller: scroll,
          child: Column(children: [
            GravityInlineWidget(
              key: const ValueKey('inline'), selector: 'slot',
              placeholderId: value,
              pageContext: PageContext(type: ContextType.other, data: const [], location: '/inline'),
              width: constrained ? 320 : null,
              onLoaded: () => loads++,
            ),
            const SizedBox(height: 600),
          ]),
        ))),
      ));
      await mount(first);
      await drive(() => loads == 1);
      await tester.pump(interval);
      await drive(() => tracking.where((u) => u == '/vis').length == 1);
      await mount(second);
      await drive(() => loads == 2);
      expect(tester.widget<InlineContent>(find.byType(InlineContent)).content.placeholderId, second);
      await tester.pump(interval);
      expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(2));
      await drive(() => tracking.where((u) => u == '/vis').length == 2);
      final previous = tester.state(find.byType(InlineContent));
      await mount(second, constrained: true);
      expect(identical(previous, tester.state(find.byType(InlineContent))), isFalse);
      await tester.pump(interval);
      scroll.jumpTo(300);
      await tester.pump(interval);
      scroll.jumpTo(0);
      await tester.pump(interval);
      await mount(second);
      await tester.pump(interval);
      expect(loads, 2);
      expect(requests, 2);
      expect(events.whereType<ContentImpressionEvent>(), hasLength(2));
      expect(events.whereType<ContentVisibleImpressionEvent>(), hasLength(2));
      await drive(() => tracking.where((u) => u == '/imp').length == 2);
      expect(tracking.where((u) => u == '/vis'), hasLength(2));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(interval);
      // Let loopback responses finish so their request deadlines are cancelled.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
    });
  }
}
