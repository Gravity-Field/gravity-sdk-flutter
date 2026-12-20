import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/forms/form_session.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:flutter/widgets.dart';
import 'package:gravity_sdk/src/models/internal/template_system_name.dart';
import 'package:gravity_sdk/src/models/actions/event.dart';

class LegacyContent implements CampaignContent {
  @override
  final String contentId;
  @override
  final String? placeholderId;
  @override
  final TemplateSystemName? templateSystemName;
  @override
  final DeliveryMethod deliveryMethod;
  @override
  final String contentType;

  /// Empty when the server omits `variables` (e.g. `json` delivery of
  /// `native` content).
  @override
  final Variables variables;
  @override
  final ContentCustom? custom;
  @override
  final Products? products;
  @override
  final List<Event>? events;
  @override
  final int? step;

  LegacyContent({
    required this.contentId,
    this.placeholderId,
    required this.templateSystemName,
    required this.deliveryMethod,
    required this.contentType,
    required this.variables,
    this.custom,
    required this.products,
    required this.events,
    this.step,
  });

  /// Raw `variables` object of this content, including keys with no typed
  /// counterpart in [Variables]. Shallow-unmodifiable.
  @override
  Map<String, dynamic> get rawVariables => variables.raw;
}

class LegacySdk implements GravitySDK {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  void openStep({
    required BuildContext context,
    required OnClick onClick,
    required CampaignContent currentContent,
    required Campaign campaign,
    FormSession? session,
    ModalImpression? impression,
    bool formEffect = false,
  }) {}
}

void main() {
  test(
    'old concrete model interface and void step remain source compatible',
    () {
      expect(LegacySdk(), isA<GravitySDK>());
    },
  );
}
