import 'package:json_annotation/json_annotation.dart';
import 'package:flutter/foundation.dart' show internal;
import 'response_user.dart';

import '../../models/external/user.dart';
import '../../utils/response_parsing.dart';
import '../../utils/parse_utils.dart';

part 'content_ids_response.g.dart';

@JsonSerializable(constructor: '_fromServer')
class CampaignIdsResponse {
  @internal
  @JsonKey(name: 'user')
  final User? serverUser;

  @JsonKey(includeFromJson: false, includeToJson: false)
  User get user => publicResponseUser(serverUser);
  @JsonKey(fromJson: _parseCampaignIds)
  final List<CampaignId> campaigns;

  const CampaignIdsResponse({
    required User user,
    this.campaigns = const [],
  }) : serverUser = user;

  const CampaignIdsResponse._fromServer({
    this.serverUser,
    this.campaigns = const [],
  });

  factory CampaignIdsResponse.fromJson(Map<String, dynamic> json) =>
      _$CampaignIdsResponseFromJson(json);
}

List<CampaignId> _parseCampaignIds(List<dynamic>? campaigns) =>
    parseResponseEntries(
      campaigns ?? const [],
      CampaignId.fromJson,
      unit: 'campaign',
    );

@JsonSerializable()
class CampaignId {
  final String campaignId;
  final String trigger;
  @JsonKey(fromJson: ParseUtils.parseNonNullableInt)
  final int priority;
  @JsonKey(fromJson: ParseUtils.parseNonNullableInt)
  final int delayTime;

  const CampaignId({
    required this.campaignId,
    this.trigger = '',
    this.priority = 0,
    this.delayTime = 0,
  });

  factory CampaignId.fromJson(Map<String, dynamic> json) =>
      _$CampaignIdFromJson(json);
}
