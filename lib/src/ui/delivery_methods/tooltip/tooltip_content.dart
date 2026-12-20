import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart' hide Action;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../../../models/actions/action.dart';
import '../../../models/actions/on_click.dart';
import '../../../models/external/campaign.dart';
import '../../../models/internal/campaign_content.dart';
import '../../../models/internal/element.dart' as model;
import '../../../models/internal/tooltip_config.dart';
import '../../../models/internal/tooltip_positioning.dart';
import '../../../utils/content_renderability.dart';
import '../../../utils/on_click_handler.dart';
import '../../anchor/anchor_registry.dart';
import '../../widgets/gravity_elements_column.dart';
import 'tooltip_arrow_painter.dart';
import 'tooltip_geometry.dart';
import 'tooltip_strings.dart';
import 'tooltip_layout_config.dart';

/// Two measured layout passes precede attachment. No appearance event is sent
/// from this widget; the overlay's single lifecycle owner commits attachment.
class TooltipContent extends StatefulWidget {
  /// A geometry observation seam for deterministic cross-platform samples.
  /// Null uses the framework's normal frame and route animation signals.
  @visibleForTesting
  static bool Function()? sampleFrame;
  @visibleForTesting
  static bool Function()? transitionRunning;
  const TooltipContent({
    super.key,
    required this.content,
    required this.campaign,
    required this.config,
    required this.selector,
    required this.onDismiss,
    this.onAttached,
    this.onAnchorUnavailable,
    this.onRemoved,
    this.isCurrent,
    this.onAction,
    this.onBounds,
    this.trackFrames = true,
    this.onVisibility,
    this.registration,
  });
  final CampaignContent content;
  final Campaign campaign;
  final TooltipConfig config;
  final String selector;
  final VoidCallback onDismiss;
  final VoidCallback? onAttached;
  final VoidCallback? onAnchorUnavailable;
  final VoidCallback? onRemoved;
  final ValueChanged<Rect>? onBounds;
  final bool trackFrames;
  final ValueChanged<bool>? onVisibility;
  final AnchorData? registration;
  final bool Function()? isCurrent;
  final void Function(OnClick, BuildContext, bool)? onAction;
  static List<model.Element> renderableElements(CampaignContent content) =>
      (content.variables.elements ?? const <model.Element>[])
          .where(
            (element) => switch (element.type) {
              model.ElementType.unknown ||
              model.ElementType.spacer ||
              model.ElementType.textInput ||
              model.ElementType.optionSelect => false,
              model.ElementType.productsContainer =>
                content.products?.slots?.isNotEmpty ?? false,
              model.ElementType.itemsContainer =>
                hasRenderableItems(content, element),
              model.ElementType.webview => true,
              _ => element.style != null,
            },
          )
          .toList();

  static bool Function()? dismissalStateOf(BuildContext context) {
    final content = context.widget is TooltipContent
        ? context.widget as TooltipContent
        : context.findAncestorWidgetOfExactType<TooltipContent>();
    final current = content?.isCurrent;
    return current == null ? null : () => !current();
  }

  @override
  State<TooltipContent> createState() => _TooltipContentState();
}

