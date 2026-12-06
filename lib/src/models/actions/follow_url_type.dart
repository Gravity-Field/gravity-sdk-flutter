import 'package:json_annotation/json_annotation.dart';

part 'follow_url_type.g.dart';

@JsonEnum(alwaysCreate: true)
enum FollowUrlType {
  @JsonValue('browser')
  browser,
  @JsonValue('webview')
  webview,
}

FollowUrlType decodeFollowUrlType(Object? value) =>
    $enumDecodeNullable(
      _$FollowUrlTypeEnumMap,
      value,
      unknownValue: FollowUrlType.browser,
    ) ??
    FollowUrlType.browser;
