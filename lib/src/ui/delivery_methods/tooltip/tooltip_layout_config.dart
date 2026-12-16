import 'package:flutter/material.dart';
import '../../../models/internal/tooltip_config.dart';
import '../../../models/internal/tooltip_positioning.dart';
import '../../../models/internal/variables.dart';
import '../../../utils/parse_utils.dart';

/// The wire-to-layout contract shared by rendering and decision vectors.
class TooltipLayoutConfig {
  TooltipLayoutConfig.fromVariables(
    Variables variables, {
    TooltipConfig? config,
  }) {
    final tooltip = config ?? variables.tooltipConfig ?? TooltipConfig();
    final positioning = variables.positioning;
    final frame = variables.frameUI;
    direction =
        positioning?.direction ??
        switch (tooltip.effectivePosition) {
          TooltipPosition.top => TooltipDirection.top,
          TooltipPosition.left => TooltipDirection.left,
          TooltipPosition.right => TooltipDirection.right,
          _ => TooltipDirection.bottom,
        };
    alignment = positioning?.effectiveAlignment.name ?? 'center';
    offset = positioning?.offset ?? tooltip.effectiveDistance;
    allowFlip = positioning?.effectiveAllowFlip ?? true;
    maxWidth = tooltip.effectiveMaxWidth;
    radius =
        ParseUtils.finiteDimension(frame?.container.style?.cornerRadius) ?? 8;
    arrowWidth = frame?.arrow?.width ?? tooltip.effectiveArrowSize * 2;
    arrowHeight = frame?.arrow?.height ?? tooltip.effectiveArrowSize;
    arrowAlignment =
        frame?.arrow?.alignment?.name ?? tooltip.effectiveArrowPosition.name;
    color =
        frame?.arrow?.color ??
        frame?.container.style?.backgroundColor ??
        const Color(0xff333333);
    outline = frame?.container.style?.outlineColor;
  }
  late final TooltipDirection direction;
  late final String alignment, arrowAlignment;
  late final double offset, maxWidth, radius, arrowWidth, arrowHeight;
  late final bool allowFlip;
  late final Color color;
  late final Color? outline;
}
