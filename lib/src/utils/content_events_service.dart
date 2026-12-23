import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:collection/collection.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';

import 'inline_visible_impression.dart';
import 'inline_content_owner.dart';

class ContentEventsService {
  ContentEventsService._();

  static const contentClickEventType = 'click';

  static final ContentEventsService instance = ContentEventsService._();

  ModalImpression createModalImpression({
    required CampaignContent content,
    required Campaign campaign,
    PresentationReservation? reservation,
    bool Function()? isValid,
    bool notifiesApp = true,
  }) {
    final sdk = GravitySDK.instance;
    final identity = IdentityVersion.current;
    final user =
        sdk.user ??
        SessionManager.instance.getCachedUser() ??
        SessionManager.instance.observedUser;
    final section = sdk.section;
    final apiKey = sdk.apiKey;
    final scope =
        reservation?.scope ?? GravityRepo.impressionScope(section, user);
    final campaignId =
        reservation?.campaignId ?? campaign.payload.first.campaignId;
    // Snapshot root URLs before OPEN_STEP can replace the content.
    final urls =
        content.events
            ?.where((e) => e.type == Action.visibleImpression)
            .expand((e) => e.urls)
            .toSet()
            .toList() ??
        <String>[];
    final attachedSnackbar =
        reservation != null &&
        (content.deliveryMethod == DeliveryMethod.snackBar ||
            content.deliveryMethod == DeliveryMethod.tooltip);
    return ModalImpression(
      onWaiting: reservation == null
          ? null
          : () => InAppPresentationGate.instance.hold(reservation),
      onAttached: attachedSnackbar
          ? () => InAppPresentationGate.instance.attached(reservation)
          : null,
      onDetached: attachedSnackbar
          ? () => InAppPresentationGate.instance.detached(reservation)
          : null,
      isValid: isValid,
      isValidWhileAttached:
          (content.deliveryMethod == DeliveryMethod.snackBar ||
              content.deliveryMethod == DeliveryMethod.tooltip)
          ? () => identity == IdentityVersion.current
          : null,
      onUnshownClose: reservation == null
          ? null
          : () => InAppPresentationGate.instance.cancel(reservation),
      onVisible: () async {
        try {
          if (reservation != null) {
            InAppPresentationGate.instance.visible(reservation);
          }
          if (urls.isEmpty) {
            ErrorReporter.instance.report(
              message: 'Modal visible_impression has no tracking URLs',
              level: 'warning',
              section: 'ContentEventsService',
              tags: const {'category': 'tracking'},
            );
            sdk.gravityEventCallback?.call(
              ContentVisibleImpressionEvent(content, campaign),
            );
            return;
          }
          await GravityRepo.instance.queueModalImpression(
            urls: urls,
            scope: scope,
            campaignId: campaignId,
            user: user,
            section: section,
            apiKey: apiKey,
            reservationToken: reservation?.token,
            onEnqueued: notifiesApp
                ? () => sdk.gravityEventCallback?.call(
                    ContentVisibleImpressionEvent(content, campaign),
                  )
                : null,
          );
        } catch (error, stackTrace) {
          ErrorReporter.instance.report(
            message: ErrorReporter.messageForError(error),
            level: 'warning',
            section: 'ContentEventsService.modalVisibleImpression',
            stacktrace: stackTrace.toString(),
            tags: const {'category': 'tracking'},
            cause: error,
          );
        }
      },
    );
  }

  void sendContentLoaded({
    required CampaignContent content,
    required Campaign campaign,
    bool callbackTrackingEvent = true,
  }) {
    final onLoad = content.variables.onLoad;
    _trackEvent(
      action: onLoad,
      content: content,
      campaign: campaign,
      callbackTrackingEvent: callbackTrackingEvent,
    );
  }

  void sendContentImpression({
    required CampaignContent content,
    required Campaign campaign,
    bool callbackTrackingEvent = true,
  }) {
    final onImpression = content.variables.onImpression;
    _trackEvent(
      action: onImpression,
      content: content,
      campaign: campaign,
      callbackTrackingEvent: callbackTrackingEvent,
    );
  }

