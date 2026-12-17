import 'package:gravity_sdk/src/models/actions/product_event.dart';
import 'package:json_annotation/json_annotation.dart';
import '../../utils/response_parsing.dart';

part 'slot.g.dart';

@JsonSerializable()
class Slot {
  final Map<String, dynamic> item;
  final bool fallback;
  final int strId;
  final String? slotId;
  @JsonKey(fromJson: _parseProductEvents)
  final List<ProductEvent>? events;

  Slot({
    required this.item,
    required this.fallback,
    required this.strId,
    this.slotId,
    this.events,
  });

  factory Slot.fromJson(Map<String, dynamic> json) => _$SlotFromJson(json);
}

List<ProductEvent>? _parseProductEvents(List<dynamic>? events) => events == null
    ? null
    : parseResponseEntries(events, (json) {
        if (json['type'] is! String) throw const FormatException('Invalid event type');
        return ProductEvent.fromJson(json);
      }, unit: 'product event');
