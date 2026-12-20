import 'package:flutter/material.dart' hide Action, Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/models/internal/product_container_type.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_products_container.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:gravity_sdk/src/models/actions/product_event.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';

class _ProductBuilder extends ProductWidgetBuilder {
  const _ProductBuilder();

  @override
  Widget build({
    required BuildContext context,
    required Slot product,
    required CampaignContent content,
    required Campaign campaign,
  }) =>
      SizedBox(key: ValueKey('card-${product.slotId}'), width: 64, height: 40);
}

Widget _subject({
  required GravitySize? size,
  String contentId = 'grid-content',
  String decisionId = 'decision',
  bool tracking = false,
  double width = 320,
  GridSettings? settings,
  ProductContainerType type = ProductContainerType.grid,
  bool nullSlotIds = false,
  List<String?>? slotIds,
  ModalImpression? opening,
  bool scrolls = false,
}) {
  final products = Products(
    strategyId: 'strategy',
    fallback: false,
    slots: List.generate(
      slotIds?.length ?? 4,
      (index) => Slot(
        item: const {},
        fallback: false,
        strId: index,
        slotId: slotIds != null ? slotIds[index] : nullSlotIds ? null : '$index',
        events: tracking
            ? [
                ProductEvent.fromJson({
                  'type': 'visible_impression',
                  'urls': <String>[],
                }),
              ]
            : null,
      ),
    ),
  );
  final content = CampaignContent(
    contentId: contentId,
    templateSystemName: null,
    deliveryMethod: DeliveryMethod.inline,
    contentType: 'native',
    variables: Variables(),
    products: products,
    events: null,
  );
  return MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          width: width,
          child: Builder(builder: (context) {
            final container = GravityProductsContainer(
            element: Element(
              type: ElementType.productsContainer,
              style: Style(
                size: size,
                productContainerType: type,
                gridSettings: settings,
              ),
            ),
            products: products,
            campaign: Campaign.fromJson({
              'payload': [
                {
                  'campaignId': 'campaign',
                  'experienceId': 'experience',
                  'variationId': 'variation',
                  'decisionId': decisionId,
                  'contents': <Object>[],
                },
              ],
            }),
            content: content,
            );
            if (scrolls) return SingleChildScrollView(child: container);
            return opening == null ? container : ModalImpressionScope(
              impression: opening, child: container,
            );
          }),
        ),
      ),
    ),
  );
}

