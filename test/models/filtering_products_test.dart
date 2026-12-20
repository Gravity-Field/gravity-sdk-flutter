import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';

void main() {
  final vectors =
      (jsonDecode(
                File(
                  'test/fixtures/shared/preparation.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>)['vectors']
          as List<dynamic>;

  for (final raw in vectors.where(
    (raw) => ['PREPARATION-010', 'PREPARATION-011'].contains(raw['id']),
  )) {
    final vector = raw as Map<String, dynamic>;
    test('${vector['id']} preserves metadata and original slots', () {
      final input = vector['input'] as Map<String, dynamic>;
      final originalJson = input['content'] as Map<String, dynamic>;
      final original = CampaignContent.fromJson(originalJson);
      final slots = original.products!.slots!;
      final keep = input['keepSkus'] as List<dynamic>;
      final result = original.filteringProducts(
        (slot) => keep.contains(slot.item['sku']),
      );
      final expected = vector['expectedOutcome']['result'];
      if (expected == null) {
        expect(result, isNull);
      } else {
        expect(result, isNot(same(original)));
        expect(result!.products, isNot(same(original.products)));
        expect(result.products!.slots!.map((slot) => slot.item['sku']), [
          'A',
          'C',
        ]);
        expect(result.products!.slots![0], same(slots[0]));
        expect(result.products!.slots![1], same(slots[2]));
        expect(result.variables, same(original.variables));
        expect(result.events, same(original.events));
        expect(result.events!.first.rawType, 'custom_action');
        expect(result.custom, same(original.custom));
        expect(result.rawVariables, originalJson['variables']);
        expect(result.contentId, expected['contentId']);
        expect(result.placeholderId, expected['placeholderId']);
        expect(result.deliveryMethod, original.deliveryMethod);
        expect(result.contentType, original.contentType);
        expect(result.step, original.step);
        expect(result.products!.strategyId, expected['products']['strategyId']);
        expect(result.products!.fallback, expected['products']['fallback']);
        expect(result.products!.name, expected['products']['name']);
        expect(result.products!.pageNumber, expected['products']['pageNumber']);
        expect(result.products!.countPages, expected['products']['countPages']);
      }
      expect(original.products!.slots, same(slots));
      expect(slots.map((slot) => slot.item['sku']), ['A', 'B', 'C']);
    });
  }

  for (final products in <Map<String, dynamic>?>[
    null,
    {'strategyId': 's', 'fallback': false},
    {'strategyId': 's', 'fallback': false, 'slots': <dynamic>[]},
  ]) {
    test('D-015 missing or empty slots skip: $products', () {
      final content = CampaignContent.fromJson({
        'contentId': 'c',
        'deliveryMethod': 'modal',
        'contentType': 'native',
        'variables': <String, dynamic>{},
        'products': products,
      });
      expect(content.filteringProducts((_) => true), isNull);
    });
  }

  test('D-014/D-016 keep all copies only products without reparsing', () {
    final vector = vectors.firstWhere((raw) => raw['id'] == 'PREPARATION-010');
    final original = CampaignContent.fromJson(vector['input']['content']);
    final result = original.filteringProducts((_) => true)!;
    expect(result.products, isNot(same(original.products)));
    expect(result.products!.slots, isNot(same(original.products!.slots)));
    expect(result.products!.slots, orderedEquals(original.products!.slots!));
    expect(result.events, same(original.events));
  });
}
