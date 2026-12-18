import '../models/external/campaign.dart';
import '../data/api/content_response.dart';

final _selectedResponses = Expando<Map<String, ContentResponse>>();

ContentResponse requestedCampaignFirst(
  ContentResponse response,
  String campaignId,
) {
  final cached = _selectedResponses[response]?[campaignId];
  if (cached != null) return cached;
  bool matches(Campaign campaign) =>
      campaign.payload.any((p) => p.campaignId == campaignId);
  var selected = response.data.indexWhere(
    (c) => c.selector == null && matches(c),
  );
  if (selected < 0) selected = response.data.indexWhere(matches);
  if (selected < 0) return response;
  final ordered = [
    response.data[selected],
    for (var i = 0; i < response.data.length; i++)
      if (i != selected) response.data[i],
  ].map((c) => requestedVariationFirst(c, campaignId)).toList();
  if (selected == 0 &&
      List.generate(
        ordered.length,
        (i) => identical(ordered[i], response.data[i]),
      ).every((same) => same)) {
    return response;
  }
  final result = response.withData(ordered);
  (_selectedResponses[response] ??= {})[campaignId] = result;
  return result;
}

/// Keep every step in the response, with the requested campaign as its root.
Campaign requestedVariationFirst(Campaign campaign, String campaignId) {
  if (campaign.payload.firstOrNull?.campaignId == campaignId ||
      !campaign.payload.any((p) => p.campaignId == campaignId)) {
    return campaign;
  }
  return Campaign(
    selector: campaign.selector,
    payload: [
      ...campaign.payload.where(
        (variation) => variation.campaignId == campaignId,
      ),
      ...campaign.payload.where(
        (variation) => variation.campaignId != campaignId,
      ),
    ],
  );
}
