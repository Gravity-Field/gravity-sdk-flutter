// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'content_ids_response.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

CampaignIdsResponse _$CampaignIdsResponseFromJson(Map<String, dynamic> json) =>
    CampaignIdsResponse._fromServer(
      serverUser: json['user'] == null
          ? null
          : User.fromJson(json['user'] as Map<String, dynamic>),
      campaigns: json['campaigns'] == null
          ? const []
          : _parseCampaignIds(json['campaigns'] as List?),
    );

CampaignId _$CampaignIdFromJson(Map<String, dynamic> json) => CampaignId(
  campaignId: json['campaignId'] as String,
  trigger: json['trigger'] as String? ?? '',
  priority: json['priority'] == null
      ? 0
      : ParseUtils.parseNonNullableInt(json['priority']),
  delayTime: json['delayTime'] == null
      ? 0
      : ParseUtils.parseNonNullableInt(json['delayTime']),
);
