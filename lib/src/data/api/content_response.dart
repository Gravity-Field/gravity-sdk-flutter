import 'package:json_annotation/json_annotation.dart';

import '../../models/external/campaign.dart';
import '../../models/external/user.dart';
import '../../utils/response_parsing.dart';

part 'content_response.g.dart';

@JsonSerializable()
class ContentResponse {
  final User user;
  @JsonKey(fromJson: _parseCampaigns)
  final List<Campaign> data;

  ContentResponse({required this.user, this.data = const []});

  factory ContentResponse.fromJson(Map<String, dynamic> json) => _$ContentResponseFromJson(json);
}

List<Campaign> _parseCampaigns(List<dynamic>? data) =>
    parseResponseEntries(data ?? const [], Campaign.fromJson, unit: 'campaign');
