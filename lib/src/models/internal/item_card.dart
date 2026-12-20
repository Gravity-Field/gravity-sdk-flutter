import '../../utils/response_parsing.dart';
import 'element.dart';
import 'frame_ui.dart';

/// One entry of a content's `items`: the data an items container repeats its
/// card over. Template elements refer to [values] by key.
class ContentItem {
  final String id;
  final Map<String, String> values;

  const ContentItem({required this.id, this.values = const {}});

  factory ContentItem.fromJson(Map<String, dynamic> json) {
    final raw = json['values'];
    return ContentItem(
      id: json['id'] as String,
      // The server encodes an empty map as an empty list.
      values: raw == null || raw is List && raw.isEmpty
          ? const {}
          : Map<String, String>.from(raw as Map),
    );
  }
}

/// The card an items container draws for every [ContentItem].
class ItemCard {
  final ItemCardTemplate template;

  const ItemCard({required this.template});

  factory ItemCard.fromJson(Map<String, dynamic> json) => ItemCard(
    template: ItemCardTemplate.fromJson(json['template'] as Map<String, dynamic>),
  );
}

class ItemCardTemplate {
  final FrameUI? frameUI;
  final List<Element> elements;

  const ItemCardTemplate({this.frameUI, this.elements = const []});

  factory ItemCardTemplate.fromJson(Map<String, dynamic> json) => ItemCardTemplate(
    frameUI: json['frameUI'] == null
        ? null
        : FrameUI.fromJson(json['frameUI'] as Map<String, dynamic>),
    elements: parseResponseEntries(
      json['elements'] as List<dynamic>? ?? const [],
      Element.fromJson,
      unit: 'item card element',
    ),
  );
}
