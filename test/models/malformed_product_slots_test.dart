import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/utils/logger.dart';

import '../support/product_slots_fixture.dart';

void main() {
  final badSlots = <String, Object?>{
    'null': null,
    'number': 42,
    'string': 'private-slot-value',
    'list': [],
    for (final required in ['item', 'fallback', 'strId'])
      'missing $required': productSlot(1)..remove(required),
    'invalid item': productSlot(1)..['item'] = 42,
    'invalid fallback': productSlot(1)..['fallback'] = 'false',
    'invalid strId': productSlot(1)..['strId'] = '101',
  };
  for (final entry in badSlots.entries) {
    test(
      '${entry.key} skips only its slot without changing order or events',
      () {
        final response = ContentResponse.fromJson({
          'data': [
            productSlotsCampaign([productSlot(0), entry.value, productSlot(2)]),
          ],
        });
        final slots = response
            .data
            .single
            .payload
            .single
            .contents
            .single
            .products!
            .slots!;
        expect(slots.map((s) => s.slotId), ['slot-0', 'slot-2']);
        expect(slots.map((s) => s.strId), [100, 102]);
        expect(slots.map((s) => s.item['id']), ['product-0', 'product-2']);
        expect(slots.first.events!.last.urls, ['/slot/0/click']);
        expect(slots.last.events!.first.urls, ['/slot/2/impression']);
      },
    );
  }
  test('all malformed slots retain the content with an empty slots list', () {
    final response = ContentResponse.fromJson({
      'data': [productSlotsCampaign(badSlots.values.toList())],
    });
    expect(
      response.data.single.payload.single.contents.single.products!.slots,
      isEmpty,
    );
  });
  for (final value in [42, false, 'private-slot-value', <String, dynamic>{}]) {
    test(
      'non-list slots ${value.runtimeType} still reject the products object',
      () {
        expect(
          () => Products.fromJson({
            'strategyId': 's',
            'fallback': false,
            'slots': value,
          }),
          throwsA(anything),
        );
      },
    );
  }
  for (final required in ['strategyId', 'fallback']) {
    test('missing required products $required still fails', () {
      final products = {'strategyId': 's', 'fallback': false, 'slots': []}
        ..remove(required);
      expect(() => Products.fromJson(products), throwsA(anything));
    });
  }
  test('absent and null slots retain their previous null value', () {
    expect(
      Products.fromJson({'strategyId': 's', 'fallback': false}).slots,
      isNull,
    );
    expect(
      Products.fromJson({
        'strategyId': 's',
        'fallback': false,
        'slots': null,
      }).slots,
      isNull,
    );
  });
  test('each skipped slot emits only a constant local warning', () {
    LoggerManager.instance.configure(LogLevel.warn);
    final reports = <Map<String, dynamic>>[];
    ErrorReporter.sendOverride = reports.add;
    addTearDown(() {
      ErrorReporter.sendOverride = null;
      LoggerManager.instance.configure(LogLevel.none);
    });
    final start = talker.history.length;
    Products.fromJson({
      'strategyId': 's',
      'fallback': false,
      'slots': ['private-slot-value', null, productSlot(0)],
    });
    final warnings = talker.history.skip(start).toList();
    expect(warnings, hasLength(2));
    expect(warnings.every((w) => w.logLevel?.name == 'warning'), isTrue);
    expect(
      warnings.map((w) => w.message),
      everyElement('Skipping malformed product slot'),
    );
    expect(reports, isEmpty);
  });
}
