// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'content_response.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

ContentResponse _$ContentResponseFromJson(Map<String, dynamic> json) =>
    ContentResponse._fromServer(
      serverUser: json['user'] == null
          ? null
          : User.fromJson(json['user'] as Map<String, dynamic>),
      data: json['data'] == null
          ? const []
          : _parseCampaigns(json['data'] as List?),
    );
