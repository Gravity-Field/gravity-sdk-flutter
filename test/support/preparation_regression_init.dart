import 'package:gravity_sdk/gravity_sdk.dart';

const hasPreparation = true;
typedef H = Future<CampaignContent?> Function(CampaignContent, Campaign);
Future<void> initSdk(H? h, {Duration timeout = const Duration(seconds: 5)}) =>
    GravitySDK.instance.initialize(
      apiKey: 'local',
      section: 'local',
      inAppPreparation: h == null
          ? null
          : InAppPreparation(handler: h, timeout: timeout),
    );