void main() {
  for (final type in ProductContainerType.values) {
    testWidgets('fallback identity cannot collide with real IDs in $type', (tester) async {
      final impressions = <ProductImpressionEvent>[];
      GravitySDK.instance.gravityEventCallback = (event) {
        if (event is ProductImpressionEvent) impressions.add(event);
      };
      addTearDown(() => GravitySDK.instance.gravityEventCallback = null);
      await tester.pumpWidget(_subject(
        size: GravitySize(width: null, height: type == ProductContainerType.row ? 80 : null),
        type: type, slotIds: [null, '0', null, '0'], tracking: true,
      ));
      await tester.pump();
      expect(impressions, hasLength(3), reason: 'real slot IDs still deduplicate');
    });
    testWidgets('null slot IDs count separately once per showing in $type', (tester) async {
      final impressions = <ProductImpressionEvent>[];
      GravitySDK.instance.gravityEventCallback = (event) {
        if (event is ProductImpressionEvent) impressions.add(event);
      };
      addTearDown(() => GravitySDK.instance.gravityEventCallback = null);
      var opening = ModalImpression(onVisible: () async {});
      Future<void> mount() => tester.pumpWidget(_subject(
        size: GravitySize(width: null, height: type == ProductContainerType.row ? 80 : null),
        type: type, nullSlotIds: true, tracking: true, opening: opening,
      ));
      await mount();
      await tester.pump();
      expect(impressions, hasLength(4));
      final keys = tester.widgetList<VisibilityDetector>(find.byType(VisibilityDetector)).map((w) => w.key).toSet();
      expect(keys, hasLength(4));
      await tester.pumpWidget(const SizedBox.shrink());
      await mount();
      await tester.pump();
      expect(impressions, hasLength(4), reason: 'remount keeps the showing ledger');
      opening = ModalImpression(onVisible: () async {});
      await tester.pumpWidget(const SizedBox.shrink());
      await mount();
      await tester.pump();
      expect(impressions, hasLength(8), reason: 'new showing starts a new ledger');
    });
  }
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'grid-test',
      packageName: 'grid-test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    ErrorReporter.disableNetworkForTests = true;
    await GravitySDK.instance.initialize(apiKey: 'test', section: 'test');
  });

  testWidgets('a new content opening can count the same product slots again', (
    tester,
  ) async {
    final impressions = <ProductImpressionEvent>[];
    GravitySDK.instance.gravityEventCallback = (event) {
      if (event is ProductImpressionEvent) impressions.add(event);
    };
    addTearDown(() => GravitySDK.instance.gravityEventCallback = null);
    await tester.pumpWidget(_subject(size: null, tracking: true));
    await tester.pump();
    expect(impressions, hasLength(4));
    await tester.pumpWidget(_subject(size: null, tracking: true));
    await tester.pump();
    expect(impressions, hasLength(4), reason: 'rebuild retains protection');
    await tester.pumpWidget(
      _subject(size: null, tracking: true, contentId: 'new-content'),
    );
    await tester.pump();
    expect(
      impressions,
      hasLength(8),
      reason: 'different content owns a new opening',
    );
    await tester.pumpWidget(
      _subject(
        size: null,
        tracking: true,
        contentId: 'new-content',
        decisionId: 'new-decision',
      ),
    );
    await tester.pump();
    expect(
      impressions,
      hasLength(12),
      reason: 'new campaign decision owns its impressions',
    );
  });

  ProductWidgetBuilder? originalBuilder;
  late Duration originalInterval;

  setUp(() {
    originalBuilder = GravitySDK.instance.productWidgetBuilder;
    GravitySDK.instance.productWidgetBuilder = const _ProductBuilder();
    originalInterval = VisibilityDetectorController.instance.updateInterval;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });

  tearDown(() {
    GravitySDK.instance.productWidgetBuilder = originalBuilder;
    VisibilityDetectorController.instance.updateInterval = originalInterval;
  });

  testWidgets(
    'grid counts each slot once starting at exactly half visibility',
    (tester) async {
      final impressions = <ProductImpressionEvent>[];
      GravitySDK.instance.gravityEventCallback = (event) {
        if (event is ProductImpressionEvent) impressions.add(event);
      };
      addTearDown(() => GravitySDK.instance.gravityEventCallback = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 77);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(_subject(size: null, tracking: true));
      await tester.pump();
      expect(
        impressions,
        isEmpty,
        reason: '77 of 156 pixels is less than half',
      );
      tester.view.physicalSize = const Size(320, 78);
      await tester.pump();
      await tester.pump();
      expect(
        impressions,
        hasLength(2),
        reason: '78 of 156 pixels is exactly half',
      );
      tester.view.physicalSize = const Size(320, 320);
      await tester.pump();
      await tester.pump();
      expect(
        impressions,
        hasLength(4),
        reason: 'already counted first row does not repeat',
      );
    },
  );

  for (final (name, size) in <(String, GravitySize?)>[
    ('both width and height', GravitySize(width: 240, height: 80)),
    ('only height', GravitySize(width: null, height: 80)),
    ('only width', GravitySize(width: 240, height: null)),
    ('no dimensions', null),
  ]) {
    testWidgets(
      'grid cards are square with $name on normal and narrow screens',
      (tester) async {
        for (final width in [320.0, 180.0]) {
          await tester.pumpWidget(_subject(size: size, width: width));
          expect(tester.takeException(), isNull);
          for (var index = 0; index < 4; index++) {
            final card = tester.getSize(find.byKey(ValueKey('card-$index')));
            expect(card.width, closeTo((width - 8) / 2, 0.001));
            expect(card.height, closeTo(card.width, 0.001));
          }
        }
      },
    );
  }

  testWidgets('row without a height takes the height of its products', (tester) async {
    await tester.pumpWidget(
      _subject(size: null, type: ProductContainerType.row, scrolls: true),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(GravityProductsContainer)), const Size(320, 40));
    // The 320 wide row is centered on the 800 wide screen.
    expect(tester.getRect(find.byKey(const ValueKey('card-0'))), const Rect.fromLTWH(240 + 16, 0, 64, 40));
    expect(tester.getRect(find.byKey(const ValueKey('card-1'))), const Rect.fromLTWH(240 + 88, 0, 64, 40));
  });

  testWidgets('row without a height counts products from half visibility', (tester) async {
    final impressions = <ProductImpressionEvent>[];
    GravitySDK.instance.gravityEventCallback = (event) {
      if (event is ProductImpressionEvent) impressions.add(event);
    };
    addTearDown(() => GravitySDK.instance.gravityEventCallback = null);
    Future<void> show(double width) async {
      await tester.pumpWidget(
        _subject(size: null, type: ProductContainerType.row, scrolls: true, tracking: true, width: width),
      );
      await tester.pump();
    }

    // The second product spans 88..152.
    await show(119);
    expect(tester.takeException(), isNull);
    expect(impressions.map((event) => event.slot.slotId), ['0']);
    await show(120);
    expect(impressions.map((event) => event.slot.slotId), ['0', '1']);
    await tester.drag(find.byKey(const ValueKey('card-0')), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(impressions.map((event) => event.slot.slotId), containsAll(['0', '1', '3']));
    expect(impressions.map((event) => event.slot.slotId).toSet(), hasLength(impressions.length));
  });

  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    testWidgets('$method shows a products row without a height', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('host'))));
      GravitySDK.instance.openStep(
        context: tester.element(find.text('host')),
        onClick: OnClick(action: Action.openStep, step: 1),
        currentContent: CampaignContent.fromJson({
          'contentId': 'host',
          'contentType': 'native',
          'deliveryMethod': 'inline',
        }),
        campaign: Campaign.fromJson({
          'payload': [
            {
              'campaignId': 'c',
              'experienceId': 'e',
              'variationId': 'v',
              'decisionId': 'd',
              'contents': [
                {
                  'contentId': 'window',
                  'contentType': 'native',
                  'deliveryMethod': method,
                  'step': 1,
                  'products': {
                    'strategyId': 's',
                    'fallback': false,
                    'slots': [
                      {'slotId': '0', 'strId': 0, 'fallback': false, 'item': <String, dynamic>{}},
                    ],
                  },
                  'variables': {
                    'elements': [
                      {'type': 'products-container'},
                    ],
                  },
                },
              ],
            },
          ],
        }),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byKey(const ValueKey('card-0'))), const Size(64, 40));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('row with a height builds only the products near the viewport', (tester) async {
    await tester.pumpWidget(
      _subject(
        size: GravitySize(width: null, height: 72),
        type: ProductContainerType.row,
        scrolls: true,
        slotIds: List.generate(100, (index) => '$index'),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('card-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-99'), skipOffstage: false), findsNothing);
  });

  testWidgets('row still uses the configured container height', (tester) async {
    await tester.pumpWidget(
      _subject(
        size: GravitySize(width: 240, height: 72),
        type: ProductContainerType.row,
      ),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(const ValueKey('card-0'))).height, 72);
  });

  for (final (horizontal, vertical) in [
    (-4.0, 12.0),
    (12.0, -4.0),
    (-4.0, -4.0),
    (0.0, 0.0),
  ]) {
    testWidgets('grid renders safe gaps for spacing ($horizontal, $vertical)', (
      tester,
    ) async {
      await tester.pumpWidget(
        _subject(
          size: null,
          settings: GridSettings(
            horizontalSpacing: horizontal,
            verticalSpacing: vertical,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final first = tester.getRect(find.byKey(const ValueKey('card-0')));
      final second = tester.getRect(find.byKey(const ValueKey('card-1')));
      final third = tester.getRect(find.byKey(const ValueKey('card-2')));
      expect(
        second.left - first.right,
        closeTo(horizontal < 0 ? 8 : horizontal, 0.001),
      );
      expect(
        third.top - first.bottom,
        closeTo(vertical < 0 ? 8 : vertical, 0.001),
      );
    });
  }
}