  void sendContentVisibleImpression({
    required CampaignContent content,
    required Campaign campaign,
    bool callbackTrackingEvent = true,
  }) {
    final onVisibleImpression = content.variables.onVisibleImpression;
    _trackEvent(
      action: onVisibleImpression,
      content: content,
      campaign: campaign,
      callbackTrackingEvent: callbackTrackingEvent,
    );
  }

  void sendContentClosed({
    required CampaignContent content,
    required Campaign campaign,
    bool callbackTrackingEvent = true,
    bool fallbackToCloseEvent = false,
  }) {
    final onClose = content.variables.onClose;
    _trackEvent(
      action: onClose,
      content: content,
      campaign: campaign,
      callbackTrackingEvent: callbackTrackingEvent,
    );
    // Only a close control supplies this flag. Automatic dismissal never
    // sends a button's close URL when onClose is absent or unknown.
    if (fallbackToCloseEvent && onClose?.action != Action.close) {
      _trackEvent(
        action: const ContentAction(action: Action.close),
        content: content,
        campaign: campaign,
        callbackTrackingEvent: callbackTrackingEvent,
      );
    }
  }

  /// `click` deliberately has no [Action] member: [OnClickHandler] treats
  /// [Action.unknown] as "do nothing", so adding it would activate every
  /// button configured with `action: "click"`.
  void sendContentClick({
    required CampaignContent content,
    required Campaign campaign,
  }) {
    if (!InlineContentOwner.isSameIdentity(content)) return;
    try {
      final event = content.events?.firstWhereOrNull(
        (event) => event.rawType == contentClickEventType,
      );
      if (event == null) return;

      GravityRepo.instance.triggerEventUrls(event.urls);
    } catch (e, stackTrace) {
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(e),
        level: 'warning',
        section: 'ContentEventsService.sendContentClick',
        stacktrace: stackTrace.toString(),
        tags: {'category': 'tracking'},
        cause: e,
      );
    }
  }

  Future<void> _deliverVisibleImpression(
    InlineVisibleImpression claim,
    List<String> urls,
  ) async {
    try {
      await claim.deliver(urls);
    } catch (error, stackTrace) {
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(error),
        level: 'warning',
        section: 'ContentEventsService._trackEvent',
        stacktrace: stackTrace.toString(),
        tags: {'category': 'tracking'},
        cause: error,
      );
    }
  }

  void _trackEvent({
    required ContentAction? action,
    required CampaignContent content,
    required Campaign campaign,
    bool callbackTrackingEvent = true,
  }) {
    // A host report stays valid for the same user after its placement reloads.
    final accepted = callbackTrackingEvent
        ? InlineContentOwner.isCurrent(content)
        : InlineContentOwner.isSameIdentity(content);
    if (!accepted) return;
    try {
      if (action == null) return;
      // Unknown actions must not match unknown event types such as `click`.
      if (action.action == Action.unknown) return;

      final event = content.events?.firstWhereOrNull(
        (event) => event.type == action.action,
      );

      if (event == null) return;

      final urls = event.urls;

      final claim = action.action == Action.visibleImpression
          ? inlineVisibleImpressionFor(content)
          : null;
      if (claim == null) {
        GravityRepo.instance.triggerEventUrls(urls);
      } else {
        _deliverVisibleImpression(claim, urls);
      }

      if (callbackTrackingEvent && claim != null && !claim.claimCallback()) return;

      if (callbackTrackingEvent) {
        final event = switch (action.action) {
          Action.load => ContentLoadEvent(content, campaign),
          Action.impression => ContentImpressionEvent(content, campaign),
          Action.visibleImpression => ContentVisibleImpressionEvent(
            content,
            campaign,
          ),
          Action.close => ContentCloseEvent(content, campaign),
          _ => null,
        };

        if (event != null) {
          GravitySDK.instance.gravityEventCallback?.call(event);
        }
      }
    } catch (e, stackTrace) {
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(e),
        level: 'warning',
        section: 'ContentEventsService._trackEvent',
        stacktrace: stackTrace.toString(),
        tags: {'category': 'tracking'},
        cause: e,
      );
    }
  }
}
