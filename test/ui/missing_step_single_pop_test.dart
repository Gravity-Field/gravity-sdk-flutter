import 'dart:convert';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/ui/widgets/close_button.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    GravitySDK.instance.apiKey = 'test';
    GravitySDK.instance.section = 'test';
  });

  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final closeButton in [false, true]) {
      for (final closeOnClick in [false, true]) {
        testWidgets(
          '$method missing step closes own route once (closeButton=$closeButton, closeOnClick=$closeOnClick)',
          (tester) async {
            final navigator = GlobalKey<NavigatorState>();
            await tester.pumpWidget(
              MaterialApp(
                navigatorKey: navigator,
                home: const Scaffold(body: Text('root')),
              ),
            );
            navigator.currentState!.push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('host page')),
              ),
            );
            await tester.pumpAndSettle();
            final host = tester.element(find.text('host page'));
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
                          'contentId': 'target',
                          'step': 1,
                          'contentType': 'native',
                          'deliveryMethod': method,
                          'variables': {
                            'frameUI': {
                              'container': {'style': {}},
                              'close': {
                                'onClick': {
                                  'action': 'open_step',
                                  'step': 99,
                                  'closeOnClick': true,
                                },
                              },
                            },
                            'elements': [
                              {'type': 'text', 'text': 'target', 'style': {}},
                            ],
                          },
                        },
                      ],
                    },
                  ],
                }),
              ),
            );
            final contents = campaign.payload.first.contents;
            GravitySDK.instance.openStep(
              context: host,
              onClick: OnClick(action: Action.openStep, step: 1),
              currentContent: contents.first,
              campaign: campaign,
            );
            await tester.pumpAndSettle();
            final target = tester.element(find.text('target'));
            final action = OnClick(
              action: Action.openStep,
              step: 99,
              closeOnClick: closeOnClick,
            );
            if (closeButton) {
              tester
                  .widget<GravityCloseButtonWidget>(
                    find.byType(GravityCloseButtonWidget),
                  )
                  .onClickCallback(action);
            } else {
              for (var i = 0; i < 2; i++) {
                GravitySDK.instance.openStep(
                  context: target,
                  onClick: action,
                  currentContent: contents.last,
                  campaign: campaign,
                );
              }
            }
            await tester.pumpAndSettle();
            if (closeOnClick) {
              expect(find.text('host page'), findsOneWidget);
              expect(find.text('target'), findsNothing);
            } else {
              expect(find.text('target'), findsOneWidget);
            }
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }
  }
}
