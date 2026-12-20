import 'package:flutter/material.dart' hide Element, Action;
import 'package:gravity_sdk/src/forms/form_session.dart';
import 'package:gravity_sdk/src/models/actions/on_click.dart';
import 'package:gravity_sdk/src/models/internal/campaign_content.dart';

import '../../models/external/campaign.dart';
import '../../models/internal/element.dart';
import '../../models/internal/item_card.dart';
import '../../models/internal/products.dart';
import '../../models/internal/style.dart';
import 'gravity_button.dart';
import 'gravity_image.dart';
import 'gravity_items_container.dart';
import 'gravity_option_select.dart';
import 'gravity_products_container.dart';
import 'gravity_text.dart';
import 'gravity_text_input.dart';
import 'gravity_webview.dart';

class GravityElement {
  final CampaignContent content;
  final Campaign campaign;
  final Element element;
  final Function(OnClick) onClickCallback;
  final Products? products;
  final FormSession? session;
  final bool formsEnabled;
  final bool enabled;

  /// When set, texts and image sources are keys of [ContentItem.values].
  final ContentItem? item;
  final bool inItemCard;

  GravityElement({
    required this.content,
    required this.campaign,
    required this.element,
    required this.onClickCallback,
    this.products,
    this.session,
    this.formsEnabled = false,
    this.enabled = true,
    this.item,
    this.inItemCard = false,
  });

  Widget getWidget() {
    switch (element.type) {
      case ElementType.image:
        return GravityImageWidget(
          element: _boundElement,
          onClickCallback: onClickCallback,
        );
      case ElementType.text:
        return GravityText(
          element: _boundElement,
          wrapByDefault: inItemCard,
          onClickCallback: onClickCallback,
        );
      case ElementType.button:
        return GravityButton(
          element: _boundElement,
          enabled: enabled,
          onClickCallback: onClickCallback,
        );
      case ElementType.spacer:
        // Content scrolls, so there is no free height to fill; a flexible child
        // in such a column fails a debug assertion.
        return const SizedBox.shrink();

      case ElementType.productsContainer:
        if (products == null) return SizedBox.shrink();
        return GravityProductsContainer(
          element: element,
          products: products!,
          campaign: campaign,
          content: content,
        );
      case ElementType.itemsContainer:
        return GravityItemsContainer(
          element: element,
          content: content,
          campaign: campaign,
          onClickCallback: onClickCallback,
        );
      case ElementType.webview:
        return GravityWebView(element: element);
      case ElementType.optionSelect:
        if (session == null || !formsEnabled) return SizedBox.shrink();
        return GravityOptionSelect(
          element: element,
          session: session!,
          onClickCallback: onClickCallback,
        );
      case ElementType.textInput:
        if (session == null || !formsEnabled) return SizedBox.shrink();
        return GravityTextInput(element: element, session: session!);
      case ElementType.unknown:
        return SizedBox.shrink();
    }
  }

  Element get _boundElement {
    final values = item?.values;
    if (values == null) return element;
    return Element(
      type: element.type,
      text: values[element.text],
      src: values[element.src],
      style: element.style ?? Style(),
      onClick: element.onClick,
    );
  }
}
