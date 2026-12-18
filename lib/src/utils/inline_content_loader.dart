import 'package:gravity_sdk/gravity_sdk.dart';

import '../repos/gravity_repo.dart';
import 'content_events_service.dart';
import 'identity_version.dart';
import 'inline_visible_impression.dart';

/// Placement-only fetch path: attach claims before sending loaded callbacks.
/// Public standalone fetches retain their existing behavior.
Future<ContentResponse> loadInlineContent({
  String? selector,
  String? group,
  String? placeholderId,
  required PageContext pageContext,
  List<RtRule>? rules,
  bool Function()? isCurrent,
}) async {
  final sdk = GravitySDK.instance;
  if (sdk.apiKey.isEmpty || sdk.section.isEmpty) {
    throw Exception('GravitySDK is not initialized. Call initialize() first.');
  }
  final identityVersion = IdentityVersion.inlineCurrent;
  bool current() => identityVersion == IdentityVersion.inlineCurrent && (isCurrent?.call() ?? true);
  final response = selector != null
      ? await GravityRepo.instance.getContentBySelector(
          selector: selector,
          customUser: sdk.user,
          pageContext: pageContext,
          options: sdk.options,
          contentSetting: sdk.contentSettings,
          rules: rules,
        )
      : await GravityRepo.instance.getContentByGroup(
          group: group!,
          customUser: sdk.user,
          pageContext: pageContext,
          options: sdk.options,
          contentSetting: sdk.contentSettings,
          rules: rules,
        );
  if (!current()) {
    return ContentResponse(user: const User());
  }
  final content = prepareInlineVisibility(
    response,
    list: selector == null,
    placeholderId: placeholderId,
  );
  for (final campaign in content.data) {
    for (final payload in campaign.payload) {
      for (final content in payload.contents) {
        if (!current()) return ContentResponse(user: const User());
        ContentEventsService.instance.sendContentLoaded(
          content: content,
          campaign: campaign,
        );
      }
    }
  }
  return content;
}
