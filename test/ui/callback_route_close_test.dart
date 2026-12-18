import 'dart:convert';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/forms/submit_executor.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/widgets/close_button.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    GravitySDK.instance.apiKey = 'local';
    GravitySDK.instance.section = 'local';
  });
  tearDown(() {
    GravitySDK.instance.gravityEventCallback = null;
    GravityRepo.eventOverride = null;
  });
  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final submit in [false, true]) {
      testWidgets(
        '$method closes owned route beneath callback screen (submit=$submit)',
        (tester) async {
          final navigator = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            MaterialApp(
              navigatorKey: navigator,
              home: const Scaffold(body: Text('host')),
            ),
          );
          final campaign = Campaign.fromJson(
            jsonDecode(
              jsonEncode({
                'payload': [
                  {
                    'campaignId': 'c',
                    'experienceId': 'e',
                    'variationId': 'v',
                    'decisionId': 'd',
                    'contents': [
                      {
                        'contentId': 'inline',
                        'contentType': 'native',
                        'deliveryMethod': 'inline',
                        'variables': {},
                      },
                      {
                        'contentId': 'sdk',
                        'step': 1,
                        'contentType': 'native',
                        'deliveryMethod': method,
                        'variables': {
                          'frameUI': {
                            'container': {'style': {}},
                            'close': {},
                          },
                          'elements': [
                            {
                              'type': 'text',
                              'text': 'SDK surface',
                              'style': {},
                            },
                          ],
                        },
                      },
                    ],
                  },
                ],
              }),
            ),
          );
          GravitySDK.instance.openStep(
            context: tester.element(find.text('host')),
            onClick: OnClick(action: Action.openStep, step: 1),
            currentContent: campaign.payload.first.contents.first,
            campaign: campaign,
          );
          await tester.pumpAndSettle();
          final context = tester.element(find.text('SDK surface'));
          final route = ModalRoute.of(context)!;
          void pushHost() => navigator.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('callback screen')),
            ),
          );
          if (submit) {
            GravityRepo.eventOverride = (_, _) async {
              pushHost();
              return const CampaignIdsResponse(user: User());
            };
            final column = tester.widget<GravityElementsColumn>(
              find.byType(GravityElementsColumn),
            );
            await SubmitExecutor().execute(
              onClick: OnClick.fromJson({
                'action': 'submit_form',
                'event': {'type': 'test', 'name': 'close'},
                'default': {
                  'do': [
                    {'effect': 'close'},
                  ],
                },
              }),
              content: column.content,
              campaign: campaign,
              session: column.session!,
              context: context,
            );
          } else {
            GravitySDK.instance.gravityEventCallback = (event) {
              if (event is FollowUrlEvent) pushHost();
            };
            final close = tester.widget<GravityCloseButtonWidget>(
              find.byType(GravityCloseButtonWidget),
            );
            close.onClickCallback(
              OnClick.fromJson({
                'action': 'follow_url',
                'url': 'https://example.test',
              }),
            );
          }
          await tester.pumpAndSettle();
          expect(find.text('callback screen'), findsOneWidget);
          expect(
            route.isActive,
            isFalse,
            reason: 'SDK route must be removed under the host screen',
          );
          navigator.currentState!.pop();
          await tester.pumpAndSettle();
          expect(find.text('host'), findsOneWidget);
          expect(find.text('SDK surface'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
