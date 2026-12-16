Map<String, dynamic> productSlot(int index, {String baseUrl = ''}) => {
  'item': {'id': 'product-$index'},
  'fallback': false,
  'strId': 100 + index,
  'slotId': 'slot-$index',
  'events': [
    {
      'type': 'visible_impression',
      'urls': ['$baseUrl/slot/$index/impression'],
    },
    {
      'type': 'click',
      'urls': ['$baseUrl/slot/$index/click'],
    },
  ],
};

Map<String, dynamic> productSlotsContent(
  List<Object?> slots, {
  String delivery = 'inline',
}) => {
  'contentId': 'products-content',
  'deliveryMethod': delivery,
  'contentType': 'native',
  'variables': {
    'frameUI': {'container': <String, dynamic>{}},
    'elements': [
      {
        'type': 'products-container',
        'style': {
          'productContainerType': 'row',
          'size': {'height': 80},
        },
      },
    ],
  },
  'products': {'strategyId': 'strategy', 'fallback': false, 'slots': slots},
};

Map<String, dynamic> productSlotsCampaign(
  List<Object?> slots, {
  String? selector = 'products',
  String delivery = 'inline',
}) => {
  'selector': selector,
  'payload': [
    {
      'campaignId': 'products-campaign',
      'experienceId': 'exp',
      'variationId': 'var',
      'decisionId': 'decision',
      'contents': [productSlotsContent(slots, delivery: delivery)],
    },
  ],
};
