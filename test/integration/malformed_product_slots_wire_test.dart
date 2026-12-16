import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_products_container.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../support/loopback_http_overrides.dart';
import '../support/product_slots_fixture.dart';

class _ProductBuilder extends ProductWidgetBuilder {
  const _ProductBuilder();
  @override
  Widget build({
    required BuildContext context,
    required Slot product,
    required CampaignContent content,
    required Campaign campaign,
  }) => GestureDetector(
    key: ValueKey(product.slotId!),
    onTap: () => GravitySDK.instance.sendProductEngagement(
      ProductClickEngagement(product, content, campaign),
    ),
    child: SizedBox(
      width: 100,
      height: 64,
      child: Text(product.item['id'] as String),
    ),
  );
}

void main() {
  final sdk = GravitySDK.instance;
  const page = PageContext(
    type: ContextType.other,
    data: [],
    location: '/slots',
  );
  late HttpServer server;
  var badIndex = 1;
  var allBad = false;
  var validEmpty = false;
  var delivery = 'inline';
  var serial = 0;
  final tracking = <String>[];
  final impressions = <ProductImpressionEvent>[];
  final originalInterval = VisibilityDetectorController.instance.updateInterval;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'slots',
      packageName: 'test.slots',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'slots',
      id: 'slots',
    );
    OutboxDispatcher.lifecycleObserverEnabled = false;
    GravityRepo.chooseBatchDelay = Duration.zero;
    Api.retryDelays = const [];
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.persistentConnection = false;
      if (request.method == 'GET') {
        tracking.add(request.uri.path);
        await request.response.close();
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      final slots = <Object?>[
        if (!validEmpty)
          for (var i = 0; i < 3; i++)
            if (allBad)
              null
            else if (i == badIndex)
              (productSlot(i)..remove('strId'))
            else
              productSlot(i, baseUrl: 'http://127.0.0.1:${server.port}'),
      ];
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'user': {'uid': 'uid-$serial', 'ses': 'ses-$serial'},
          if (request.uri.path == '/choose')
            'data': [
              for (final item in body['data'] as List)
                productSlotsCampaign(
                  slots,
                  selector: item['selector'] as String?,
                  delivery: delivery,
                ),
            ]
          else
            'campaigns': [
              {'campaignId': 'products-campaign', 'priority': 1},
            ],
        }),
      );
      await request.response.close();
    });
    await sdk.initialize(apiKey: 'local', section: 'slots');
    sdk.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
    sdk.productWidgetBuilder = const _ProductBuilder();
    sdk.gravityEventCallback = (event) {
      if (event is ProductImpressionEvent) impressions.add(event);
    };
  });
  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    await GravityRepo.instance.outbox.clearAllForTests();
    await sdk.resetUser();
    serial++;
    badIndex = 1;
    allBad = false;
    validEmpty = false;
    delivery = 'inline';
    tracking.clear();
    impressions.clear();
  });
  tearDownAll(() async {
    sdk.productWidgetBuilder = null;
    sdk.gravityEventCallback = null;
    VisibilityDetectorController.instance.updateInterval = originalInterval;
    OutboxDispatcher.lifecycleObserverEnabled = true;
    await server.close(force: true);
  });

  Future<void> drive(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
    expect(
      done(),
      isTrue,
      reason: 'expected widget and loopback tracking must finish',
    );
  }

  for (final index in [0, 1, 2]) {
    test('direct choose retains products around bad slot $index', () async {
      badIndex = index;
      final response = await Api().chooseBySelector(
        selector: 'products',
        context: page,
        options: const Options(),
        contentSettings: const ContentSettings(),
      );
      expect(
        response.data.single.payload.single.contents.single.products!.slots!
            .map((s) => s.strId),
        [
          for (var i = 0; i < 3; i++)
            if (i != index) 100 + i,
        ],
      );
    });
    test('NoShow retains products around bad slot $index', () async {
      badIndex = index;
      final response = await sdk.trackViewNoShow(pageContext: page);
      expect(
        response!
            .data
            .data
            .single
            .payload
            .single
            .contents
            .single
            .products!
            .slots!
            .map((s) => s.strId),
        [
          for (var i = 0; i < 3; i++)
            if (i != index) 100 + i,
        ],
      );
      expect(impressions, isEmpty);
      expect(tracking, isEmpty);
    });
    for (final path in ['inline', 'modal', 'anchor']) {
      testWidgets(
        '$path renders and tracks surviving original slots when slot $index is bad',
        (tester) async {
          badIndex = index;
          delivery = path == 'inline' ? 'inline' : 'modal';
          late BuildContext host;
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) {
                  host = context;
                  return Scaffold(
                    body: path == 'inline'
                        ? GravityInlineWidget(
                            selector: 'products',
                            pageContext: page,
                          )
                        : const SizedBox(),
                  );
                },
              ),
            ),
          );
          if (path == 'modal') {
            await tester.runAsync(
              () => sdk.trackView(context: host, pageContext: page),
            );
          } else if (path == 'anchor') {
            await tester.runAsync(
              () => sdk.fetchAnchorContent(
                context: host,
                selector: 'products',
                pageContext: page,
              ),
            );
          }
          await drive(
            tester,
            () => impressions.length == 2 && tracking.length == 2,
          );
          final retained = [
            for (var i = 0; i < 3; i++)
              if (i != index) i,
          ];
          final cards = tester
              .widgetList<GestureDetector>(
                find.byWidgetPredicate(
                  (w) =>
                      w is GestureDetector &&
                      w.key is ValueKey<String> &&
                      (w.key as ValueKey<String>).value.startsWith('slot-'),
                ),
              )
              .toList();
          expect(
            cards.map((w) => (w.key as ValueKey<String>).value),
            retained.map((i) => 'slot-$i'),
          );
          expect(find.text('product-$index'), findsNothing);
          expect(
            impressions.map((e) => e.slot.strId).toSet(),
            retained.map((i) => 100 + i).toSet(),
          );
          for (final event in impressions) {
            final originalIndex = event.slot.strId - 100;
            expect(event.slot.item['id'], 'product-$originalIndex');
            expect(event.slot.slotId, 'slot-$originalIndex');
          }
          expect(
            tracking.toSet(),
            retained.map((i) => '/slot/$i/impression').toSet(),
          );
          for (final i in retained) {
            await tester.tap(find.byKey(ValueKey('slot-$i')));
          }
          await drive(
            tester,
            () =>
                tracking.length == 4 && !GravityRepo.instance.outbox.isDraining,
          );
          expect(tracking.toSet(), {
            for (final i in retained) ...[
              '/slot/$i/impression',
              '/slot/$i/click',
            ],
          });
          if (path != 'inline') Navigator.of(host).pop();
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        },
      );
    }
  }

  for (final empty in [false, true]) {
    testWidgets(
      'empty product container has no impressions validEmpty=$empty',
      (tester) async {
        allBad = !empty;
        validEmpty = empty;
        late Campaign campaign;
        late CampaignContent content;
        await tester.runAsync(() async {
          final response = await sdk.getContentBySelector(
            selector: 'products',
            pageContext: page,
          );
          campaign = response.data.single;
          content = campaign.payload.single.contents.single;
        });
        expect(content.products!.slots, isEmpty);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: GravityProductsContainer(
                element: content.variables.elements!.single,
                products: content.products!,
                content: content,
                campaign: campaign,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(Text), findsNothing);
        expect(impressions, isEmpty);
        expect(tracking, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
