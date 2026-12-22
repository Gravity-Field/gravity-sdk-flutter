import 'dart:async';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import '../support/in_app_regression_harness.dart';

Future<BuildContext> host(WidgetTester t) async {
  late BuildContext page0;
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (x) {
            page0 = x;
            return const Text('host');
          },
        ),
      ),
    ),
  );
  return page0;
}

void main() {
  setUpHarness();

  // Stays first: only the first visible impression of a process is delivered here.
  testWidgets('snackbar step opens after the impression was delivered', (
    t,
  ) async {
    final root = c('root', elements: [stepText('go', 2)]);
    (root['events'] as List).add({
      'type': 'visible_impression',
      'urls': ['http://127.0.0.1:${server.port}/visible'],
    });
    (root['variables'] as Map)['onVisibleImpression'] = {
      'action': 'visible_impression',
    };
    contents['campaign'] = [root, c('next', method: 'snackbar', step: 2)];
    campaigns = [
      {'campaignId': 'campaign', 'priority': 1, 'delayTime': 0},
    ];
    final page0 = await host(t);
    unawaited(sdk.trackView(context: page0, pageContext: page('/a')));
    await settle(t, 400);
    expect(find.text('go'), findsOneWidget);
    final opening = ModalImpressionScope.maybeOf(t.element(find.text('go')))!;
    for (var i = 0; i < 40 && opening.valid; i++) {
      await settle(t, 100);
    }
    expect(opening.fired && !opening.valid, isTrue, reason: 'delivered');
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text('next'), findsOneWidget);
    await clean(t);
  });

  for (final MapEntry(key: name, value: change) in <String, FutureOr<void> Function()>{
    'a repeated initialize': () =>
        sdk.initialize(apiKey: 'local', section: 'local'),
    'a new session of the same user': () => sdk.setUser('user', 'second'),
  }.entries) {
    testWidgets('snackbar step of an app-opened window opens after $name', (
      t,
    ) async {
      sdk.setUser('user', 'first');
      final page0 = await host(t);
      final campaign = campaignOf([
        c('root', method: 'inline'),
        c('window', step: 1, elements: [stepText('go', 2)]),
        c('next', method: 'snackbar', step: 2),
      ]);
      sdk.openStep(
        context: page0,
        onClick: OnClick(action: Action.openStep, step: 1),
        currentContent: campaign.payload.single.contents.first,
        campaign: campaign,
      );
      await t.pumpAndSettle();
      expect(
        ModalImpressionScope.maybeOf(t.element(find.text('go')))!.fired,
        isTrue,
      );
      await t.runAsync(() async => change());
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.text('next'), findsOneWidget);
      await clean(t);
    });
  }
}
