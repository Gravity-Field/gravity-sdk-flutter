import '../internal/campaign_content.dart';
import '../internal/products.dart';
import '../internal/slot.dart';

/// Product filtering preserves original slots and content metadata.
extension CampaignContentProducts on CampaignContent {
  /// Retains the original product slots accepted by [predicate], in order.
  /// Returns null when no products remain, without mutating this content.
  CampaignContent? filteringProducts(bool Function(Slot) predicate) {
    final currentProducts = products;
    final slots = currentProducts?.slots;
    if (currentProducts == null || slots == null || slots.isEmpty) return null;
    final retained = slots.where(predicate).toList();
    if (retained.isEmpty) return null;
    return _copy(
      products: Products(
        strategyId: currentProducts.strategyId,
        fallback: currentProducts.fallback,
        name: currentProducts.name,
        pageNumber: currentProducts.pageNumber,
        countPages: currentProducts.countPages,
        slots: retained,
      ),
    );
  }

  CampaignContent _copy({
    Products? products,
  }) => CampaignContent(
    contentId: contentId,
    placeholderId: placeholderId,
    templateSystemName: templateSystemName,
    deliveryMethod: deliveryMethod,
    contentType: contentType,
    variables: variables,
    custom: custom,
    products: products ?? this.products,
    events: events,
    step: step,
    items: items,
  );
}
