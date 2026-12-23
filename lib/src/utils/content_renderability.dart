import '../ui/delivery_methods/tooltip/tooltip_content.dart';
import '../models/actions/action.dart';
import '../models/external/campaign.dart';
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

/// The keys of `variables` the SDK draws an in-app from; any other may be the
/// app's own layout.
const _knownVariables = {
  'frameUI',
  'elements',
  'onLoad',
  'onImpression',
  'onVisibleImpression',
  'onClose',
  'tooltipConfig',
  'positioning',
};

/// A `custom.json` with nothing for the app to draw: blank or `{}`.
final _emptyJson = RegExp(r'^\s*(\{\s*\}\s*)?$');

final _emptyOnPurpose = Expando<bool>();

/// An in-app the server left empty on purpose (an A/B control group): nothing
/// is shown, but its impression counts.
bool isEmptyOnPurpose(CampaignContent content, Campaign campaign) =>
    (_emptyOnPurpose[content] ?? false) &&
    // Without a delivery method, a selector may mean an inline campaign.
    (content.deliveryMethod != DeliveryMethod.unknown ||
        campaign.selector == null);

/// Decided while parsing: the [parsed] contents of a payload no longer show
/// that `variables` was missing or that a damaged content was dropped.
void markEmptyOnPurpose(List<dynamic> raw, List<CampaignContent> parsed) {
  if (raw.length != 1 || parsed.length != 1) return;
  final content = parsed.single;
  final variables = content.variables;
  final image = variables.frameUI?.container.style?.backgroundImage;
  final noVariables = raw.single['variables'] == null;
  _emptyOnPurpose[content] =
      content.step == null &&
      (const [
            DeliveryMethod.modal,
            DeliveryMethod.bottomSheet,
            DeliveryMethod.fullScreen,
            DeliveryMethod.snackBar,
          ].contains(content.deliveryMethod) ||
          // A control group whose type was never chosen.
          noVariables &&
              raw.single['deliveryMethod'] == '' &&
              content.placeholderId == null) &&
      (!noVariables || _emptyJson.hasMatch(content.custom?.json ?? '')) &&
      variables.raw.keys.every(_knownVariables.contains) &&
      (variables.elements ?? const []).isEmpty &&
      // The app may draw the products or items itself.
      content.products == null &&
      content.items == null &&
      (image ?? '').trim().isEmpty &&
      (content.events ?? const []).any(
        (event) =>
            event.type == Action.visibleImpression &&
            event.urls.any((url) => url.trim().isNotEmpty),
      );
}

/// An items container draws cards, or at least the space its style reserves.
bool hasRenderableItems(CampaignContent content, Element element) {
  final items = content.items;
  if (items == null || element.itemCard == null) return false;
  return items.isNotEmpty ||
      (element.style?.size?.height ?? 0) > 0 ||
      (element.style?.rowSpacing ?? 0) > 0;
}
