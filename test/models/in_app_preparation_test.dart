import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';

void main() {
  final content = CampaignContent.fromJson({
    'contentId': 'c',
    'deliveryMethod': 'modal',
    'contentType': 'native',
    'variables': <String, dynamic>{},
  });
  final campaign = Campaign(selector: null, payload: []);
  test('default deadline is five seconds', () {
    expect(
      InAppPreparation(handler: (c, _) async => c).timeout,
      const Duration(seconds: 5),
    );
  });
  for (final timeout in [
    Duration.zero,
    const Duration(seconds: -1),
    const Duration(hours: 2),
  ]) {
    test('invalid deadline skips without handler: $timeout', () async {
      var called = false;
      expect(
        await InAppPreparation(
          timeout: timeout,
          handler: (c, _) async {
            called = true;
            return c;
          },
        ).prepare(content, campaign),
        isNull,
      );
      expect(called, isFalse);
    });
  }
  testWidgets('null and synchronous or asynchronous errors skip', (
    tester,
  ) async {
    for (final handler
        in <Future<CampaignContent?> Function(CampaignContent, Campaign)>[
          (_, _) async => null,
          (_, _) => throw StateError('sync'),
          (_, _) => Future.error(StateError('async')),
        ]) {
      CampaignContent? result = content;
      unawaited(
        InAppPreparation(
          handler: handler,
        ).prepare(content, campaign).then((v) => result = v),
      );
      await tester.pump();
      expect(result, isNull);
    }
  });
  testWidgets('timeout and invalidation consume late values and errors', (
    tester,
  ) async {
    for (final cancel in [false, true]) {
      final late = Completer<CampaignContent?>();
      final invalidated = Completer<void>();
      CampaignContent? result = content;
      var count = 0;
      unawaited(
        InAppPreparation(
          timeout: const Duration(milliseconds: 10),
          handler: (_, _) => late.future,
        ).prepare(content, campaign, invalidated: invalidated.future).then((v) {
          result = v;
          count++;
        }),
      );
      if (cancel) invalidated.complete();
      await tester.pump(const Duration(milliseconds: 10));
      expect(result, isNull);
      expect(count, 1);
      late.completeError(StateError('late'));
      await tester.pump();
      expect(count, 1);
    }
  });
}
