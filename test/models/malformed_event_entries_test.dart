import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/logger.dart';

import '../support/product_slots_fixture.dart';

void main() {
  for (final product in [false, true]) {
    for (final bad in <Object?>[
      null, 42, 'private-value', [], {},
      {'type': 42, 'urls': []},
      {'type': 'impression', 'urls': 'private-value'},
      {'type': 'impression', 'urls': [42, 'private-url']},
    ]) {
      test('malformed ${bad.runtimeType} event preserves ${product ? 'product' : 'content'} and adjacent events', () {
        LoggerManager.instance.configure(LogLevel.warn);
        addTearDown(() => LoggerManager.instance.configure(LogLevel.none));
        final start = talker.history.length;
        final events = [
          {'type': 'visible_impression', 'urls': ['/before']}, bad,
          {'type': 'unrecognized-type', 'urls': ['/unknown']},
          {'type': 'click', 'urls': ['/after']},
        ];
        final slot = productSlot(0);
        if (product) slot['events'] = events;
        final campaign = productSlotsCampaign([slot, productSlot(1)]);
        final content = (campaign['payload'] as List).single['contents'].single as Map;
        if (!product) content['events'] = events;
        final parsed = ContentResponse.fromJson({'data': [campaign, productSlotsCampaign([productSlot(2)])]});
        expect(parsed.data, hasLength(2));
        final contents = parsed.data.first.payload.single.contents;
        expect(contents, hasLength(1));
        expect(contents.single.products!.slots, hasLength(2));
        final urls = product
            ? contents.single.products!.slots!.first.events!.expand((e) => e.urls)
            : contents.single.events!.expand((e) => e.urls);
        expect(urls, ['/before', '/unknown', '/after']);
        final warnings = talker.history.skip(start).toList();
        expect(warnings, hasLength(1));
        expect(warnings.single.logLevel?.name, 'warning');
        expect(warnings.single.message, product ? 'Skipping malformed product event' : 'Skipping malformed content event');
      });
    }
  }
}
