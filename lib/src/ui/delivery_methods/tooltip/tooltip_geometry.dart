import 'dart:math' as math;
import 'package:flutter/widgets.dart';
import '../../../models/internal/tooltip_positioning.dart';

class TooltipGeometry {
  const TooltipGeometry._(this.direction, this.rect, this.tip, this.reason);
  final TooltipDirection direction;
  final Rect? rect;
  final Offset? tip;
  final String? reason;
  bool get shown => rect != null;
  TooltipDirection get arrowDirection => opposite(direction);
  static TooltipDirection opposite(TooltipDirection d) => switch (d) {
    TooltipDirection.top => TooltipDirection.bottom,
    TooltipDirection.bottom => TooltipDirection.top,
    TooltipDirection.left => TooltipDirection.right,
    TooltipDirection.right => TooltipDirection.left,
  };
  static bool vertical(TooltipDirection d) =>
      d == TooltipDirection.top || d == TooltipDirection.bottom;
  static double space(Rect a, Rect safe, TooltipDirection d) => switch (d) {
    TooltipDirection.top => a.top - safe.top,
    TooltipDirection.bottom => safe.bottom - a.bottom,
    TooltipDirection.left => a.left - safe.left,
    TooltipDirection.right => safe.right - a.right,
  };
  static TooltipDirection select(
    Rect a,
    Rect safe,
    Size preferred,
    TooltipDirection requested,
    double offset,
    bool flip,
  ) {
    if (!flip) return requested;
    final extent = vertical(requested) ? preferred.height : preferred.width;
    final other = opposite(requested);
    if (space(a, safe, requested) >= extent + offset) return requested;
    if (space(a, safe, other) >= extent + offset) return other;
    return space(a, safe, other) > space(a, safe, requested)
        ? other
        : requested;
  }

  static TooltipGeometry resolve({
    required Rect anchor,
    required Rect safe,
    required Size size,
    required Size preferredSize,
    required TooltipDirection direction,
    String alignment = 'center',
    double offset = 8,
    bool allowFlip = true,
    bool followAnchor = false,
    String arrowAlignment = 'center',
    double arrowWidth = 16,
    double arrowHeight = 8,
    double radius = 8,
    double maxWidth = 280,
    Rect? visibleAnchor,
    TextDirection textDirection = TextDirection.ltr,
  }) {
    final a = (visibleAnchor ?? anchor).intersect(safe);
    if (anchor.width <= 0 ||
        anchor.height <= 0 ||
        a.width <= 0 ||
        a.height <= 0 ||
        a.width * a.height < anchor.width * anchor.height * .5) {
      return TooltipGeometry._(direction, null, null, 'anchor_not_visible');
    }
    final bounds = safe.deflate(16);
    final selected = select(
      a,
      bounds,
      vertical(direction)
          ? Size(preferredSize.width, preferredSize.height + arrowHeight)
          : Size(preferredSize.width + arrowHeight, preferredSize.height),
      direction,
      offset,
      allowFlip,
    );
    final main = space(a, bounds, selected) - offset - arrowHeight;
    if (!followAnchor && main <= 0) {
      return TooltipGeometry._(selected, null, null, 'no_main_axis_space');
    }
    final isVertical = vertical(selected);
    final w = followAnchor
        ? size.width
        : math.min(
            size.width,
            math.min(
              bounds.width,
              isVertical ? maxWidth : math.min(main, maxWidth),
            ),
          );
    final h = followAnchor
        ? size.height
        : math.min(
            size.height,
            math.min(bounds.height, isVertical ? main : bounds.height),
          );
    if (textDirection == TextDirection.rtl) {
      alignment = switch (alignment) {
        'start' => 'end',
        'end' => 'start',
        _ => alignment,
      };
    }
    double cross(double low, double high, double extent) => switch (alignment) {
      'start' => low,
      'end' => high - extent,
      _ => (low + high - extent) / 2,
    };
    var x = isVertical
        ? cross(a.left, a.right, w)
        : selected == TooltipDirection.right
        ? a.right + offset + arrowHeight
        : a.left - offset - arrowHeight - w;
    var y = !isVertical
        ? cross(a.top, a.bottom, h)
        : selected == TooltipDirection.bottom
        ? a.bottom + offset + arrowHeight
        : a.top - offset - arrowHeight - h;
    if (!followAnchor || isVertical) {
      x = x.clamp(bounds.left, math.max(bounds.left, bounds.right - w));
    }
    if (!followAnchor || !isVertical) {
      y = y.clamp(bounds.top, math.max(bounds.top, bounds.bottom - h));
    }
    final extent = isVertical ? w : h;
    final low = radius + arrowWidth / 2;
    final high = extent - radius - arrowWidth / 2;
    final target = isVertical ? a.center.dx - x : a.center.dy - y;
    final along = low > high ? extent / 2 : target.clamp(low, high);
    final tip = isVertical
        ? Offset(
            along,
            selected == TooltipDirection.bottom
                ? -arrowHeight
                : h + arrowHeight,
          )
        : Offset(
            selected == TooltipDirection.right ? -arrowHeight : w + arrowHeight,
            along,
          );
    return TooltipGeometry._(selected, Rect.fromLTWH(x, y, w, h), tip, null);
  }
}
