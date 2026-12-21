import 'package:json_annotation/json_annotation.dart';

import '../../gravity_sdk.dart';
import '../../utils/response_parsing.dart';
import 'slot.dart';

part 'products.g.dart';

@JsonSerializable()
class Products {
  final String strategyId;
  final String? name;
  final int? pageNumber;
  final int? countPages;
  final bool fallback;
  @JsonKey(fromJson: _parseSlots)
  final List<Slot>? slots;

  Products({
    required this.strategyId,
    this.name,
    this.pageNumber,
    this.countPages,
    required this.fallback,
    this.slots,
  });

  factory Products.fromJson(Map<String, dynamic> json) => _$ProductsFromJson(json);
}

List<Slot>? _parseSlots(List<dynamic>? slots) {
  if (slots == null) return null;
  final parsed = parseResponseEntries(slots, Slot.fromJson, unit: 'product slot');
  final filter = GravitySDK.instance.productFilter;
  return filter == null ? parsed : parsed.where(filter).toList();
}
