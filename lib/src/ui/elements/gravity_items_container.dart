import 'dart:math' as math;

import 'package:flutter/material.dart' hide Action, Element;

import '../../models/actions/action.dart';
import '../../models/actions/on_click.dart';
import '../../models/external/campaign.dart';
import '../../models/internal/campaign_content.dart';
import '../../models/internal/element.dart';
import '../../models/internal/item_card.dart';
import '../../models/internal/style.dart';
import '../widgets/spacer_column.dart';
import 'gravity_element.dart';

/// A horizontal row with one card per content item.
class GravityItemsContainer extends StatelessWidget {
  final Element element;
  final CampaignContent content;
  final Campaign campaign;
  final Function(OnClick) onClickCallback;

  const GravityItemsContainer({
    super.key,
    required this.element,
    required this.content,
    required this.campaign,
    required this.onClickCallback,
  });

  @override
  Widget build(BuildContext context) {
    final items = content.items;
    final itemCard = element.itemCard;
    if (items == null || itemCard == null) return const SizedBox.shrink();

    final style = element.style;
    final margin = style?.margin;
    final padding = EdgeInsets.only(
      left: style?.padding?.left ?? 0,
      right: style?.padding?.right ?? 0,
      top: style?.padding?.top ?? 0,
      bottom: style?.padding?.bottom ?? 0,
    );
    // Every card has the template's fixed size, so a row without a configured
    // height knows its own one and stays lazy.
    final cardHeight = items.isEmpty ? 0.0 : _cardSize(itemCard).height;
    final height = style?.size?.height ?? cardHeight + padding.vertical;

    return Container(
      margin: EdgeInsets.only(
        left: margin?.left ?? 0,
        right: margin?.right ?? 0,
        top: margin?.top ?? 0,
        bottom: margin?.bottom ?? 0,
      ),
      color: style?.backgroundColor,
      height: math.max(0, height),
      child: ListView.separated(
        padding: padding,
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        itemBuilder: (context, index) => Align(
          alignment: Alignment.topCenter,
          child: _GravityItemCard(
            item: items[index],
            itemCard: itemCard,
            content: content,
            campaign: campaign,
            onClickCallback: (onClick) => onClickCallback(onClick.withItemId(items[index].id)),
          ),
        ),
        separatorBuilder: (context, index) => SizedBox(width: style?.rowSpacing ?? 0),
      ),
    );
  }
}

Size _cardSize(ItemCard itemCard) {
  final size = itemCard.template.frameUI?.container.style?.size;
  return Size(math.max(0, size?.width ?? 0), math.max(0, size?.height ?? 0));
}

class _GravityItemCard extends StatelessWidget {
  final ContentItem item;
  final ItemCard itemCard;
  final CampaignContent content;
  final Campaign campaign;
  final Function(OnClick) onClickCallback;

  const _GravityItemCard({
    required this.item,
    required this.itemCard,
    required this.content,
    required this.campaign,
    required this.onClickCallback,
  });

  @override
  Widget build(BuildContext context) {
    final container = itemCard.template.frameUI?.container;
    final style = container?.style;
    final padding = style?.padding;
    final backgroundImage = style?.backgroundImage;
    final onClick = container?.onClick;
    final elements = itemCard.template.elements;

    final hasSpacer = elements.any(
      (element) => element.type == ElementType.spacer && (element.style?.weight ?? 1) > 0,
    );
    final freeHeight = _cardSize(itemCard).height - (padding?.top ?? 0) - (padding?.bottom ?? 0);
    final column = SpacerColumn(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: style?.contentAlignment?.toCrossAxisAlignment() ?? CrossAxisAlignment.center,
      children: [
        for (final element in elements)
          if (_supportedInCard(element.type))
            GravityElement(
              content: content,
              campaign: campaign,
              element: element,
              item: item,
              inItemCard: true,
              enabled: element.onClick?.action != Action.submitForm,
              onClickCallback: onClickCallback,
            ).getWidget(),
      ],
    );
    // Content taller than the card is clipped.
    final body = SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: hasSpacer ? math.max(0, freeHeight) : 0),
        child: column,
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onClick == null ? null : () => onClickCallback(onClick),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(style?.cornerRadius ?? 0),
        child: Container(
          width: _cardSize(itemCard).width,
          height: _cardSize(itemCard).height,
          color: style?.backgroundColor ?? Theme.of(context).colorScheme.surface,
          child: Stack(
            children: [
              if (backgroundImage != null)
                Positioned.fill(
                  child: Image.network(
                    backgroundImage,
                    fit: style?.backgroundFit ?? BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                ),
              Positioned.fill(
                left: padding?.left ?? 0,
                right: padding?.right ?? 0,
                top: padding?.top ?? 0,
                bottom: padding?.bottom ?? 0,
                child: Align(
                  alignment: switch (style?.verticalAlignment) {
                    null || GravityVerticalAlignment.start => Alignment.topCenter,
                    GravityVerticalAlignment.center => Alignment.center,
                    GravityVerticalAlignment.end => Alignment.bottomCenter,
                  },
                  child: SizedBox(width: double.infinity, child: body),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static bool _supportedInCard(ElementType type) => switch (type) {
    ElementType.image ||
    ElementType.text ||
    ElementType.button ||
    ElementType.webview ||
    ElementType.spacer => true,
    _ => false,
  };
}
