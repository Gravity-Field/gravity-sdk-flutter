import 'package:flutter/material.dart' hide Action;
import 'package:gravity_sdk/src/forms/form_session.dart';
import 'package:gravity_sdk/src/models/internal/campaign_content.dart';
import 'package:gravity_sdk/src/utils/content_events_service.dart';
import 'package:gravity_sdk/src/ui/widgets/modal_appearance.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';

import '../../../models/external/campaign.dart';
import '../../../models/internal/item_card.dart';
import '../../../models/actions/action.dart';
import '../../../models/internal/drag_handle.dart';
import '../../../utils/on_click_handler.dart';
import '../../../utils/in_app_route.dart';
import '../../widgets/close_button.dart';
import '../../widgets/gravity_elements_column.dart';

class BottomSheetContent extends StatefulWidget {
  final CampaignContent content;
  final Campaign campaign;
  final FormSession? session;
  final ModalImpression? impression;
  final ContentItem? item;

  const BottomSheetContent({
    super.key,
    required this.content,
    required this.campaign,
    this.session,
    this.impression,
    this.item,
  });

  @override
  State<BottomSheetContent> createState() => _BottomSheetContentState();
}

class _BottomSheetContentState extends State<BottomSheetContent> {
  late final OnClickHandler onClickHandler;
  bool _closingUnknownAction = false;
  late final ModalImpression impression;

  @override
  void initState() {
    super.initState();
    impression =
        widget.impression ??
        ContentEventsService.instance.createModalImpression(
          content: widget.content,
          campaign: widget.campaign,
        );

    onClickHandler = OnClickHandler(
      campaign: widget.campaign,
      content: widget.content,
      session: widget.session,
      impression: impression,
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      ContentEventsService.instance.sendContentImpression(
        campaign: widget.campaign,
        content: widget.content,
      );
    });
  }

  @override
  Widget build(BuildContext context) => ModalImpressionScope(
    impression: impression,
    child: Builder(builder: _buildContent),
  );

  Widget _buildContent(BuildContext context) {
    InAppRoute.register(context, widget.content.contentId);
    final frameUi = widget.content.variables.frameUI;
    final container = frameUi?.container;
    final close = frameUi?.close;
    final products = widget.content.products;
    final backgroundImage = container?.style?.backgroundImage;
    final fit = container?.style?.backgroundFit ?? BoxFit.cover;
    final dragHandle = frameUi?.dragHandle;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: ModalAppearance(
        impression: impression,
        child: _sheetBody(
          dragHandle,
          SingleChildScrollView(
            child: Stack(
              children: [
                if (backgroundImage != null)
                  Positioned.fill(
                    child: Image.network(
                      backgroundImage,
                      fit: fit,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  ),
                Padding(
                  padding: EdgeInsets.only(
                    left: container?.style?.padding?.left ?? 0,
                    right: container?.style?.padding?.right ?? 0,
                    top: container?.style?.padding?.top ?? 0,
                    bottom: container?.style?.padding?.bottom ?? 0,
                  ),
                  child: GravityElementsColumn(
                    content: widget.content,
                    campaign: widget.campaign,
                    products: products,
                    item: widget.item,
                    session: widget.session,
                    formsEnabled: true,
                    crossAxisAlignment:
                        container?.style?.contentAlignment
                            ?.toCrossAxisAlignment() ??
                        CrossAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    onClickCallback: (element, action) {
                      if (!InAppRoute.canAct(context)) return;
                      if (action.action == Action.unknown) {
                        // The session owns draft protection across campaign steps.
                        // Ignore taps while protected or while this route is closing.
                        if (widget.session?.protectsUnknownAction == true ||
                            _closingUnknownAction ||
                            ModalRoute.isCurrentOf(context) == false) {
                          return;
                        }
                        if (shouldAutoPopOnClick(element, action)) {
                          _closingUnknownAction = true;
                        }
                      }
                      final shouldPop = shouldAutoPopOnClick(element, action);
                      onClickHandler.handeOnClick(
                        action,
                        context,
                        explicitClose:
                            shouldPop &&
                            (action.action == Action.close ||
                                action.action == Action.cancel),
                      );
                      if (shouldPop) {
                        InAppRoute.close(context);
                      }
                    },
                  ),
                ),
                if (close != null)
                  GravityCloseButtonWidget(
                    close: close,
                    onClickCallback: (action) {
                      if (!InAppRoute.canAct(context)) return;
                      if (action.action == Action.openStep) {
                        onClickHandler.handeOnClick(action, context);
                        return;
                      }
                      impression.explicitClose();
                      onClickHandler.handeOnClick(
                        action,
                        context,
                        explicitClose: true,
                      );
                      if (action.action != Action.openStep ||
                          action.closeOnClick) {
                        InAppRoute.close(context);
                      }
                    },
                    onClose: () {
                      if (!InAppRoute.canAct(context)) return;
                      impression.explicitClose();
                      onClickHandler.finishExplicitClose();
                      InAppRoute.close(context);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The handle lives outside the scrollable so it stays pinned while the
  /// content scrolls. Flexible (not Expanded) keeps the sheet wrapping its
  /// content height — isScrollControlled sheets would otherwise stretch to
  /// full screen — while still bounding tall content so it can scroll.
  Widget _sheetBody(DragHandle? dragHandle, Widget scrollableContent) {
    if (dragHandle == null) return scrollableContent;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: dragHandle.margin,
          child: Container(
            key: const ValueKey('gravityDragHandle'),
            width: dragHandle.width,
            height: dragHandle.height,
            decoration: BoxDecoration(
              color: dragHandle.color,
              borderRadius: BorderRadius.circular(dragHandle.cornerRadius),
            ),
          ),
        ),
        Flexible(child: scrollableContent),
      ],
    );
  }
}
