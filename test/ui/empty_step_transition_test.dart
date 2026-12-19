import 'dart:convert';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/modal_impression.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_content.dart';
import '../fixtures/form_step_campaign.dart';

class _Products extends ProductWidgetBuilder {
  const _Products();
  @override
  Widget build({
    required BuildContext context,
    required Slot product,
    required CampaignContent content,
    required Campaign campaign,
  }) => const SizedBox();
}

class _OnPop extends NavigatorObserver {
  VoidCallback? callback;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      callback?.call();
}

void main() {
  for (final height in [0, -1, 90]) {
    testWidgets(
      'image-only tooltip keeps released behavior for height $height',
      (tester) async {
        final raw = formStepCampaign('tooltip', 'modal');
        raw['payload'][0]['contents'][0]['variables'] = {
          'frameUI': {
            'container': {
              'style': {
                'backgroundImage': 'http://127.0.0.1/image',
                'size': {'width': 160, 'height': height},
              },
            },
          },
        };
        final campaign = Campaign.fromJson(
          jsonDecode(jsonEncode(raw)) as Map<String, dynamic>,
        );
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: Text('host'))),
        );
        TooltipOverlay.show(
          context: tester.element(find.text('host')),
          content: campaign.payload.first.contents.first,
          campaign: campaign,
          config: TooltipConfig(),
          selector: 'tip',
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(TooltipContent), findsNothing);
        expect(ModalImpression.hasLivePresentation, isFalse);
      },
    );
  }
  testWidgets('failed step after builder removal releases presentation slot', (
    tester,
  ) async {
    ErrorReporter.disableNetworkForTests = true;
    final sdk = GravitySDK.instance;
    sdk.productWidgetBuilder = const _Products();
    addTearDown(() => sdk.productWidgetBuilder = null);
    final raw = formStepCampaign('modal', 'modal');
    raw['payload'][0]['contents'][1]['products'] = {
      'strategyId': 's',
      'fallback': false,
      'slots': [
        {'item': {}, 'fallback': false, 'strId': 1},
      ],
    };
    raw['payload'][0]['contents'][1]['variables']['elements'] = [
      {
        'type': 'products-container',
        'style': {
          'size': {'height': 60},
        },
      },
    ];
    final campaign = Campaign.fromJson(
      jsonDecode(jsonEncode(raw)) as Map<String, dynamic>,
    );
    final observer = _OnPop();
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [observer],
        home: const Scaffold(body: Text('host')),
      ),
    );
    final host = tester.element(find.text('host'));
    sdk.openStep(
      context: host,
      onClick: OnClick(action: Action.openStep, step: 1),
      currentContent: CampaignContent.fromJson({
        'contentId': 'inline',
        'contentType': 'native',
        'deliveryMethod': 'inline',
      }),
      campaign: campaign,
    );
    await tester.pumpAndSettle();
    final source = tester.element(find.byType(GravityElementsColumn));
    final column = tester.widget<GravityElementsColumn>(
      find.byType(GravityElementsColumn),
    );
    observer.callback = () => sdk.productWidgetBuilder = null;
    sdk.openStep(
      context: source,
      onClick: OnClick(action: Action.openStep, step: 2),
      currentContent: column.content,
      campaign: campaign,
      session: column.session,
    );
    await tester.pumpAndSettle();
    expect(ModalImpression.hasLivePresentation, isFalse);
    expect(column.session!.isFinished, isTrue);
    sdk.openStep(
      context: host,
      onClick: OnClick(action: Action.openStep, step: 3),
      currentContent: CampaignContent.fromJson({
        'contentId': 'inline',
        'contentType': 'native',
        'deliveryMethod': 'inline',
      }),
      campaign: campaign,
    );
    await tester.pumpAndSettle();
    expect(find.text('Valid destination'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
