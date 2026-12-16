import 'package:flutter/material.dart';
import 'package:json_annotation/json_annotation.dart';
import '../../utils/parse_utils.dart';

part 'tooltip_config.g.dart';

@JsonEnum()
enum TooltipPosition {
  @JsonValue('top')
  top,
  @JsonValue('bottom')
  bottom,
  @JsonValue('left')
  left,
  @JsonValue('right')
  right,
  @JsonValue('auto')
  auto,
}

@JsonEnum()
enum ArrowPosition {
  @JsonValue('start')
  start,
  @JsonValue('center')
  center,
  @JsonValue('end')
  end,
}

@JsonSerializable()
class TooltipConfig {
  final TooltipPosition? position;

  final ArrowPosition? arrowPosition;

  @JsonKey(fromJson: ParseUtils.parseDimension)
  final double? distanceFromAnchor;

  @JsonKey(fromJson: ParseUtils.parseDimension)
  final double? arrowSize;

  final bool? dismissOnTapOutside;

  @JsonKey(fromJson: ParseUtils.parseDimension)
  final double? autoDismissSeconds;

  final bool? showBackdrop;

  @JsonKey(fromJson: ParseUtils.parseColor)
  final Color? backdropColor;

  @JsonKey(fromJson: ParseUtils.parseDimension)
  final double? maxWidth;

  TooltipConfig({
    this.position,
    this.arrowPosition,
    this.distanceFromAnchor,
    this.arrowSize,
    this.dismissOnTapOutside,
    this.autoDismissSeconds,
    this.showBackdrop,
    this.backdropColor,
    this.maxWidth,
  });

  factory TooltipConfig.fromJson(
    Map<String, dynamic> json,
  ) => _$TooltipConfigFromJson({
    ...json,
    'position':
        ['top', 'bottom', 'left', 'right', 'auto'].contains(json['position'])
        ? json['position']
        : null,
    'arrowPosition': ['start', 'center', 'end'].contains(json['arrowPosition'])
        ? json['arrowPosition']
        : null,
    'dismissOnTapOutside': json['dismissOnTapOutside'] is bool
        ? json['dismissOnTapOutside']
        : null,
    'showBackdrop': json['showBackdrop'] is bool ? json['showBackdrop'] : null,
    'distanceFromAnchor': ParseUtils.finiteDimension(
      json['distanceFromAnchor'],
    ),
    'arrowSize': ParseUtils.finiteDimension(json['arrowSize'], positive: true),
    'autoDismissSeconds': ParseUtils.finiteDimension(
      json['autoDismissSeconds'],
    ),
    'maxWidth': ParseUtils.finiteDimension(json['maxWidth'], positive: true),
  });

  static TooltipConfig? tryParse(Object? value) =>
      value is Map<String, dynamic> ? TooltipConfig.fromJson(value) : null;

  TooltipPosition get effectivePosition => position ?? TooltipPosition.auto;
  ArrowPosition get effectiveArrowPosition =>
      arrowPosition ?? ArrowPosition.center;
  double get effectiveDistance =>
      ParseUtils.finiteDimension(distanceFromAnchor) ?? 8.0;
  double get effectiveArrowSize =>
      ParseUtils.finiteDimension(arrowSize, positive: true) ?? 8.0;
  bool get effectiveDismissOnTapOutside => dismissOnTapOutside ?? true;
  double get effectiveAutoDismissSeconds =>
      ParseUtils.finiteDimension(autoDismissSeconds) ?? 0;
  bool get effectiveShowBackdrop => showBackdrop ?? false;
  Color get effectiveBackdropColor =>
      backdropColor ?? Colors.black.withValues(alpha: 0.3);
  double get effectiveMaxWidth =>
      ParseUtils.finiteDimension(maxWidth, positive: true) ?? 280.0;
}
