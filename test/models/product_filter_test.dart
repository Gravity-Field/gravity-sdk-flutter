import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/utils/content_renderability.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/product_slots_fixture.dart';

void main() {
  final sdk = GravitySDK.instance;

  ContentResponse parse(List<Object?> slots) => ContentResponse.fromJson({
    'user': {'uid': 'u', 'ses': 's'},
    'data': [productSlotsCampaign(slots)],
  });
  List<String?> ids(ContentResponse response) => [
    for (final slot in response.data.single.payload.single.contents.single.products!.slots!) slot.slotId,
  ];

  tearDown(() => sdk.productFilter = null);

  test('keeps every product without a filter', () {
    expect(ids(parse([productSlot(0), productSlot(1)])), ['slot-0', 'slot-1']);
  });

  test('drops rejected products, keeps the order and skips malformed ones', () {
    final seen = <String?>[];
    sdk.productFilter = (slot) {
      seen.add(slot.slotId);
      return slot.item['id'] != 'product-1';
    };
    expect(ids(parse([productSlot(0), null, productSlot(1), productSlot(2)])), ['slot-0', 'slot-2']);
    expect(seen, ['slot-0', 'slot-1', 'slot-2']);
  });

  test('content left without products has nothing to show', () {
    sdk.productFilter = (_) => false;
    final content = parse([productSlot(0)]).data.single.payload.single.contents.single;
    expect(content.products!.slots, isEmpty);
    expect(isContentRenderable(content, hasProductBuilder: true), isFalse);
  });

  test('a throwing filter drops only its content', () {
    sdk.productFilter = (_) => throw StateError('host');
    final campaign = productSlotsCampaign([productSlot(0)]);
    final contents = (campaign['payload'] as List).single['contents'] as List;
    final plain = {...contents.single as Map<String, dynamic>, 'contentId': 'plain'}..remove('products');
    contents.add(plain);
    final response = ContentResponse.fromJson({'data': [campaign]});
    expect(response.data.single.payload.single.contents.map((c) => c.contentId), ['plain']);
  });

  test('initialize applies the filter and font settings, and omitting them clears both', () async {
    SharedPreferences.setMockInitialValues({});
    OutboxDispatcher.lifecycleObserverEnabled = false;
    addTearDown(() => OutboxDispatcher.lifecycleObserverEnabled = true);
    bool filter(Slot slot) => false;
    await sdk.initialize(
      apiKey: 'key', section: 'section',
      productFilter: filter, uiSettings: const UISettings(fontFamily: 'Brand'),
    );
    expect(sdk.productFilter, same(filter));
    expect(sdk.uiSettings?.fontFamily, 'Brand');
    await sdk.initialize(apiKey: 'key', section: 'section');
    expect(sdk.productFilter, isNull);
    expect(sdk.uiSettings, isNull);
  });
}
