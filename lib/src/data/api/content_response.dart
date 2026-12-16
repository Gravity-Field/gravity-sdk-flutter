import 'package:json_annotation/json_annotation.dart';
import 'package:flutter/foundation.dart' show internal;
import 'response_user.dart';

import '../../models/external/campaign.dart';
import '../../models/external/user.dart';
import '../../utils/response_parsing.dart';

part 'content_response.g.dart';

@JsonSerializable(constructor: '_fromServer')
class ContentResponse {
  @internal
  @JsonKey(name: 'user')
  final User? serverUser;

  @JsonKey(includeFromJson: false, includeToJson: false)
  User get user => publicResponseUser(serverUser);
  @JsonKey(fromJson: _parseCampaigns)
  final List<Campaign> data;

  ContentResponse({required User user, this.data = const []})
    : serverUser = user;

  ContentResponse._fromServer({this.serverUser, this.data = const []});

  @internal
  ContentResponse withData(List<Campaign> data) =>
      ContentResponse._fromServer(serverUser: serverUser, data: data);

  factory ContentResponse.fromJson(Map<String, dynamic> json) => _$ContentResponseFromJson(json);
}

List<Campaign> _parseCampaigns(List<dynamic>? data) =>
    parseResponseEntries(data ?? const [], Campaign.fromJson, unit: 'campaign');
