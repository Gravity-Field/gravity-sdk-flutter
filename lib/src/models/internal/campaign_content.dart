import 'package:json_annotation/json_annotation.dart';

import '../../data/error_reporting/error_reporter.dart';
import '../../utils/response_parsing.dart';
import '../actions/event.dart';
import 'content_custom.dart';
import 'delivery_type.dart';
import 'item_card.dart';
import 'products.dart';
import 'template_system_name.dart';
import 'variables.dart';

part 'campaign_content.g.dart';

@JsonSerializable()
class CampaignContent {
  final String contentId;
  final String? placeholderId;
  @JsonKey(unknownEnumValue: TemplateSystemName.unknown)
  final TemplateSystemName? templateSystemName;
  @JsonKey(unknownEnumValue: DeliveryMethod.unknown)
  final DeliveryMethod deliveryMethod;
  final String contentType;

  /// Empty when the server omits `variables` (e.g. `json` delivery of
  /// `native` content).
  @JsonKey(fromJson: _variablesFromJson)
  final Variables variables;
  final ContentCustom? custom;
  final Products? products;
  @JsonKey(fromJson: _parseContentEvents)
  final List<Event>? events;
  final int? step;

  CampaignContent({
    required this.contentId,
    this.placeholderId,
    required this.templateSystemName,
    required this.deliveryMethod,
    required this.contentType,
    required this.variables,
    this.custom,
    required this.products,
    required this.events,
    this.step,
    List<ContentItem>? items,
  }) {
    _items[this] = items;
  }

  /// Raw `variables` object of this content, including keys with no typed
  /// counterpart in [Variables]. Shallow-unmodifiable.
  Map<String, dynamic> get rawVariables => variables.raw;

  factory CampaignContent.fromJson(Map<String, dynamic> json) {
    final result = _$CampaignContentFromJson(json);
    if (result.deliveryMethod == DeliveryMethod.unknown) {
      ErrorReporter.instance.report(
        message: 'Unknown deliveryMethod: ${json['deliveryMethod']}',
        level: 'warning',
        section: 'CampaignContent.fromJson',
        tags: {'category': 'parsing'},
      );
    }
    if (result.templateSystemName == TemplateSystemName.unknown) {
      ErrorReporter.instance.report(
        message: 'Unknown templateSystemName: ${json['templateSystemName']}',
        level: 'warning',
        section: 'CampaignContent.fromJson',
        tags: {'category': 'parsing'},
      );
    }
    _items[result] = _parseItems(json['items']);
    return result;
  }
}

final _items = Expando<List<ContentItem>>();

/// An extension, so that apps implementing [CampaignContent] still compile.
extension CampaignContentItems on CampaignContent {
  /// Data for the cards of an items container.
  List<ContentItem>? get items => _items[this];
}

Variables _variablesFromJson(Map<String, dynamic>? json) =>
    json == null ? Variables() : Variables.fromJson(json);

List<ContentItem>? _parseItems(Object? items) => items == null
    ? null
    : parseResponseEntries(
        items is List ? items : const [],
        ContentItem.fromJson,
        unit: 'item',
      );

List<Event>? _parseContentEvents(List<dynamic>? events) => events == null
    ? null
    : parseResponseEntries(events, (json) {
        if (json['type'] is! String) throw const FormatException('Invalid event type');
        return Event.fromJson(json);
      }, unit: 'content event');
