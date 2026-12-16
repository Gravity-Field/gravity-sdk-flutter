import 'package:example/main.dart' show MainApp;
import 'package:example/src/features/tooltip/tooltip_demo_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/anchor/anchor_registry.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Tooltip & anchors device evidence',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const key = String.fromEnvironment('GRAVITY_DEMO_KEY');
      const section = String.fromEnvironment('GRAVITY_DEMO_SECTION');
      await GravitySDK.instance.initialize(
        apiKey: key.isEmpty ? 'local' : key,
        section: section.isEmpty ? 'local' : section,
        gravityEventCallback: (event) =>
            debugPrint('Tooltip device event: ${event.runtimeType}'),
      );
      GravitySDK.instance.errorReportingEnabled = false;
      GravitySDK.instance.unlockPresentation();
      Future<void> frames([int count = 20]) async {
        for (var i = 0; i < count; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> shot(String name) async {
        await frames();
        await binding.takeScreenshot(name);
      }

      if (key.isNotEmpty) {
        await GravitySDK.instance.resetUser();
        await tester.pumpWidget(const MainApp());
        await frames(80);
        if (find.text('НЕ СЕЙЧАС').evaluate().isNotEmpty) {
          await tester.tap(find.text('НЕ СЕЙЧАС'));
          await frames(12);
        }
        final anchor = find.byWidgetPredicate(
          (w) => w is GravityAnchor && w.selector == 'anchor_test',
        );
        if (anchor.evaluate().isNotEmpty) {
          await tester.ensureVisible(anchor);
          await frames(8);
          debugPrint(
            'Real anchor_test visible rect: ${AnchorRegistry.instance.rectOf(AnchorRegistry.instance.getAnchorData('anchor_test'), clipped: true)}',
          );
          await GravitySDK.instance.fetchAnchorContent(
            context: tester.element(anchor),
            selector: 'anchor_test',
            pageContext: const PageContext(
              type: ContextType.homepage,
              data: [],
              location: 'homepage',
            ),
          );
          await frames(40);
          await shot('real-anchor-test');
          expect(
            TooltipOverlay.isShowing,
            true,
            reason: 'Real anchor_test response must attach to the home anchor',
          );
        }
        TooltipOverlay.dismiss();
        await tester.tap(find.byTooltip('Tooltip & anchors'));
        await frames();
      } else {
        await tester.pumpWidget(const MaterialApp(home: TooltipDemoPage()));
        await frames();
      }
      Future<void> choose(String label) async {
        TooltipOverlay.dismiss();
        await frames(4);
        await tester.tap(find.byType(DropdownButton<String>));
        await frames(6);
        final item = find.descendant(
          of: find.byType(Scrollable).last,
          matching: find.text(label),
        );
        await tester.ensureVisible(item);
        await tester.tap(item);
        await frames(6);
      }

      Future<void> open(String label, String image) async {
        await frames(4);
        await tester.tap(find.byKey(ValueKey('demo-anchor-$label')));
        await shot(image);
      }

      for (final label in [
        'Top / left edge',
        'Right edge',
        'Left edge',
        'Bottom edge',
      ]) {
        TooltipOverlay.dismiss();
        await frames(4);
        await open(label, 'edge-${label.split(' ').first.toLowerCase()}');
      }
      await choose('D3: long text / inner scroll');
      await open('D3: long text / inner scroll', 'long-text');
      await choose('D4–D5: scroll anchor out and back');
      await open('Scrolling anchor', 'scroll-visible');
      await tester.drag(find.byType(ListView), const Offset(0, -650));
      await shot('scroll-hidden');
      await tester.drag(find.byType(ListView), const Offset(0, 650));
      await shot('scroll-returned');
      await choose('D5–D8: remove / reattach anchor');
      await open('D5–D8: remove / reattach anchor', 'anchor-before-removal');
      await tester.tap(find.text('Remove anchor'));
      await shot('anchor-removed');
      await tester.tap(find.text('Reattach anchor'));
      await open('D5–D8: remove / reattach anchor', 'anchor-reattached');
      await choose('D11: duplicates + queued selector');
      await open('Duplicate selector · second', 'duplicate-first-visible');
      await tester.tap(find.text('Second selector · queue it'));
      await shot('selector-queued');
      expect(
        tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
        'local-duplicate',
      );
      TooltipOverlay.dismiss();
      await shot('selector-dequeued');
      expect(
        tester.widget<TooltipContent>(find.byType(TooltipContent)).selector,
        'local-queued',
      );
      await choose('D6–D9: backdrop + Back / Escape');
      await open('D6–D9: backdrop + Back / Escape', 'backdrop');
      await tester.binding.handlePopRoute();
      await shot('back-dismissed');
      await choose('D6: body / outside tap + auto close');
      await open(
        'D6: body / outside tap + auto close',
        'body-before-dismissal',
      );
      await tester.tapAt(const Offset(30, 240));
      await shot('outside-dismissed');
      expect(TooltipOverlay.isShowing, false);
      await open('D6: body / outside tap + auto close', 'body-before-tap');
      await tester.tap(
        find
            .descendant(
              of: find.byType(TooltipContent),
              matching: find.byType(Text),
            )
            .first,
      );
      await shot('body-dismissed');
      expect(TooltipOverlay.isShowing, false);
      await choose('D10: RTL start alignment');
      await tester.tap(find.text('RTL'));
      await open('D10: RTL start alignment', 'rtl');
      await choose('D13: defer request until unlock');
      await tester.tap(find.text('Lock'));
      await open('D13: defer request until unlock', 'presentation-locked');
      expect(TooltipOverlay.isShowing, false);
      await tester.tap(find.text('Lock'));
      await shot('presentation-unlocked');
      expect(TooltipOverlay.isShowing, true);
      await choose('D4: rotate device / keyboard');
      await open('D4: rotate device / keyboard', 'rotation-portrait');
      await tester.tap(find.byType(TextField));
      await shot('keyboard-open');
      FocusManager.instance.primaryFocus?.unfocus();
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      await shot('keyboard-closed');
      expect(TooltipOverlay.isShowing, true);
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
      ]);
      await shot('rotation-landscape');
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      TooltipOverlay.dismiss();
      await tester.pumpWidget(const SizedBox());
      await frames(4);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
