import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';

Map<String, Object?> effective(Variables variables) {
  final c = variables.tooltipConfig ?? TooltipConfig();
  final p = variables.positioning;
  final a = variables.frameUI?.arrow;
  final color = c.effectiveBackdropColor.toARGB32();
  return {
    'position': c.effectivePosition.name,
    'arrowPosition': c.effectiveArrowPosition.name,
    'distanceFromAnchor': c.effectiveDistance,
    'arrowSize': c.effectiveArrowSize,
    'dismissOnTapOutside': c.effectiveDismissOnTapOutside,
    'autoDismissSeconds': c.effectiveAutoDismissSeconds,
    'showBackdrop': c.effectiveShowBackdrop,
    'backdropColor':
        '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}${(color >> 24).toRadixString(16).padLeft(2, '0')}',
    'maxWidth': c.effectiveMaxWidth,
    'effectivePosition':
        p?.effectiveDirection.name ??
        (c.effectivePosition.name == 'auto'
            ? 'bottom'
            : c.effectivePosition.name),
    'effectiveAlignment': p?.effectiveAlignment.name ?? 'center',
    'effectiveOffset': p?.effectiveOffset ?? c.effectiveDistance,
    'allowFlip': p?.effectiveAllowFlip ?? true,
    'arrow': {
      'width': a?.width ?? c.effectiveArrowSize * 2,
      'height': a?.height ?? c.effectiveArrowSize,
      'alignment': a?.alignment?.name ?? c.effectiveArrowPosition.name,
      'color': null,
    },
  };
}

void main() {
  final vectors =
      (jsonDecode(
                File(
                  'test/fixtures/shared/tooltip-parsing.json',
                ).readAsStringSync(),
              )
              as Map)['vectors']
          as List;
  for (final v in vectors) {
    test('${v['id']} tolerant tooltip parsing', () {
      final input = Map<String, dynamic>.from(v['input']);
      if (input['frameUI'] is Map) {
        input['frameUI'] = {
          'container': <String, dynamic>{},
          ...Map<String, dynamic>.from(input['frameUI']),
        };
      }
      final variables = Variables.fromJson(input);
      expect(effective(variables), v['expectedOutcome']['effective']);
      expect(variables.raw, input);
    });
  }
}
