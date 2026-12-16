import 'package:example/src/features/tooltip/tooltip_demo_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'device scroll retains real and local tooltip side',
    (tester) async {
      const key = String.fromEnvironment('GRAVITY_DEMO_KEY');
      const section = String.fromEnvironment('GRAVITY_DEMO_SECTION');
      await GravitySDK.instance.initialize(
        apiKey: key.isEmpty ? 'local' : key,
        section: section.isEmpty ? 'local' : section,
        gravityEventCallback: (event) =>
            debugPrint('Sticky side event: ${event.runtimeType}'),
      );
      GravitySDK.instance.errorReportingEnabled = false;
      GravitySDK.instance.unlockPresentation();
      Future<void> frames([int count = 20]) async {
        for (var i = 0; i < count; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      TooltipRender render() =>
          tester.renderObject<TooltipRender>(find.byType(TooltipLayout));
      Future<void> verifyScroll(
        String label,
        Finder scroll,
        Offset delta,
      ) async {
        final before = render().geometry!;
        expect(before.shown, true);
        await binding.takeScreenshot('$label-before-scroll');
        debugPrint(
          '$label before: side=${before.direction.name}, body=${before.rect}',
        );
        await tester.drag(scroll, delta);
        await frames();
        expect(TooltipOverlay.isShowing, true);
        final after = render().geometry!;
        debugPrint(
          '$label after: side=${after.direction.name}, body=${after.rect}',
        );
        expect(after.direction, before.direction);
        expect(after.rect!.size, before.rect!.size);
        expect(after.rect!.top, isNot(before.rect!.top));
        await binding.takeScreenshot('$label-after-scroll');
      }

      if (key.isNotEmpty) {
        final scroll = ScrollController();
        late BuildContext host;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              appBar: AppBar(title: const Text('Tooltip & anchors')),
              body: ListView(
                controller: scroll,
                children: [
                  const SizedBox(height: 350),
                  GravityAnchor(
                    selector: 'anchor_test',
                    builder: (context, _) {
                      host = context;
                      return const SizedBox(
                        height: 60,
                        child: Center(child: Text('Real anchor_test')),
                      );
                    },
                  ),
                  const SizedBox(height: 1200),
                ],
              ),
            ),
          ),
        );
        await frames();
        if (!host.mounted) throw StateError('Anchor was removed');
        await GravitySDK.instance.fetchAnchorContent(
          context: host,
          selector: 'anchor_test',
          pageContext: const PageContext(
            type: ContextType.homepage,
            data: [],
            location: 'homepage',
          ),
        );
        await frames(60);
        expect(TooltipOverlay.isShowing, true);
        final content = tester.widget<TooltipContent>(
          find.byType(TooltipContent),
        );
        final positioning = content.content.variables.positioning;
        debugPrint(
          'Real anchor_test response: delivery=tooltip direction=${positioning?.direction?.name} allowFlip=${positioning?.allowFlip} offset=${positioning?.offset}',
        );
        await verifyScroll(
          'real-anchor-test',
          find.byType(ListView),
          const Offset(0, -350),
        );
        await verifyScroll(
          'real-anchor-return',
          find.byType(ListView),
          const Offset(0, 200),
        );
        TooltipOverlay.dismiss();
        await tester.pumpWidget(const SizedBox());
        await frames(4);
        scroll.dispose();
      }
      await tester.pumpWidget(const MaterialApp(home: TooltipDemoPage()));
      await frames();
      await tester.tap(find.byType(DropdownButton<String>));
      await frames(6);
      final choice = find.text('D4–D5: scroll anchor out and back').last;
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await frames();
      await tester.tap(
        find.byKey(const ValueKey('demo-anchor-Scrolling anchor')),
      );
      await frames();
      await verifyScroll(
        'local-scroll',
        find.byType(ListView),
        const Offset(0, -30),
      );
      // Keep the demo open for manual inspection after the integration driver exits.
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
