import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/forms/submit_executor.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../fixtures/form_step_campaign.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.none);
    GravitySDK.instance.apiKey = 'local';
    GravitySDK.instance.section = 'local';
  });
  tearDown(() {
    GravityRepo.eventOverride = null;
    GravitySDK.instance.gravityEventCallback = null;
  });
  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final mode in ['missing', 'transition', 'history', 'unrenderable', 'inline']) {
      testWidgets(
        '$method close $mode preserves session until terminal dismissal',
        (tester) async {
          final events = <TrackingEvent>[];
          GravitySDK.instance.gravityEventCallback = events.add;
          var submits = 0;
          GravityRepo.eventOverride = (_, _) async {
            submits++;
            return const CampaignIdsResponse(user: User());
          };
          final raw = formStepCampaign(method, 'modal');
          if (mode == 'inline') {
            raw['payload'][0]['contents'][1]['deliveryMethod'] = 'inline';
          }
        if (mode == 'unrenderable') {
          raw['payload'][0]['contents'][1]['variables']['elements'] = [{'type': 'unknown'}];
        }
          raw['payload'][0]['contents'][0]['variables']['frameUI']['close'] = {
            if (mode != 'history')
              'onClick': {
                'action': 'open_step',
                'step': mode == 'missing' ? 99 : 2,
                'closeOnClick': false,
              },
          };
          final campaign = Campaign.fromJson(raw);
          await tester.pumpWidget(
            const MaterialApp(home: Scaffold(body: Text('host'))),
          );
          final host = tester.element(find.text('host'));
          GravitySDK.instance.openStep(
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
          final column = tester.widget<GravityElementsColumn>(
            find.byType(GravityElementsColumn),
          );
          final session = column.session!;
          final context = tester.element(find.byType(GravityElementsColumn));
          if (mode == 'history') {
            ModalRoute.of(context)!.addLocalHistoryEntry(LocalHistoryEntry());
          }
          await tester.tap(find.byIcon(Icons.close));
          await tester.pumpAndSettle();
          if (mode == 'history') {
            if (find.byIcon(Icons.close).evaluate().isNotEmpty) {
              await tester.tap(find.byIcon(Icons.close));
              await tester.pumpAndSettle();
            }
            expect(find.text('host'), findsOneWidget);
            expect(find.byType(GravityElementsColumn), findsNothing);
            expect(events.whereType<ContentCloseEvent>(), hasLength(1));
          } else {
            expect(session.isFinished, isFalse);
            expect(events.whereType<ContentCloseEvent>(), isEmpty);
            final next = tester.widget<GravityElementsColumn>(
              find.byType(GravityElementsColumn),
            );
          if (mode == 'unrenderable' || mode == 'inline') expect(next.content.contentId, 'source');
            await SubmitExecutor().execute(
              onClick: OnClick.fromJson({
                'action': 'submit_form',
                'event': {'type': 'test', 'name': 'later'},
                'default': {
                  'do': [
                    {'effect': 'none'},
                  ],
                },
              }),
              content: next.content,
              campaign: campaign,
              session: session,
              context: tester.element(find.byType(GravityElementsColumn)),
            );
            expect(submits, 1);
            expect(events.whereType<ContentCloseEvent>(), isEmpty);
          }
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
