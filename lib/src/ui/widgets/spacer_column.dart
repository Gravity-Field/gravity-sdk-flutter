import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Takes a share of the free height of a [SpacerColumn].
class GravitySpacer extends LeafRenderObjectWidget {
  const GravitySpacer({super.key, this.weight = 1});

  final double weight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSpacer(weight);

  @override
  void updateRenderObject(BuildContext context, covariant RenderObject renderObject) {
    (renderObject as _RenderSpacer).weight = weight;
  }
}

class _RenderSpacer extends RenderBox {
  _RenderSpacer(this._weight);

  double _weight;
  double get weight => _weight;
  set weight(double value) {
    if (_weight == value) return;
    _weight = value;
    markNeedsLayout();
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.smallest;

  @override
  void performLayout() => size = constraints.smallest;
}

/// A column that gives its free height to the [GravitySpacer] children.
///
/// Unlike a flexible child, it also works in a scroll view: the free height is
/// what the children leave of the column's minimum height, and none is left
/// when the content is taller.
class SpacerColumn extends Column {
  const SpacerColumn({
    super.key,
    super.mainAxisAlignment,
    super.mainAxisSize,
    super.crossAxisAlignment,
    super.children,
  });

  @override
  RenderFlex createRenderObject(BuildContext context) => _RenderSpacerColumn(
    mainAxisAlignment: mainAxisAlignment,
    mainAxisSize: mainAxisSize,
    crossAxisAlignment: crossAxisAlignment,
    textDirection: getEffectiveTextDirection(context),
  );
}

class _RenderSpacerColumn extends RenderFlex {
  _RenderSpacerColumn({
    required super.mainAxisAlignment,
    required super.mainAxisSize,
    required super.crossAxisAlignment,
    required super.textDirection,
  }) : super(direction: Axis.vertical);

  @override
  void performLayout() {
    super.performLayout();
    var free = size.height;
    var totalWeight = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      free -= child.size.height;
      if (child is _RenderSpacer) totalWeight += child.weight;
    }
    if (free <= 0 || totalWeight <= 0) return;

    // Spacers paint nothing, so moving the children below them is enough.
    var top = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final parentData = child.parentData! as FlexParentData;
      parentData.offset = Offset(parentData.offset.dx, top);
      top += child.size.height;
      if (child is _RenderSpacer) top += free * child.weight / totalWeight;
    }
  }
}
