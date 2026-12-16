import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/models/internal/tooltip_positioning.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';

void main() {
  for (final scale in [false, true]) {
    testWidgets('content grows after choice (textScale=$scale)', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final height = ValueNotifier<double>(40);
      final key = GlobalKey();
      Widget build(double ts) => MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(ts)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: TooltipLayout(
            key: key,
            anchor: () => const Rect.fromLTWH(180, 400, 40, 40),
            safeInsets: EdgeInsets.zero,
            measurementKey: ts,
            direction: TooltipDirection.top,
            alignment: 'center',
            offset: 8,
            allowFlip: true,
            maxWidth: 100,
            radius: 8,
            arrowWidth: 16,
            arrowHeight: 8,
            arrowAlignment: 'center',
            color: Colors.black,
            onResult: (_, _) {},
            child: ValueListenableBuilder<double>(
              valueListenable: height,
              builder: (_, h, _) => SizedBox(height: h),
            ),
          ),
        ),
      );
      await tester.pumpWidget(build(1));
      final render = key.currentContext!.findRenderObject()! as TooltipRender;
      final before = render.geometry!.rect!;
      if (scale) {
        await tester.pumpWidget(build(2));
      }
      height.value = 120; // e.g. network image / webview finished loading
      await tester.pump();
      final after = render.geometry!.rect!;
      final child = render.child!.size;
      debugPrint('before=$before after=$after child=$child');
      expect(
        after.size,
        child,
        reason: 'painted child must match geometry rect',
      );
      expect(after.bottom, 384);
      expect(after.top, 264);
      expect(render.geometry!.direction, TooltipDirection.top);
      expect(after.bottom + render.spec.arrowHeight, lessThan(400));
      height.dispose();
    });
  }

  for (final direction in TooltipDirection.values) {
    testWidgets('scroll retains ${direction.name} side and body size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var anchor = const Rect.fromLTWH(180, 300, 40, 40);
      final key = GlobalKey();
      var measurements = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: TooltipLayout(
            key: key,
            anchor: () => anchor,
            safeInsets: EdgeInsets.zero,
            direction: direction,
            alignment: 'center',
            offset: 8,
            allowFlip: true,
            maxWidth: 100,
            radius: 8,
            arrowWidth: 16,
            arrowHeight: 8,
            arrowAlignment: 'center',
            color: Colors.black,
            onResult: (_, _) {},
            child: LayoutBuilder(
              builder: (_, constraints) {
                measurements++;
                return const SizedBox(height: 80);
              },
            ),
          ),
        ),
      );
      final render = key.currentContext!.findRenderObject()! as TooltipRender;
      final original = render.geometry!;
      final count = measurements;
      final delta = switch (direction) {
        TooltipDirection.top => const Offset(-180, -270),
        TooltipDirection.bottom => const Offset(180, 430),
        TooltipDirection.left => const Offset(-150, -300),
        TooltipDirection.right => const Offset(150, 450),
      };
      anchor = anchor.shift(delta);
      render.markNeedsLayout();
      await tester.pump();
      final moved = render.geometry!;
      expect(moved.direction, original.direction);
      expect(moved.rect!.size, original.rect!.size);
      expect(measurements, count, reason: 'scroll must not remeasure content');
      final vertical =
          direction == TooltipDirection.top ||
          direction == TooltipDirection.bottom;
      expect(
        vertical
            ? moved.rect!.top - original.rect!.top
            : moved.rect!.left - original.rect!.left,
        vertical ? delta.dy : delta.dx,
      );
      expect(
        vertical ? moved.rect!.left : moved.rect!.top,
        greaterThanOrEqualTo(16),
      );
    });
  }
}
