import 'dart:math' as math;

import 'package:flutter/material.dart' hide Action, Element;

import '../../data/error_reporting/error_reporter.dart';
import '../../forms/condition_evaluator.dart';
import '../../forms/form_session.dart';
import '../../forms/input_validity.dart';
import '../../models/actions/action.dart';
import '../../models/actions/on_click.dart';
import '../../models/external/campaign.dart';
import '../../models/internal/campaign_content.dart';
import '../../models/internal/element.dart';
import '../../models/internal/delivery_type.dart';
import '../../models/internal/item_card.dart';
import '../../models/internal/products.dart';
import '../elements/gravity_element.dart';
import 'spacer_column.dart';

class GravityElementsColumn extends StatelessWidget {
  const GravityElementsColumn({
    super.key,
    required this.content,
    required this.campaign,
    required this.onClickCallback,
    this.session,
    this.formsEnabled = false,
    this.products,
    this.elements,
    this.item,
    this.crossAxisAlignment = CrossAxisAlignment.center,
    this.mainAxisAlignment = MainAxisAlignment.start,
    this.mainAxisSize = MainAxisSize.min,
  });

  final CampaignContent content;
  final Campaign campaign;
  final void Function(Element element, OnClick onClick) onClickCallback;
  final FormSession? session;
  final bool formsEnabled;
  final Products? products;
  final List<Element>? elements;
  final ContentItem? item;
  final CrossAxisAlignment crossAxisAlignment;
  final MainAxisAlignment mainAxisAlignment;
  final MainAxisSize mainAxisSize;

  /// Conditional elements grow/shrink with a fade instead of popping in.
  static const visibilityAnimationDuration = Duration(milliseconds: 250);

  @override
  Widget build(BuildContext context) {
    final contentElements = elements ?? content.variables.elements ?? const <Element>[];
    final formSession = session;

    if (formSession == null) return _buildColumn(contentElements, null);

    return ListenableBuilder(
      listenable: formSession,
      builder: (context, child) => _buildColumn(contentElements, formSession),
    );
  }

  Widget _buildColumn(List<Element> allElements, FormSession? formSession) {
    if (!formsEnabled && allElements.any(_isFormElement)) {
      ErrorReporter.instance.report(
        message: 'Form elements are disabled for this delivery method',
        level: 'warning',
        section: 'GravityElementsColumn.build',
        tags: {'category': 'forms'},
      );
    }

    final renderedElements = (formsEnabled ? allElements : allElements.where((element) => !element.isFormInput))
        .toList();
    final visibleElements = formSession == null ? renderedElements : formSession.visibleElements(renderedElements);

    final children = renderedElements.map((element) {
      final condition = element.visibleWhen;
      if (formSession == null || condition == null) {
        return _elementWidget(element, visibleElements);
      }
      final visible = evaluateCondition(condition, formSession.stateView);
      // Buttons come in complementary visibleWhen pairs («Не сейчас» /
      // «Отправить») and must swap in place instantly — a size animation
      // makes the incoming button crawl in from below the outgoing one.
      // A spacer works only as a direct child of the column.
      if (element.type == ElementType.button || element.type == ElementType.spacer) {
        return visible ? _elementWidget(element, visibleElements) : const SizedBox.shrink();
      }
      // Other conditional elements keep a stable slot in the column and
      // animate between content and a collapsed placeholder, so
      // state-driven appearance is smooth rather than an instant jump.
      return AnimatedSwitcher(
        duration: visibilityAnimationDuration,
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: VisibilitySizeTransition(sizeFactor: animation, child: child),
        ),
        child: visible ? _elementWidget(element, visibleElements) : const SizedBox.shrink(),
      );
    }).toList();

