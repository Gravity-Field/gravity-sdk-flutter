import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/models/internal/tooltip_positioning.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_arrow_painter.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_layout_config.dart';

class _PathCanvas implements Canvas {
  final strokes = <Path>[];
  final strokeColors = <Color>[];
  @override
  void drawPath(Path path, Paint paint) {
    if (paint.style == PaintingStyle.stroke) {
      strokes.add(path);
      strokeColors.add(paint.color);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Keep the public contract independent of release-note wording or sections.
void runPublicTooltipContract() {
  String wireValue(DeliveryMethod method) => switch (method) {
    DeliveryMethod.snackBar => 'snackbar',
    DeliveryMethod.modal => 'modal',
    DeliveryMethod.bottomSheet => 'bottom_sheet',
    DeliveryMethod.fullScreen => 'full_screen',
    DeliveryMethod.inline => 'inline',
    DeliveryMethod.json => 'json',
    DeliveryMethod.tooltip => 'tooltip',
    DeliveryMethod.unknown => 'unknown',
  };
  final content = CampaignContent.fromJson({
    'contentId': 'public-tooltip',
    'deliveryMethod': 'tooltip',
    'contentType': 'native',
  });
  expect(content.deliveryMethod, DeliveryMethod.tooltip);
  expect(wireValue(content.deliveryMethod), 'tooltip');

  final sdk = GravitySDK.instance;
  final wasLocked = sdk.isPresentationLocked;
  try {
    sdk.lockPresentation();
    expect(sdk.isPresentationLocked, isTrue);
    sdk.unlockPresentation();
    expect(sdk.isPresentationLocked, isFalse);
  } finally {
    if (wasLocked) {
      sdk.lockPresentation();
    } else {
      sdk.unlockPresentation();
    }
  }
}

void runContract(Map<String, dynamic> vector) {
  final input = vector['input'] as Map<String, dynamic>;
  final observed = <String, dynamic>{};
  for (final op in input['operations'] as List) {
    switch (op['verb']) {
      case 'parse-tooltip-config':
        final variables = Variables.fromJson({
          'frameUI': {'container': <String, dynamic>{}},
          ...input['payload'],
        });
        observed['resolvedDirection'] = TooltipLayoutConfig.fromVariables(
          variables,
        ).direction.name;
      case 'inspect-wire-enums':
        // The existing backend enums retain exactly their compatibility sets.
        expect(TooltipPosition.values.map((v) => v.name), [
          'top',
          'bottom',
          'left',
          'right',
          'auto',
        ]);
        expect(TooltipDirection.values.map((v) => v.name), [
          'top',
          'bottom',
          'left',
          'right',
        ]);
        expect(TooltipAlignment.values.map((v) => v.name), [
          'start',
          'center',
          'end',
        ]);
        expect(ArrowPosition.values.map((v) => v.name), [
          'start',
          'center',
          'end',
        ]);
        final defaults = TooltipConfig.fromJson({});
        expect(defaults.effectiveDistance, 8);
        expect(defaults.effectiveMaxWidth, 280);
        observed['newValuesInExistingBackendFields'] = <String>[];
        observed['newRequiredBackendFields'] = <String>[];
      case 'render-arrow-outline':
        final canvas = _PathCanvas();
        final settings = TooltipLayoutConfig.fromVariables(
          Variables.fromJson(Map<String, dynamic>.from(input['config'])),
        );
        expect(
          settings.outline,
          isNotNull,
          reason:
              'Arrow outline requires the production outlineColor style field',
        );
        final width = settings.arrowWidth;
        final height = settings.arrowHeight;
        final side = TooltipDirection.values.byName(op['side']);
        TooltipArrowPainter(
          direction: switch (side) {
            TooltipDirection.bottom => TooltipDirection.top,
            TooltipDirection.top => TooltipDirection.bottom,
            TooltipDirection.left => TooltipDirection.right,
            TooltipDirection.right => TooltipDirection.left,
          },
          color: settings.color,
          outlineColor: settings.outline,
        ).paint(canvas, Size(width, height));
        expect(canvas.strokes.length, 1);
        expect(canvas.strokeColors.single, settings.outline);
        final metric = canvas.strokes.single.computeMetrics().single;
        final tip = op['tip'];
        final translation = Offset(
          (tip['x'] as num).toDouble() - width / 2,
          (tip['y'] as num).toDouble(),
        );
        final points = [0.0, metric.length / 2, metric.length]
            .map(
              (distance) =>
                  metric.getTangentForOffset(distance)!.position + translation,
            )
            .toList();
        observed['strokedSegments'] = [
          [
            [points[0].dx, points[0].dy],
            [points[1].dx, points[1].dy],
          ],
          [
            [points[1].dx, points[1].dy],
            [points[2].dx, points[2].dy],
          ],
        ];
        observed['baseStroked'] =
            metric.isClosed ||
            metric.length > 2 * (Offset(width / 2, height)).distance + .5;
      default:
        fail('Unknown contract verb ${op['verb']}');
    }
  }
  final expected = vector['expectedOutcome'] as Map<String, dynamic>;
  expect(observed.keys.toSet(), expected.keys.toSet());
  for (final field in expected.keys) {
    if (field == 'strokedSegments') {
      final actual = observed[field] as List;
      final segments = expected[field] as List;
      for (var i = 0; i < segments.length; i++) {
        for (var j = 0; j < 2; j++) {
          for (var k = 0; k < 2; k++) {
            expect(actual[i][j][k], closeTo(segments[i][j][k], .5));
          }
        }
      }
    } else {
      expect(observed[field], expected[field], reason: field);
    }
  }
}
