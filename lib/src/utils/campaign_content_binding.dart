import '../models/internal/campaign_content.dart';

final _original = Expando<CampaignContent>();
CampaignContent presentationContentOf(CampaignContent content) =>
    _original[content] ?? content;
CampaignContent bindPreparedContent(
  CampaignContent result,
  CampaignContent source,
) {
  if (!identical(result, source)) {
    _original[result] = presentationContentOf(source);
  }
  return result;
}
