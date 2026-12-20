import '../data/api/content_response.dart';
import '../models/external/campaign.dart';
import '../models/internal/campaign_variation.dart';
import '../models/internal/campaign_content.dart';
import '../repos/gravity_repo.dart';

/// Shared by a placement's content and host reports for that load.
/// Claims are synchronous before any await in the SDK's owning isolate;
/// Dart isolates do not share these objects or the SDK singleton.
class InlineVisibleImpression {
  bool _claimed = false;
  bool _notified = false;
  final _delivered = <String>{};

  Future<void> deliver(List<String> urls) async {
    if (_claimed) return;
    _claimed = true;
    final pending = urls
        .toSet()
        .where((url) => !_delivered.contains(url))
        .toList();
    try {
      await GravityRepo.instance.triggerEventUrls(
        pending,
        onDelivered: _delivered.add,
      );
    } finally {
      // Keep successful URLs, even when another URL or the future itself fails.
      _claimed = urls.every(_delivered.contains);
    }
  }

  bool claimCallback() {
    if (_notified) return false;
    _notified = true;
    return true;
  }
}

final _claims = Expando<InlineVisibleImpression>();

InlineVisibleImpression? inlineVisibleImpressionFor(CampaignContent content) =>
    _claims[content];

CampaignContent _copyForPlacement(CampaignContent content) {
  final copy = CampaignContent(
    contentId: content.contentId,
    placeholderId: content.placeholderId,
    templateSystemName: content.templateSystemName,
    deliveryMethod: content.deliveryMethod,
    contentType: content.contentType,
    variables: content.variables,
    custom: content.custom,
    products: content.products,
    events: content.events,
    step: content.step,
    items: content.items,
  );
  _claims[copy] = InlineVisibleImpression();
  return copy;
}

/// Copy per placement before load callbacks: batching can share responses.
ContentResponse prepareInlineVisibility(
  ContentResponse response, {
  bool list = false,
  String? placeholderId,
}) {
  var selected = false;
  CampaignContent prepare(CampaignContent content, int campaignIndex) {
    if (content.step != null) return content;
    if (!list) {
      if (selected ||
          campaignIndex != 0 ||
          content.placeholderId != placeholderId) {
        return content;
      }
      selected = true;
    }
    final products = content.products;
    if (products != null && (products.slots?.isEmpty ?? true)) return content;
    return _copyForPlacement(content);
  }

  return response.withData([
    for (var index = 0; index < response.data.length; index++)
      Campaign(
        selector: response.data[index].selector,
        payload: [
          for (final variation in response.data[index].payload)
            CampaignVariation(
              campaignId: variation.campaignId,
              experienceId: variation.experienceId,
              variationId: variation.variationId,
              decisionId: variation.decisionId,
              contents: [
                for (final content in variation.contents)
                  prepare(content, index),
              ],
            ),
        ],
      ),
  ]);
}
