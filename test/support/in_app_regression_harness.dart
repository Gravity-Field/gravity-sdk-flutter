import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'loopback_http_overrides.dart';

final sdk = GravitySDK.instance;
late HttpServer server;
final chosen = <String>[];
final contents = <String, List<Map<String, dynamic>>>{}; // id or selector
final selectors = <String, String>{}; // campaign -> selector
var campaigns = <Map<String, dynamic>>[];
final chooseGate = <String, Completer<void>>{};
var serial = 0;

Map<String, dynamic> c(
  String id, {
  String method = 'modal',
  int? step,
  List<Map<String, dynamic>>? elements,
  int duration = 30,
}) => {
  'contentId': id,
  'contentType': 'native',
  'deliveryMethod': method,
  'step': step,
  if (method == 'snackbar') 'templateSystemName': 'snackbar-1',
  'variables': {
    'frameUI': {
      'container': {'style': <String, dynamic>{}},
      'params': {'duration': duration},
    },
    'onLoad': {'action': 'load'},
    'onImpression': {'action': 'impression'},
    'onClose': {'action': 'close'},
    'elements':
        elements ??
        [
          {
            'type': 'text',
            'text': id,
            'style': {'fontSize': 16},
          },
        ],
  },
  'events': [
    for (final t in ['load', 'impression', 'close']) {'type': t, 'urls': []},
  ],
};
Map<String, dynamic> stepText(String text, int step) => {
  'type': 'text',
  'text': text,
  'style': {'fontSize': 16},
  'onClick': {'action': 'open_step', 'step': step, 'closeOnClick': false},
};

void setUpHarness() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'a',
      packageName: 'a',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'test',
      id: 'test',
    );
    Api.retryDelays = const [];
    GravityRepo.chooseBatchDelay = Duration.zero;
    OutboxDispatcher.lifecycleObserverEnabled = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      r.response.persistentConnection = false;
      if (r.method == 'GET') {
        await r.response.close();
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>;
      r.response.headers.contentType = ContentType.json;
      final user = {'uid': 'uid-$serial', 'ses': 'ses-$serial'};
      if (r.uri.path != '/choose') {
        r.response.write(jsonEncode({'user': user, 'campaigns': campaigns}));
      } else {
        final data = (body['data'] as List).cast<Map<String, dynamic>>();
        final out = [];
        for (final d in data) {
          final key = (d['campaignId'] ?? d['selector']) as String;
          chosen.add(key);
          if (chooseGate[key] != null) await chooseGate[key]!.future;
          out.add({
            if (d['selector'] != null)
              'selector': d['selector']
            else if (selectors[key] != null)
              'selector': selectors[key],
            'payload': [
              {
                'campaignId': key,
                'experienceId': 'e',
                'variationId': 'v',
                'decisionId': 'd',
                'contents': contents[key] ?? [],
              },
            ],
          });
        }
        r.response.write(jsonEncode({'user': user, 'data': out}));
      }
      await r.response.close();
    });
    await sdk.initialize(apiKey: 'local', section: 'local');
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });
  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    serial++;
    await sdk.initialize(apiKey: 'local', section: 'local');
    await sdk.resetUser();
    sdk.unlockPresentation();
    sdk.staleContentTimeout = const Duration(seconds: 10);
    chosen.clear();
    contents.clear();
    selectors.clear();
    campaigns = [];
    chooseGate.clear();
  });
  tearDown(() => sdk.gravityEventCallback = null);
  tearDownAll(() => server.close(force: true));
}

PageContext page(String l) =>
    PageContext(type: ContextType.other, data: const [], location: l);
Campaign campaignOf(List<Map<String, dynamic>> cs) => Campaign.fromJson({
  'payload': [
    {
      'campaignId': 'steps',
      'experienceId': 'e',
      'variationId': 'v',
      'decisionId': 'd',
      'contents': cs,
    },
  ],
});
Future<void> settle(WidgetTester t, [int ms = 60]) async {
  for (var i = 0; i < ms ~/ 10; i++) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> clean(WidgetTester t) async {
  TooltipOverlay.dismiss();
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(seconds: 1));
  AnchorRegistry.instance.clear();
}
