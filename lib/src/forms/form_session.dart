import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/actions/action.dart';
import '../gravity_sdk.dart' show GravitySDK;
import '../models/external/tracking_event.dart' show ContentCloseEvent;
import '../models/external/campaign.dart';
import '../models/external/page_context.dart';
import '../models/internal/campaign_content.dart';
import '../models/internal/element.dart';
import '../utils/content_events_service.dart';
import 'condition_evaluator.dart';

enum FormCloseReason { submitted, explicitClose, dismiss }

class FormSession extends ChangeNotifier {
  FormSession({required this.pageContext, required this.hasFormElements});

  final PageContext pageContext;
  bool hasFormElements;

  final Map<String, Object?> _state = {};
  var _isFinished = false;
  var _isSubmitting = false;
  var _pendingStepTransitions = 0;
  var _acceptedSubmit = false;
  var _currentStepHasFormElements = false;
  var _presentedStepVersion = 0;

  bool get protectsUnknownAction =>
      hasFormElements && (!_acceptedSubmit || _currentStepHasFormElements);

  int get presentedStepVersion => _presentedStepVersion;

  void presentStep(CampaignContent content) {
    _presentedStepVersion++;
    _currentStepHasFormElements = contentHasFormElements(content);
    if (_currentStepHasFormElements) hasFormElements = true;
    if (_currentStepHasFormElements) _acceptedSubmit = false;
  }

  void acceptSubmit() {
    // Keep acceptance even when the submit leaves the form on screen.
    // The current form step stays protected independently of acceptance.
    _acceptedSubmit = true;
  }

  bool get isFinished => _isFinished;

  bool get isSubmitting => _isSubmitting;

  Object? valueOf(String attributeName) => _state[attributeName];

  void setValue(String attributeName, Object? value) {
    if (_state[attributeName] != value) _acceptedSubmit = false;
    _state[attributeName] = value;
    notifyListeners();
  }

  Map<String, Object?> get stateView => UnmodifiableMapView(_state);

  static const submittedAttribute = 'submitted';

  void markSubmitted() {
    _state[submittedAttribute] = 'true';
    notifyListeners();
  }

  void beginSubmit() {
    _isSubmitting = true;
    notifyListeners();
  }

  void endSubmit() {
    _isSubmitting = false;
    notifyListeners();
  }

  void beginStepTransition() {
    _pendingStepTransitions++;
  }

  bool consumeStepTransition() {
    if (_pendingStepTransitions == 0) return false;
    _pendingStepTransitions--;
    return true;
  }

  bool finish(
    FormCloseReason reason, {
    required CampaignContent content,
    required Campaign campaign,
  }) {
    if (_isFinished) return false;
    _isFinished = true;

    ContentEventsService.instance.sendContentClosed(
      content: content,
      campaign: campaign,
      callbackTrackingEvent: false,
    );
    // Dismissal itself is observable even when no onClose URL is configured.
    try {
      GravitySDK.instance.gravityEventCallback?.call(
        ContentCloseEvent(content, campaign),
      );
    } catch (_) {}
    return true;
  }

  List<Element> visibleElements(List<Element> elements) => elements
      .where(
        (element) =>
            element.visibleWhen == null ||
            evaluateCondition(element.visibleWhen!, stateView),
      )
      .toList();
}

bool campaignHasFormElements(Campaign campaign) {
  return campaign.payload.any(
    (variation) => variation.contents.any(
      contentHasFormElements,
    ),
  );
}

bool contentHasFormElements(CampaignContent content) =>
    (content.variables.elements ?? const <Element>[]).any(
      (element) =>
          element.isFormInput ||
          (element.type == ElementType.button &&
              element.onClick?.action == Action.submitForm),
    );
