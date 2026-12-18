import 'package:flutter/material.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/on_click_handler.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../../utils/content_events_service.dart';
import '../../../utils/inline_content_owner.dart';
import '../../../utils/product_impression_ledger.dart';
import '../../widgets/gravity_elements_column.dart';

class InlineListImpressionState {
  final productImpressions = ProductImpressionLedger();
  bool hasImpression = false;
  bool hasBeenVisible = false;
}

class InlineContent extends StatefulWidget {
  final CampaignContent content;
  final Campaign campaign;
  final InlineListImpressionState? listImpressionState;

  const InlineContent({super.key, required this.content, required this.campaign, this.listImpressionState});

  @override
  State<InlineContent> createState() => _InlineContentState();
}

class _InlineContentState extends State<InlineContent> {
  late final _productImpressions = widget.listImpressionState?.productImpressions ?? ProductImpressionLedger();
  late final OnClickHandler onClickHandler;
  bool _hasBeenVisible = false;

  @override
  void initState() {
    super.initState();

    onClickHandler = OnClickHandler(campaign: widget.campaign, content: widget.content);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !InlineContentOwner.isCurrent(widget.content)) return;
      final state = widget.listImpressionState;
      if (state?.hasImpression == true) return;
      if (state != null) state.hasImpression = true;
      ContentEventsService.instance.sendContentImpression(campaign: widget.campaign, content: widget.content);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!InlineContentOwner.isCurrent(widget.content)) return const SizedBox.shrink();
    final frameUi = widget.content.variables.frameUI;
    final container = frameUi?.container;
    final products = widget.content.products;
    final contentId = widget.content.contentId;

    final backgroundImage = container?.style?.backgroundImage;
    final backgroundColor = container?.style?.backgroundColor;
    final fit = container?.style?.backgroundFit ?? BoxFit.cover;
    final cornerRadius = container?.style?.cornerRadius ?? 0;

    return VisibilityDetector(
      key: widget.listImpressionState == null
          ? ValueKey(contentId)
          : ObjectKey(widget.listImpressionState),
      onVisibilityChanged: (info) {
        if (!mounted || !InlineContentOwner.isCurrent(widget.content) || _hasBeenVisible || widget.listImpressionState?.hasBeenVisible == true) return;

        var visiblePercentage = info.visibleFraction * 100;
        if (visiblePercentage >= 50) {
          _hasBeenVisible = true;
          final state = widget.listImpressionState;
          if (state != null) state.hasBeenVisible = true;
          ContentEventsService.instance.sendContentVisibleImpression(
            campaign: widget.campaign,
            content: widget.content,
          );
        }
      },
      child: Container(
        height: container?.style?.size?.height,
        width: container?.style?.layoutWidth == GravityLayoutWidth.matchParent ? double.infinity : null,
        margin: EdgeInsets.only(
          left: container?.style?.margin?.left ?? 0,
          right: container?.style?.margin?.right ?? 0,
          top: container?.style?.margin?.top ?? 0,
          bottom: container?.style?.margin?.bottom ?? 0,
        ),
        padding: EdgeInsets.only(
          left: container?.style?.padding?.left ?? 0,
          right: container?.style?.padding?.right ?? 0,
          top: container?.style?.padding?.top ?? 0,
          bottom: container?.style?.padding?.bottom ?? 0,
        ),
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(cornerRadius),
          image: backgroundImage != null ? DecorationImage(image: NetworkImage(backgroundImage), fit: fit) : null,
        ),
        clipBehavior: Clip.hardEdge,
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          child: ProductImpressionScope(
            ledger: _productImpressions,
            child: GravityElementsColumn(
              content: widget.content,
              campaign: widget.campaign,
              products: products,
              formsEnabled: false,
              crossAxisAlignment: container?.style?.contentAlignment?.toCrossAxisAlignment() ?? CrossAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              onClickCallback: (element, action) =>
                  onClickHandler.handeOnClick(action, context),
            ),
          ),
        ),
      ),
    );
  }
}
