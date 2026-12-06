Map<String, Object?> submitButton(String label, int step) => {
  'type': 'button',
  'text': label,
  'style': <String, dynamic>{},
  'onClick': {
    'action': 'submit_form',
    'event': {'type': 'answer', 'name': label},
    'default': {
      'do': [
        {'effect': 'open_step', 'step': step},
      ],
    },
  },
};

Map<String, dynamic> formStepCampaign(
  String hostMethod,
  String targetMethod, {
  int unsupportedStep = 2,
  String? targetTemplate,
  bool targetFrameUI = false,
}) {
  return {
    'payload': [
      {
        'campaignId': 'd5',
        'experienceId': 'e',
        'variationId': 'v',
        'decisionId': 'd',
        'contents': [
          {
            'contentId': 'source',
            'step': 1,
            'contentType': 'native',
            'deliveryMethod': hostMethod,
            'variables': {
              'frameUI': {
                'container': {'style': <String, dynamic>{}},
              },
              'elements': [
                {
                  'type': 'text-input',
                  'attributeName': 'answer',
                  'placeholder': 'Answer',
                  'style': <String, dynamic>{},
                },
                submitButton('Unsupported step', unsupportedStep),
                submitButton('Valid step', 3),
              ],
            },
          },
          {
            'contentId': 'unsupported',
            'step': 2,
            'contentType': 'native',
            'deliveryMethod': targetMethod,
            'templateSystemName': ?targetTemplate,
            'variables': {
              if (targetFrameUI)
                'frameUI': {
                  'container': {'style': <String, dynamic>{}},
                },
              'elements': [
                {
                  'type': 'text',
                  'text': 'Unsupported destination',
                  'style': <String, dynamic>{},
                },
              ],
            },
          },
          {
            'contentId': 'valid',
            'step': 3,
            'contentType': 'native',
            'deliveryMethod': 'modal',
            'variables': {
              'frameUI': {
                'container': {'style': <String, dynamic>{}},
              },
              'elements': [
                {
                  'type': 'text',
                  'text': 'Valid destination',
                  'style': <String, dynamic>{},
                },
              ],
            },
          },
        ],
      },
    ],
  };
}