    if (!renderedElements.any((element) => element.type == ElementType.spacer)) {
      return Column(
        crossAxisAlignment: crossAxisAlignment,
        mainAxisAlignment: mainAxisAlignment,
        mainAxisSize: mainAxisSize,
        children: children,
      );
    }
    return SpacerColumn(
      crossAxisAlignment: crossAxisAlignment,
      mainAxisAlignment: mainAxisAlignment,
      mainAxisSize: mainAxisSize,
      children: children,
    );
  }

  Widget _elementWidget(Element element, List<Element> visibleElements) {
    return GravityElement(
      content: content,
      campaign: campaign,
      element: element,
      products: products,
      item: item,
      session: session,
      formsEnabled: formsEnabled,
      enabled: _isEnabled(element, visibleElements),
      onClickCallback: (onClick) {
        if (!formsEnabled && content.deliveryMethod != DeliveryMethod.snackBar && onClick.action == Action.submitForm) {
          return;
        }
        onClickCallback(element, onClick);
      },
    ).getWidget();
  }

  bool _isFormElement(Element element) {
    return element.isFormInput || (element.type == ElementType.button && content.deliveryMethod != DeliveryMethod.snackBar && element.onClick?.action == Action.submitForm);
  }

  bool _isEnabled(Element element, List<Element> visibleElements) {
    if (element.type != ElementType.button || element.onClick?.action != Action.submitForm) {
      return true;
    }

    if (content.deliveryMethod == DeliveryMethod.snackBar) return true;
    final formSession = session;
    if (!formsEnabled || formSession == null) return false;
    // Submitting/finished is deliberately not a disabled state: the submit
    // runs synchronously and the content is popped immediately, so greying
    // the button out would only show up as a flicker while the sheet closes.
    // Repeat clicks are already dropped by SubmitExecutor's own guard.

    return visibleElements
        .where((element) => element.isFormInput)
        .every(
          (element) => isInputValueValid(element, formSession.valueOf(element.attributeName!)),
        );
  }
}

/// Snackbar actions can dismiss without submitting a form; open_step owns navigation.
bool shouldSnackbarCloseOnClick(OnClick onClick) =>
    onClick.closeOnClick && onClick.action != Action.openStep;

/// Unknown actions honor closeOnClick outside an active form session.
/// SubmitForm owns form completion; openStep owns navigation. Callers with a
/// form session must ignore unknown actions while it protects a draft.
bool shouldAutoCloseOnClick(OnClick onClick) {
  return onClick.closeOnClick &&
      onClick.action != Action.openStep &&
      onClick.action != Action.submitForm;
}

/// Button-scoped variant for modal/bottom sheet/full screen, which always
/// auto-popped only on button clicks. Tooltip and snackbar images historically
/// dismiss on any clickable element. Snackbar uses [shouldSnackbarCloseOnClick].
bool shouldAutoPopOnClick(Element element, OnClick onClick) {
  // Like Android and iOS, any tap in an items container follows closeOnClick,
  // and close/cancel always close.
  if (element.type == ElementType.itemsContainer) {
    return onClick.action == Action.close ||
        onClick.action == Action.cancel ||
        shouldAutoCloseOnClick(onClick);
  }
  return element.type == ElementType.button && shouldAutoCloseOnClick(onClick);
}

/// Vertical size transition that grows from the top and keeps the child
/// horizontally centred — what `SizeTransition(alignment:
/// AlignmentDirectional.topCenter)` does. That parameter only exists from
/// Flutter 3.44, and the older `axisAlignment` pins the child to the start
/// edge, so the transition is built the same way SizeTransition builds it.
class VisibilitySizeTransition extends AnimatedWidget {
  const VisibilitySizeTransition({super.key, required Animation<double> sizeFactor, this.child})
    : super(listenable: sizeFactor);

  final Widget? child;

  Animation<double> get sizeFactor => listenable as Animation<double>;

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: Align(
        alignment: AlignmentDirectional.topCenter,
        heightFactor: math.max(sizeFactor.value, 0.0),
        child: child,
      ),
    );
  }
}
