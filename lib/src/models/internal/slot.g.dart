// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'slot.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

Slot _$SlotFromJson(Map<String, dynamic> json) => Slot(
  item: json['item'] as Map<String, dynamic>,
  fallback: json['fallback'] as bool,
  strId: (json['strId'] as num).toInt(),
  slotId: json['slotId'] as String?,
  events: _parseProductEvents(json['events'] as List?),
);
