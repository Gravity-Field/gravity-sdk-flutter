import 'dart:convert';

import 'package:flutter/material.dart' hide Element;
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/utils/product_events_service.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:gravity_sdk/src/utils/product_impression_ledger.dart';
import 'package:gravity_sdk/src/utils/inline_content_owner.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../models/internal/product_container_type.dart';

class GravityProductsContainer extends StatefulWidget {
  final Element element;
  final Products products;
  final Campaign campaign;
  final CampaignContent content;

  const GravityProductsContainer({
    super.key,
    required this.element,
    required this.products,
    required this.campaign,
    required this.content,
  });

  @override
  State<GravityProductsContainer> createState() => _GravityProductsContainerState();
}

class _GravityProductsContainerState extends State<GravityProductsContainer> {
  var _ownLedger = ProductImpressionLedger();
  Set<Object> _visibleProductIds = {};

  static String _scopeOf(GravityProductsContainer container) => jsonEncode([
    container.content.contentId,
    container.campaign.selector,
    for (final payload in container.campaign.payload)
      [payload.campaignId, payload.experienceId, payload.variationId, payload.decisionId],
  ]);

  @override
  void didUpdateWidget(covariant GravityProductsContainer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_scopeOf(oldWidget) != _scopeOf(widget)) {
      _ownLedger = ProductImpressionLedger();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ledger = ProductImpressionScope.maybeOf(context) ??
        ModalImpressionScope.maybeOf(context)?.productImpressions ?? _ownLedger;
    _visibleProductIds = ledger.forScope(_scopeOf(widget));
    final slots = widget.products.slots;

    // A container without products takes no space at all: no configured
    // height, margin, padding or background.
    if (slots == null || slots.isEmpty) return const SizedBox.shrink();

    final productContainerType = widget.element.style?.productContainerType ?? ProductContainerType.row;

    if (productContainerType == ProductContainerType.grid) {
      return _buildGridLayout(slots);
    }

    final margin = widget.element.style?.margin;
    return Container(
      margin: EdgeInsets.only(
        left: margin?.left ?? 0,
        right: margin?.right ?? 0,
        top: margin?.top ?? 0,
        bottom: margin?.bottom ?? 0,
      ),
      color: widget.element.style?.backgroundColor,
      child: _buildRowLayout(slots),
    );
  }

  Widget _buildRowLayout(List<Slot> slots) {
    final height = widget.element.style?.size?.height;
    final padding = widget.element.style?.padding != null
        ? EdgeInsets.only(
            left: widget.element.style!.padding!.left,
            right: widget.element.style!.padding!.right,
            top: widget.element.style!.padding!.top,
            bottom: widget.element.style!.padding!.bottom,
          )
        : const EdgeInsets.symmetric(horizontal: 16);

    // A lazy list cannot size itself to products of unknown height.
    if (height == null) {
      return SizedBox(
        width: double.infinity,
        child: SingleChildScrollView(
          padding: padding,
          scrollDirection: Axis.horizontal,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (index, slot) in slots.indexed) ...[
                if (index > 0) const SizedBox(width: 8),
                _buildProductItem(context, slot, index),
              ],
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: height,
      child: ListView.separated(
        padding: padding,
        scrollDirection: Axis.horizontal,
        itemCount: slots.length,
        itemBuilder: (context, index) {
          return _buildProductItem(context, slots[index], index);
        },
        separatorBuilder: (context, index) {
          return const SizedBox(width: 8);
        },
      ),
    );
  }

  Widget _buildGridLayout(List<Slot> slots) {
    final gridSettings = widget.element.style?.gridSettings;
    final columns = gridSettings?.columnsCount ?? 2;
    final horizontalSpacing = gridSettings?.horizontalSpacingValue ?? 8.0;
    final verticalSpacing = gridSettings?.verticalSpacingValue ?? 8.0;

    return Padding(
      padding: widget.element.style?.padding != null
          ? EdgeInsets.only(
              left: widget.element.style!.padding!.left,
              right: widget.element.style!.padding!.right,
              top: widget.element.style!.padding!.top,
              bottom: widget.element.style!.padding!.bottom,
            )
          : EdgeInsets.zero,
      child: GridView.builder(
        physics: const NeverScrollableScrollPhysics(),
        shrinkWrap: true,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: horizontalSpacing,
          mainAxisSpacing: verticalSpacing,
          childAspectRatio: 1.0,
        ),
        itemCount: slots.length,
        itemBuilder: (context, index) {
          return _buildProductItem(context, slots[index], index);
        },
      ),
    );
  }

  Widget _buildProductItem(BuildContext context, Slot slot, int index) {
    final productBuilder = GravitySDK.instance.productWidgetBuilder;

    if (productBuilder == null) {
      return SizedBox.shrink();
    }

    final productWidget = productBuilder.build(
      context: context,
      product: slot,
      content: widget.content,
      campaign: widget.campaign,
    );

    return VisibilityDetector(
      key: ValueKey((this, _scopeOf(widget), slot.slotId, index)),
      onVisibilityChanged: (info) {
        final Object identity = slot.slotId == null ? (index: index) : (slot: slot.slotId!);
        if (!mounted || !InlineContentOwner.isCurrent(widget.content) || _visibleProductIds.contains(identity)) return;

        var visiblePercentage = info.visibleFraction * 100;
        if (visiblePercentage >= 50) {
          _visibleProductIds.add(identity);
          ProductEventsService.instance.sendProductVisibleImpression(
            slot: slot,
            content: widget.content,
            campaign: widget.campaign,
          );
        }
      },
      child: productWidget,
    );
  }
}
