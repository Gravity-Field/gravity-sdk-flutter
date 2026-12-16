import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/models/internal/variables.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_layout_config.dart';

Rect fixtureRect(Map<String, dynamic> value) => Rect.fromLTWH(
  (value['x'] as num).toDouble(),
  (value['y'] as num).toDouble(),
  (value['width'] as num).toDouble(),
  (value['height'] as num).toDouble(),
);

void expectRect(Rect actual, Map<String, dynamic> expected) {
  final rect = fixtureRect(expected);
  expect(actual.left, closeTo(rect.left, .5));
  expect(actual.top, closeTo(rect.top, .5));
  expect(actual.width, closeTo(rect.width, .5));
  expect(actual.height, closeTo(rect.height, .5));
}

Future<void> runGeometry(
  WidgetTester tester,
  Map<String, dynamic> vector,
) async {
  final input = vector['input'] as Map<String, dynamic>;
  final config = Map<String, dynamic>.from(input['config'] as Map);
  final settings = TooltipLayoutConfig.fromVariables(
    Variables.fromJson({
      ...config,
      'frameUI': <String, dynamic>{
        'container': <String, dynamic>{},
        ...?config['frameUI'] as Map?,
      },
    }),
  );
  final area = fixtureRect(input['visibleArea']);
  final screen = input['screenRect'] as Map<String, dynamic>?;
  final surface = screen == null
      ? Size(math.max(1, area.right), math.max(1, area.bottom))
      : Size(
          (screen['width'] as num).toDouble(),
          (screen['height'] as num).toDouble(),
        );
  await tester.binding.setSurfaceSize(surface);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final anchor = fixtureRect(input['anchorRect']);
  final clip = input['clipRect'] == null
      ? area
      : fixtureRect(input['clipRect']);
  final rtl = input['rtl'] == true;
  var measurementWidth = 0.0, measuredHeight = 0.0;
  await tester.pumpWidget(
    Directionality(
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
      child: TooltipLayout(
        anchor: () => anchor,
        visibleAnchor: () => anchor.intersect(clip),
        safeInsets: EdgeInsets.fromLTRB(
          area.left,
          area.top,
          surface.width - area.right,
          surface.height - area.bottom,
        ),
        direction: settings.direction,
        alignment: settings.alignment,
        offset: settings.offset,
        allowFlip: settings.allowFlip,
        maxWidth: settings.maxWidth,
        radius: settings.radius,
        arrowWidth: settings.arrowWidth,
        arrowHeight: settings.arrowHeight,
        arrowAlignment: settings.arrowAlignment,
        color: settings.color,
        outline: settings.outline,
        textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
        onResult: (_, _) {},
        child: LayoutBuilder(
          builder: (context, constraints) {
            measurementWidth = constraints.maxWidth;
            final measurements =
                input['bodyMeasurement']?['heightByMaximumWidth'] as List?;
            measuredHeight = measurements == null
                ? (input['bodyIntrinsicSize']['height'] as num).toDouble()
                : (measurements.firstWhere(
                            (m) => constraints.maxWidth <= m['maximumWidth'],
                          )['height']
                          as num)
                      .toDouble();
            return SingleChildScrollView(
              child: SizedBox(height: measuredHeight),
            );
          },
        ),
      ),
    ),
  );
  final render = tester.renderObject<TooltipRender>(find.byType(TooltipLayout));
  final expected = vector['expectedOutcome'] as Map<String, dynamic>;
  final geometry = render.geometry;
  for (final field in expected.keys) {
    switch (field) {
      case 'shown':
        expect(geometry?.shown == true, expected[field]);
      case 'side':
        expect(geometry!.direction.name, expected[field]);
      case 'bodyFrame':
        expectRect(geometry!.rect!, expected[field]);
      case 'arrowTip':
        expect(
          geometry!.rect!.left + geometry.tip!.dx,
          closeTo(expected[field]['x'], .5),
        );
        expect(
          geometry.rect!.top + geometry.tip!.dy,
          closeTo(expected[field]['y'], .5),
        );
      case 'contentScrollsVertically':
        expect(measuredHeight > geometry!.rect!.height, expected[field]);
      case 'measurementWidth':
        expect(measurementWidth, closeTo(expected[field], .5));
      case 'textWraps':
        expect(
          measurementWidth < settings.maxWidth && measuredHeight > 80,
          expected[field],
        );
      case 'arrowWidth':
        expect(settings.arrowWidth, expected[field]);
      case 'arrowHeight':
        expect(settings.arrowHeight, expected[field]);
      default:
        fail('Unknown geometry expectation $field');
    }
  }
}
