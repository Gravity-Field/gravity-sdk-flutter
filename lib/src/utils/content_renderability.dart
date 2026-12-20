import '../ui/delivery_methods/tooltip/tooltip_content.dart';
import '../models/internal/campaign_content.dart';
import '../models/internal/delivery_type.dart';
import '../models/internal/element.dart';
import '../models/internal/template_system_name.dart';

/// Reject only content that is certainly empty; leave renderer details alone.
bool isContentRenderable(
  CampaignContent content, {
  required bool hasProductBuilder,
}) {
  final method = content.deliveryMethod;
  if (method == DeliveryMethod.json) return true;
  if (method == DeliveryMethod.unknown) return false;
  if (method == DeliveryMethod.tooltip) {
    return TooltipContent.renderableElements(content).isNotEmpty;
  }
  if (method == DeliveryMethod.snackBar &&
      (content.variables.frameUI == null ||
          content.templateSystemName == null ||
          content.templateSystemName == TemplateSystemName.unknown)) {
    return false;
  }
  if (method != DeliveryMethod.snackBar &&
      content.variables.frameUI?.container.style?.backgroundImage != null) {
    return true;
  }
  return (content.variables.elements ?? const <Element>[]).any((element) {
    if (element.type == ElementType.unknown) return false;
    if (element.type == ElementType.productsContainer) {
      return hasProductBuilder &&
          (content.products?.slots?.isNotEmpty ?? false);
    }
    if (element.type == ElementType.itemsContainer) {
      // Snackbars do not draw cards.
      return method != DeliveryMethod.snackBar &&
          hasRenderableItems(content, element);
    }
    return true;
  });
}

/// An items container draws cards, or at least the space its style reserves.
bool hasRenderableItems(CampaignContent content, Element element) {
  final items = content.items;
  if (items == null || element.itemCard == null) return false;
  return items.isNotEmpty ||
      (element.style?.size?.height ?? 0) > 0 ||
      (element.style?.rowSpacing ?? 0) > 0;
}
