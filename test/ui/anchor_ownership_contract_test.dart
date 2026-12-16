import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/anchor/gravity_anchor.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';

void main() {
  tearDown(AnchorRegistry.instance.clear);
  testWidgets(
    'FL-TIP-D11-003 disposing first duplicate preserves next registration',
    (tester) async {
      var first = true, second = true;
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (c, set) {
              update = set;
              return Column(
                children: [
                  if (first)
                    GravityAnchor(
                      key: const ValueKey('first'),
                      selector: 'Exact',
                      builder: (c, ready) => const Text('First'),
                    ),
                  if (second)
                    GravityAnchor(
                      key: const ValueKey('second'),
                      selector: 'Exact',
                      builder: (c, ready) => const Text('Second'),
                    ),
                ],
              );
            },
          ),
        ),
      );
      final owner = AnchorRegistry.instance.getAnchorData('Exact');
      expect(find.text('First'), findsOneWidget);
      expect(owner, isNotNull);
      expect(AnchorRegistry.instance.hasAnchor('exact'), false);
      update(() => first = false);
      await tester.pump();
      expect(
        AnchorRegistry.instance.getAnchorData('Exact'),
        isNot(same(owner)),
      );
      update(() => second = false);
      await tester.pump();
      expect(AnchorRegistry.instance.hasAnchor('Exact'), false);
    },
  );
  test(
    'FL-TIP-C-001 TIP-D11 removing latest preserves earlier registration',
    () {
      final old = AnchorRegistry.instance.register(
        'a',
        GlobalKey(),
        LayerLink(),
      );
      final latest = AnchorRegistry.instance.register(
        'a',
        GlobalKey(),
        LayerLink(),
      );
      AnchorRegistry.instance.unregister('a', owner: latest);
      expect(AnchorRegistry.instance.getAnchorData('a'), same(old));
      AnchorRegistry.instance.unregister('a', owner: old);
      expect(AnchorRegistry.instance.hasAnchor('a'), false);
    },
  );

  testWidgets(
    'FL-TIP-D12-003 ancestor clip controls first visible duplicate selection',
    (tester) async {
      late StateSetter update;
      var y = 81.0;
      final first = GlobalKey(), second = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, set) {
              update = set;
              return Align(
                alignment: Alignment.topLeft,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 100,
                      height: 100,
                      child: ClipRect(
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                              top: y,
                              child: GravityAnchor(
                                selector: 'duplicate',
                                builder: (context, ready) =>
                                    SizedBox(key: first, width: 40, height: 40),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    GravityAnchor(
                      selector: 'duplicate',
                      builder: (context, ready) =>
                          SizedBox(key: second, width: 40, height: 40),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      final selected = AnchorRegistry.instance.getAnchorData('duplicate');
      expect(AnchorRegistry.instance.getAnchorRect('duplicate')!.top, 100);
      update(() => y = 80);
      await tester.pump();
      expect(
        AnchorRegistry.instance.getAnchorData('duplicate'),
        isNot(same(selected)),
      );
      expect(AnchorRegistry.instance.getAnchorRect('duplicate')!.top, 80);
    },
  );
  testWidgets('hosting Scaffold bars exclude covered anchors', (
    tester,
  ) async {
    var y = 10.0;
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, set) {
            update = set;
            return Scaffold(
              extendBody: true,
              extendBodyBehindAppBar: true,
              appBar: AppBar(toolbarHeight: 56, title: const Text('Bar')),
              bottomNavigationBar: const SizedBox(height: 80),
              body: Stack(
                children: [
                  Positioned(
                    top: y,
                    left: 100,
                    child: GravityAnchor(
                      selector: 'bars',
                      builder: (_, _) => const SizedBox(width: 80, height: 40),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
    final owner = AnchorRegistry.instance.getAnchorData('bars')!;
    expect(AnchorRegistry.instance.isVisible(owner), false);
    update(() => y = 56);
    await tester.pump();
    expect(AnchorRegistry.instance.isVisible(owner), true);
    update(() => y = 550);
    await tester.pump();
    expect(AnchorRegistry.instance.isVisible(owner), false);
  });
  testWidgets(
    'FL-TIP-bar-cache moving anchor reuses bar lookup and resized bar invalidates',
    (tester) async {
      final appBar = AppBar(toolbarHeight: 56);
      var y = 100.0;
      Widget navigationBar = const SizedBox(height: 80);
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, set) {
              update = set;
              return Scaffold(
                appBar: appBar,
                extendBody: true,
                bottomNavigationBar: navigationBar,
                body: Stack(
                  children: [
                    Positioned(
                      top: y,
                      left: 100,
                      child: GravityAnchor(
                        selector: 'cached',
                        builder: (_, _) =>
                            const SizedBox(width: 80, height: 40),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      final owner = AnchorRegistry.instance.getAnchorData('cached')!;
      AnchorRegistry.instance.visibleAreaFor(owner);
      final walks = AnchorRegistry.instance.debugBarTreeWalks;
      for (var i = 0; i < 5; i++) {
        update(() => y += 10);
        await tester.pump();
        AnchorRegistry.instance.visibleAreaFor(owner);
        AnchorRegistry.instance.rectOf(owner, clipped: true);
      }
      expect(AnchorRegistry.instance.debugBarTreeWalks, walks);
      update(() => navigationBar = const SizedBox(height: 120));
      await tester.pump();
      expect(AnchorRegistry.instance.visibleAreaFor(owner)!.bottom, 480);
      expect(AnchorRegistry.instance.debugBarTreeWalks, greaterThan(walks));
    },
  );
  test(
    'FL-TIP-candidate-lifetime only silent return or identity change re-arms',
    () {
      final registry = AnchorRegistry.instance;
      final identity = IdentityVersion.current;
      final first = registry.register('busy', GlobalKey(), LayerLink());
      expect(registry.claimAutomaticRequest('busy', first, identity), true);
      final candidate = registry.register('busy', GlobalKey(), LayerLink());
      registry.abandonRequest('busy', first, identity);
      expect(
        registry.claimAutomaticRequest('busy', candidate, identity),
        false,
      );
      registry.closedSilently('busy');
      expect(
        registry.claimAutomaticRequest(
          'busy',
          candidate,
          identity,
          retrySilent: true,
        ),
        true,
      );
      registry.abandonRequest('busy', candidate, identity);
      registry.noteRequest('busy', first, identity);
      final next = registry.register('busy', GlobalKey(), LayerLink());
      registry.abandonRequest('busy', first, identity);
      expect(registry.claimAutomaticRequest('busy', next, identity), false);
      expect(registry.claimAutomaticRequest('busy', next, identity + 1), true);
    },
  );
}
