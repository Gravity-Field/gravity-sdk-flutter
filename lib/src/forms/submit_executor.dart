import '../utils/campaign_content_binding.dart';
import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart' hide Action, Element;

import '../gravity_sdk.dart';
import '../models/actions/action.dart';
import '../models/actions/form_action.dart';
import '../models/actions/on_click.dart';
import '../models/external/campaign.dart';
import '../models/external/tracking_event.dart';
import '../models/external/trigger_event.dart';
import '../models/internal/campaign_content.dart';
import '../models/internal/element.dart';
import '../repos/gravity_repo.dart';
import '../utils/logger.dart';
import '../utils/in_app_route.dart';
import 'condition_evaluator.dart';
import 'form_session.dart';
import 'input_validity.dart';

/// Executes a structurally valid `submit_form` click: snapshot of the visible
/// inputs -> validity re-check (required, minLength) -> fire-and-forget event
/// -> first-match route -> effects (spec §3.2–§3.5). Never throws.
class SubmitExecutor {
  Future<void> execute({
    required OnClick onClick,
    required CampaignContent content,
    required Campaign campaign,
    required FormSession session,
    required BuildContext context,
  }) async {
    if (session.isSubmitting || session.isFinished) return;

    final event = onClick.event;
    final defaultRoute = onClick.defaultRoute;
    // Structural validation demotes malformed submit_form to unknown at parse
    // time; a null here means the caller bypassed it — treat as dead button.
    if (event == null || defaultRoute == null) return;

    final visible = session.visibleElements(
      content.variables.elements ?? const <Element>[],
    );
    final visibleInputs = visible.where((e) => e.isFormInput).toList();
    final snapshot = <String, Object?>{
      for (final input in visibleInputs) input.attributeName!: session.valueOf(input.attributeName!),
    };

    final invalidInput = visibleInputs.any(
      (input) => !isInputValueValid(input, snapshot[input.attributeName]),
    );
    if (invalidInput) return;

    session.beginSubmit();
    try {
      session.markSubmitted();
      final trackingEvent = content.events?.firstWhereOrNull(
        (event) => event.type == Action.submitForm,
      );
      if (trackingEvent != null) {
        GravityRepo.instance.triggerEventUrls(trackingEvent.urls);
      }

      final variation = campaign.payload.firstWhereOrNull(
        (variation) => variation.contents.any(
          (candidate) =>
              identical(candidate, presentationContentOf(content)) ||
              candidate.contentId == presentationContentOf(content).contentId,
        ),
      );
      final props = <String, String>{
        for (final entry in snapshot.entries) entry.key: _serialize(entry.value),
        if (variation != null) ...{
          'campaignId': variation.campaignId,
          'experienceId': variation.experienceId,
        },
      };
      // Fire-and-forget (spec §3.4): on a network failure the repo queues the
      // request for later delivery and returns an empty response; anything else
      // is rethrown, so it must be swallowed here or it becomes an unhandled
      // async error.
      unawaited(
        GravityRepo.instance
            .event(
              events: [
                CustomEvent(type: event.type, name: event.name, customProps: props),
              ],
              customUser: GravitySDK.instance.user,
              pageContext: session.pageContext,
              options: GravitySDK.instance.options,
            )
            .then<void>((_) {})
            .catchError((_) {}),
      );

      final route =
          onClick.routes?.firstWhereOrNull(
            (route) => route.when != null && evaluateCondition(route.when!, snapshot),
          ) ??
          defaultRoute;
      final effectsResult = _runEffects(
        route.effects,
        content: content,
        campaign: campaign,
        session: session,
        context: context,
      );
      final accepted = effectsResult is Future<bool>
          ? await effectsResult
          : effectsResult;
      if (accepted) session.acceptSubmit();
    } finally {
      session.endSubmit();
    }
  }

  FutureOr<bool> _runEffects(
    List<FormEffect> effects, {
    required CampaignContent content,
    required Campaign campaign,
    required FormSession session,
    required BuildContext context,
  }) {
    var accepted = true;
    for (var index = 0; index < effects.length; index++) {
      if (session.isFinished && index > 0) {
        talker.warning(
          'submit_form: session already finished, remaining effects ignored',
        );
        return accepted;
      }
      final effect = effects[index];
      var terminal = true;
      switch (effect.effect) {
        case FormEffectType.none:
          terminal = false;
        case FormEffectType.close:
          _finishAndPop(session, content, campaign, context);
        case FormEffectType.openUrl:
          _finishAndPop(session, content, campaign, context);
          GravitySDK.instance.gravityEventCallback?.call(
            FollowUrlEvent(effect.url!, content, campaign, type: effect.urlType),
          );
        case FormEffectType.openDeeplink:
          _finishAndPop(session, content, campaign, context);
          GravitySDK.instance.gravityEventCallback?.call(
            FollowDeeplinkEvent(effect.deeplink!, content, campaign),
          );
        case FormEffectType.openStep:
          terminal = false;
          final previousStep = session.presentedStepVersion;
          final pending = GravitySDK.instance.openPreparedStep(
            context: context,
            onClick: OnClick(action: Action.openStep, step: effect.step),
            currentContent: content,
            campaign: campaign,
            session: session,
            formEffect: true,
          );
          if (pending != null) {
            return pending.then((_) async {
              final transitioned = session.presentedStepVersion != previousStep;
              return accepted && transitioned;
            });
          }
          if (session.presentedStepVersion == previousStep) accepted = false;
      }
      if (terminal && index < effects.length - 1) {
        talker.warning(
          'submit_form: terminal effect ${effect.effect.name} is not last, '
          'the remaining effects are ignored',
        );
        return accepted;
      }
    }
    return accepted;
  }

  void _finishAndPop(
    FormSession session,
    CampaignContent content,
    Campaign campaign,
    BuildContext context,
  ) {
    final won = session.finish(
      FormCloseReason.submitted,
      content: content,
      campaign: campaign,
    );
    if (won && context.mounted) {
      InAppRoute.close(context);
    }
  }

  String _serialize(Object? value) {
    if (value == null) return '';
    if (value is num) {
      // "4", never "4.0" — the three SDKs must agree on the wire format.
      if (value % 1 == 0) return value.toInt().toString();
      return value.toString();
    }
    return value.toString();
  }
}