class _TooltipContentState extends State<TooltipContent>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _layoutKey = GlobalKey();
  final _focusNode = FocusNode(debugLabel: 'Gravity tooltip');
  late final Ticker _ticker;
  Rect? _previousAnchor;
  int _idleFrames = 0, _stableFrames = 0;
  @visibleForTesting
  bool get debugTracking => _ticker.isActive;
  Timer? _hiddenTimer, _deadline;
  bool _hidden = false, _timedOut = false;
  Rect? _stableRect;
  bool _routeCurrent = true;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ticker = createTicker((_) {
      if (TooltipContent.sampleFrame?.call() == false) return;
      final current = AnchorRegistry.instance.rectOf(
        widget.registration ??
            AnchorRegistry.instance.getAnchorData(widget.selector),
        clipped: true,
      );
      _idleFrames = current == _previousAnchor ? _idleFrames + 1 : 0;
      _previousAnchor = current;
      final render = _layoutKey.currentContext?.findRenderObject();
      render?.markNeedsLayout();
      if (_attached && _idleFrames >= 10) _ticker.stop();
    });
    _ticker.start();
    _deadline = Timer(const Duration(seconds: 3), () {
      _timedOut = true;
      if (mounted && !_attached) setState(() {});
    });
  }

  Timer? _retry;
  bool _attached = false, _closing = false, _resultScheduled = false;
  bool _latestValid = false;
  TooltipLayoutConfig get _settings => TooltipLayoutConfig.fromVariables(
    widget.content.variables,
    config: widget.config,
  );
  double get _radius => _settings.radius;
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focusNode.dispose();
    _ticker.dispose();
    _retry?.cancel();
    _hiddenTimer?.cancel();
    _deadline?.cancel();
    widget.onRemoved?.call();
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    if (!mounted || _closing) return;
    _idleFrames = 0;
    if (!_ticker.isActive) _ticker.start();
    // A Scaffold can remove keyboard insets from the inherited MediaQuery.
    // Rebuild from the view even when that inherited value stays unchanged.
    setState(() {});
  }

  void _result(bool valid, bool retryable) {
    _latestValid = valid;
    if (_resultScheduled) return;
    _resultScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resultScheduled = false;
      final valid = _latestValid;
      if (!mounted || _closing) return;
      final registration = widget.registration;
      if (!_attached &&
          registration != null &&
          !AnchorRegistry.instance.isVisible(registration) &&
          widget.onAnchorUnavailable != null) {
        _closing = true;
        widget.onAnchorUnavailable!();
        return;
      }
      if (widget.isCurrent?.call() == false) {
        _closing = true;
        widget.onDismiss();
        return;
      }
      if (valid) {
        _retry?.cancel();
        _retry = null;
        if (!_attached) {
          if (TooltipContent.sampleFrame?.call() == false) return;
          final rect = AnchorRegistry.instance.rectOf(
            widget.registration ??
                AnchorRegistry.instance.getAnchorData(widget.selector),
          );
          _stableFrames = rect == _stableRect ? _stableFrames + 1 : 0;
          _stableRect = rect;
          final route = ModalRoute.of(context);
          final animating =
              TooltipContent.transitionRunning?.call() == true ||
              route?.animation?.status == AnimationStatus.forward ||
              route?.animation?.status == AnimationStatus.reverse ||
              route?.secondaryAnimation?.status == AnimationStatus.forward ||
              route?.secondaryAnimation?.status == AnimationStatus.reverse;
          if (!_timedOut && (_stableFrames < 2 || animating)) {
            if (!_ticker.isActive) _ticker.start();
            return;
          }
          (_layoutKey.currentContext?.findRenderObject() as TooltipRender?)
              ?.commitChoice();
          _attached = true;
          _idleFrames = 0;
          _deadline?.cancel();
          if (!_ticker.isActive) _ticker.start();
          widget.onAttached?.call();
          if (widget.isCurrent?.call() != false) {
            final text = TooltipContent.renderableElements(
              widget.content,
            ).map((e) => e.text).whereType<String>().join(' ');
            if (text.isNotEmpty) {
              SemanticsService.sendAnnouncement(
                View.of(context),
                text,
                Directionality.of(context),
              );
            }
            setState(() {});
          }
          if (widget.config.effectiveShowBackdrop &&
              widget.isCurrent?.call() != false) {
            _focusNode.requestFocus();
          }
        }
        if (_hidden) {
          _hidden = false;
          _hiddenTimer?.cancel();
          widget.onVisibility?.call(true);
        }
      } else if (_attached) {
        if (!_hidden) {
          _hidden = true;
          widget.onVisibility?.call(false);
          _hiddenTimer = Timer(const Duration(seconds: 10), () {
            if (mounted && _hidden) {
              _closing = true;
              widget.onDismiss();
            }
          });
        }
      } else if (!_timedOut) {
        _retry ??= Timer(const Duration(milliseconds: 50), () {
          _retry = null;
          if (mounted) setState(() {});
        });
      } else {
        _closing = true;
        widget.onDismiss();
      }
    });
  }

  static bool _isClickable(model.Element element) {
    final card = element.itemCard?.template;
    return element.onClick != null ||
        card?.frameUI?.container.onClick != null ||
        (card?.elements.any((child) => child.onClick != null) ?? false);
  }

  Widget _body() {
    final style = widget.content.variables.frameUI?.container.style;
    final padding = style?.padding;
    final image = style?.backgroundImage;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap:
          TooltipContent.renderableElements(
            widget.content,
          ).any(_isClickable)
          ? null
          : widget.onDismiss,
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: style?.size?.width,
          height: style?.size?.height,
          decoration: BoxDecoration(
            color: style?.backgroundColor ?? const Color(0xff333333),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: .15),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
            borderRadius: BorderRadius.circular(_radius),
            border: style?.outlineColor == null
                ? null
                : Border.all(color: style!.outlineColor!),
            image: image == null
                ? null
                : DecorationImage(
                    image: NetworkImage(image),
                    fit: style?.backgroundFit ?? BoxFit.cover,
                  ),
          ),
          clipBehavior: Clip.antiAlias,
          padding: EdgeInsets.fromLTRB(
            padding?.left ?? 12,
            padding?.top ?? 10,
            padding?.right ?? 12,
            padding?.bottom ?? 10,
          ),
          child: SingleChildScrollView(
            child: GravityElementsColumn(
              content: widget.content,
              campaign: widget.campaign,
              products: widget.content.products,
              formsEnabled: false,
              elements: TooltipContent.renderableElements(widget.content),
              crossAxisAlignment:
                  style?.contentAlignment?.toCrossAxisAlignment() ??
                  CrossAxisAlignment.start,
              onClickCallback: (element, action) {
                // Tooltips have no active form session. Guard the fallback's
                // new unknown-action close until its owner removes the widget.
                if (action.action == Action.unknown && _closing) return;
                if (widget.onAction != null) {
                  widget.onAction!(
                    action,
                    context,
                    false,
                  );
                  return;
                }
                OnClickHandler(
                  content: widget.content,
                  campaign: widget.campaign,
                ).handeOnClick(action, context);
                if (action.action == Action.close ||
                    shouldAutoCloseOnClick(action)) {
                  if (action.action == Action.unknown) _closing = true;
                  widget.onDismiss();
                }
              },
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final routeCurrent = ModalRoute.isCurrentOf(context) != false;
    final tracked = AnchorRegistry.instance.rectOf(
      widget.registration ??
          AnchorRegistry.instance.getAnchorData(widget.selector),
      clipped: true,
    );
    if (!_ticker.isActive &&
        !_closing &&
        (!_attached ||
            tracked != _previousAnchor ||
            routeCurrent != _routeCurrent)) {
      _idleFrames = 0;
      _ticker.start();
    }
    _routeCurrent = routeCurrent;
    final media = MediaQuery.of(context);
    // Portal children can inherit a host's removed insets. Geometry always
    // belongs to the overlay's window, while typography remains host-local.
    final window = MediaQueryData.fromView(View.of(context));
    final windowInsets = EdgeInsets.fromLTRB(
      math.max(window.padding.left, window.viewInsets.left),
      math.max(window.padding.top, window.viewInsets.top),
      math.max(window.padding.right, window.viewInsets.right),
      math.max(window.padding.bottom, window.viewInsets.bottom),
    );
    final settings = _settings;
    return TooltipLayout(
      key: _layoutKey,
      paintEnabled: _attached,
      measurementKey: (widget.content, media.textScaler),
      anchor: () {
        final overlay =
            Overlay.of(context).context.findRenderObject() as RenderBox;
        return AnchorRegistry.instance.rectOf(
          widget.registration ??
              AnchorRegistry.instance.getAnchorData(widget.selector),
          relativeTo: overlay,
        );
      },
      visibleAnchor: () {
        final data =
            widget.registration ??
            AnchorRegistry.instance.getAnchorData(widget.selector);
        if (data?.key.currentContext == null ||
            ModalRoute.of(data!.key.currentContext!)?.isCurrent == false) {
          return Rect.zero;
        }
        return AnchorRegistry.instance.rectOf(
          data,
          relativeTo:
              Overlay.of(context).context.findRenderObject() as RenderBox,
          clipped: true,
        );
      },
      visibleArea: () {
        final overlay =
            Overlay.of(context).context.findRenderObject() as RenderBox;
        final owner =
            widget.registration ??
            AnchorRegistry.instance.getAnchorData(widget.selector);
        final bounds =
            (owner == null
                ? null
                : AnchorRegistry.instance.visibleAreaFor(owner)) ??
            windowInsets.deflateRect(Offset.zero & window.size);
        return MatrixUtils.transformRect(
          Matrix4.inverted(overlay.getTransformTo(null)),
          bounds,
        ).intersect(Offset.zero & overlay.size);
      },
      choiceArea: () {
        final overlay =
            Overlay.of(context).context.findRenderObject() as RenderBox;
        // Host bars may animate during scrolling. Only window/system changes
        // invalidate the side; the full D12 area still drives visibility/clamp.
        return MatrixUtils.transformRect(
          Matrix4.inverted(overlay.getTransformTo(null)),
          windowInsets.deflateRect(Offset.zero & window.size),
        ).intersect(Offset.zero & overlay.size);
      },
      safeInsets: windowInsets,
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
      onResult: _result,
      onBounds: widget.onBounds,
      textDirection: Directionality.of(context),
      child: BlockSemantics(
        blocking: widget.config.effectiveShowBackdrop && _attached && !_hidden,
        child: Focus(
          focusNode: _focusNode,
          onKeyEvent: (_, event) {
            if (!_hidden &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              widget.onDismiss();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Semantics(
            container: true,
            onDismiss: _hidden ? null : widget.onDismiss,
            customSemanticsActions: {
              if (!_hidden)
                CustomSemanticsAction(label: TooltipStrings.close(context)):
                    widget.onDismiss,
            },
            scopesRoute: widget.config.effectiveShowBackdrop && !_hidden,
            explicitChildNodes: widget.config.effectiveShowBackdrop,
            child: _body(),
          ),
        ),
      ),
    );
  }
}

/// Layout follows the route's anchor layout in the same overlay frame. A ticker
/// only dirties this render object while attached; it never rebuilds the host.
class TooltipLayout extends SingleChildRenderObjectWidget {
  const TooltipLayout({
    super.key,
    required this.anchor,
    this.visibleAnchor,
    this.visibleArea,
    this.choiceArea,
    this.textDirection = TextDirection.ltr,
    this.paintEnabled = true,
    this.measurementKey,
    required this.safeInsets,
    required this.direction,
    required this.alignment,
    required this.offset,
    required this.allowFlip,
    required this.maxWidth,
    required this.radius,
    required this.arrowWidth,
    required this.arrowHeight,
    required this.arrowAlignment,
    required this.color,
    this.outline,
    required this.onResult,
    this.onBounds,
    required super.child,
  });
  final Object? measurementKey;
  final Rect? Function() anchor;
  final Rect? Function()? visibleAnchor;
  final Rect Function()? visibleArea;
  final Rect Function()? choiceArea;
  final TextDirection textDirection;
  final bool paintEnabled;
  final EdgeInsets safeInsets;
  final TooltipDirection direction;
  final String alignment, arrowAlignment;
  final double offset, maxWidth, radius, arrowWidth, arrowHeight;
  final bool allowFlip;
  final Color color;
  final Color? outline;
  final void Function(bool, bool) onResult;
  final ValueChanged<Rect>? onBounds;
  @override
  RenderObject createRenderObject(BuildContext context) => TooltipRender(this);
  @override
  void updateRenderObject(
    BuildContext context,
    covariant TooltipRender renderObject,
  ) {
    final old = renderObject.spec;
    if (old.measurementKey != measurementKey ||
        old.safeInsets != safeInsets ||
        old.maxWidth != maxWidth ||
        old.direction != direction ||
        old.arrowHeight != arrowHeight) {
      renderObject._invalidateMeasurement();
    }
    renderObject.spec = this;
    renderObject.markNeedsLayout();
  }
}

class TooltipRender extends RenderShiftedBox {
  TooltipRender(this.spec) : super(null);
  TooltipLayout spec;
  TooltipGeometry? geometry;
  Offset bodyOffset = Offset.zero;
  Size? preferredSize;
  Rect? _previousChoiceArea;
  TooltipDirection? _chosenSide;
  BoxConstraints? _chosenConstraints;
  void commitChoice() {
    final g = geometry;
    if (_chosenSide != null || g?.shown != true) return;
    _chosenSide = g!.direction;
    _chosenConstraints = child!.constraints;
  }

  void _resetChoice() {
    _chosenSide = null;
    _invalidateMeasurement();
  }

  void _invalidateMeasurement() {
    preferredSize = null;
    _chosenConstraints = null;
  }

  double get extension => spec.arrowHeight;
  Size outer(Size body, TooltipDirection d) => body;
  @override
  void performLayout() {
    size = constraints.biggest;
    Rect? measuredAnchor, measuredVisible, measuredArea, measuredChoiceArea;
    invokeLayoutCallback<BoxConstraints>((_) {
      measuredAnchor = spec.anchor();
      measuredVisible = spec.visibleAnchor?.call();
      measuredArea = spec.visibleArea?.call();
      measuredChoiceArea = spec.choiceArea?.call();
    });
    final visibleArea =
        measuredArea ?? spec.safeInsets.deflateRect(Offset.zero & size);
    final choiceArea = measuredChoiceArea ?? visibleArea;
    if (choiceArea != _previousChoiceArea) _resetChoice();
    _previousChoiceArea = choiceArea;
    final safe = visibleArea.deflate(16);
    final anchor = measuredAnchor;
    geometry = null;
    void reject(bool retryable) {
      _resetChoice();
      child!.layout(const BoxConstraints.tightFor(width: 0, height: 0));
      spec.onResult(false, retryable);
    }

    if (anchor == null || anchor.width <= 0 || anchor.height <= 0) {
      reject(true);
      return;
    }
    final visible = (measuredVisible ?? anchor).intersect(visibleArea);
    if (visible.width <= 0 ||
        visible.height <= 0 ||
        safe.width <= 0 ||
        safe.height <= 0 ||
        visible.width * visible.height < anchor.width * anchor.height * .5) {
      reject(false);
      return;
    }
    final initialVertical = TooltipGeometry.vertical(spec.direction);
    final initialWidth = math.max(
      0.0,
      math.min(spec.maxWidth, safe.width),
    );
    if (preferredSize == null) {
      child!.layout(
        BoxConstraints(
          minWidth: initialWidth,
          maxWidth: initialWidth,
          maxHeight: math.max(
            0.0,
            safe.height - (initialVertical ? extension : 0),
          ),
        ),
        parentUsesSize: true,
      );
      preferredSize = outer(child!.size, spec.direction);
    }
    final preferred = preferredSize!;
    final selected =
        _chosenSide ??
        TooltipGeometry.select(
          visible,
          safe,
          initialVertical
              ? Size(preferred.width, preferred.height + extension)
              : Size(preferred.width + extension, preferred.height),
          spec.direction,
          spec.offset,
          spec.allowFlip,
        );
    final vertical = TooltipGeometry.vertical(selected);
    final main = TooltipGeometry.space(visible, safe, selected) - spec.offset;
    if (_chosenSide == null && main - extension <= 0) {
      reject(false);
      return;
    }
    final width = math.max(
      0.0,
      math.min(spec.maxWidth, vertical ? safe.width : main - extension),
    );
    final height = math.max(
      0.0,
      vertical
          ? math.min(safe.height - extension, main - extension)
          : safe.height,
    );
    child!.layout(
      _chosenConstraints ??
          BoxConstraints(minWidth: width, maxWidth: width, maxHeight: height),
      parentUsesSize: true,
    );
    if (child!.size.isEmpty) {
      reject(false);
      return;
    }
    geometry = TooltipGeometry.resolve(
      anchor: anchor,
      safe: visibleArea,
      visibleAnchor: visible,
      textDirection: spec.textDirection,
      size: outer(child!.size, selected),
      preferredSize: preferred,
      direction: selected,
      alignment: spec.alignment,
      offset: spec.offset,
      allowFlip: false,
      followAnchor: _chosenSide != null,
      arrowAlignment: spec.arrowAlignment,
      arrowWidth: spec.arrowWidth,
      arrowHeight: spec.arrowHeight,
      radius: spec.radius,
      maxWidth: spec.maxWidth,
    );
    if (!geometry!.shown) {
      reject(false);
      return;
    }
    final g = geometry!;
    // Commit only when attachment is allowed. D7 measurement frames still
    // choose afresh; scroll preserves the side and reuses body constraints.
    // Geometry always reflects the real measured child, including async growth.
    // D5 hiding or a changed system/window area starts a new side choice.
    if (spec.paintEnabled) {
      commitChoice();
      _chosenConstraints = child!.constraints;
    }
    bodyOffset = g.rect!.topLeft;
    (child!.parentData! as BoxParentData).offset = bodyOffset;
    spec.onBounds?.call(g.rect!);
    spec.onResult(true, false);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final g = geometry;
    if (!spec.paintEnabled || g == null || !g.shown) return;
    context.paintChild(child!, offset + bodyOffset);
    final vertical = TooltipGeometry.vertical(g.direction);
    final arrowSize = vertical
        ? Size(spec.arrowWidth, spec.arrowHeight + 1)
        : Size(spec.arrowHeight + 1, spec.arrowWidth);
    final tip = g.tip!;
    final arrowOffset = Offset(
      vertical
          ? tip.dx - spec.arrowWidth / 2
          : g.direction == TooltipDirection.right
          ? -spec.arrowHeight
          : g.rect!.width - 1,
      !vertical
          ? tip.dy - spec.arrowWidth / 2
          : g.direction == TooltipDirection.bottom
          ? -spec.arrowHeight
          : g.rect!.height - 1,
    );
    final canvas = context.canvas;
    canvas.save();
    canvas.translate(
      offset.dx + g.rect!.left + arrowOffset.dx,
      offset.dy + g.rect!.top + arrowOffset.dy,
    );
    TooltipArrowPainter(
      direction: g.arrowDirection,
      color: spec.color,
      outlineColor: spec.outline,
    ).paint(canvas, arrowSize);
    canvas.restore();
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (!spec.paintEnabled || geometry?.shown != true) return false;
    return result.addWithPaintOffset(
      offset: bodyOffset,
      position: position,
      hitTest: (result, transformed) =>
          child!.hitTest(result, position: transformed),
    );
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (spec.paintEnabled && geometry?.shown == true) {
      super.visitChildrenForSemantics(visitor);
    }
  }
}
