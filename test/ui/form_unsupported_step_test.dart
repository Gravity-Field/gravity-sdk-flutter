import 'dart:convert';
import 'dart:io';
import '../fixtures/form_step_campaign.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

void main() {
  final sdk = GravitySDK.instance;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    await sdk.initialize(
      apiKey: 'unsupported-step',
      section: 'unsupported-step',
      logLevel: LogLevel.warn,
    );
  });
  tearDown(() {
    sdk.gravityEventCallback = null;
    GravityRepo.eventOverride = null;
  });

  final targets = [
    for (final fixture in [
      'test/fixtures/shared/form_step_targets.json',
      'test/fixtures/form_step_targets_local.json',
    ])
      ...(jsonDecode(File(fixture).readAsStringSync()) as Map)['vectors']
          as List,
  ];
  for (final hostMethod in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final vector in targets) {
      final targetMethod = vector['input']['deliveryMethod'] as String;
      final targetStep = vector['input']['step'] as int;
      final expected = vector['expectedOutcome'] as Map;
      testWidgets(
        'D5 ${vector['id']} $hostMethod rejects $targetMethod/$targetStep',
        (tester) async {
          sdk.setUser('$hostMethod-$targetMethod', 'session');
          final callbacks = <TrackingEvent>[];
          sdk.gravityEventCallback = callbacks.add;
          final submitted = <CustomEvent>[];
          GravityRepo.eventOverride = (events, _) async {
            submitted.addAll(events.cast<CustomEvent>());
            return const CampaignIdsResponse(user: User());
          };
          final campaign = Campaign.fromJson(
            formStepCampaign(
              hostMethod,
              targetMethod,
              unsupportedStep: targetStep,
              targetTemplate: vector['input']['templateSystemName'] as String?,
              targetFrameUI: vector['input']['frameUI'] == true,
            ),
          );
          late BuildContext host;
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) {
                  host = context;
                  return const Scaffold(body: Text('Host'));
                },
              ),
            ),
          );
          sdk.openStep(
            context: host,
            onClick: OnClick(action: Action.openStep, step: 1),
            currentContent: campaign.payload.first.contents[1],
            campaign: campaign,
          );
          await tester.pumpAndSettle();
          final session = tester
              .widget<GravityElementsColumn>(find.byType(GravityElementsColumn))
              .session!;
          for (var attempt = 1; attempt <= 2; attempt++) {
            final text = 'Retained answer $attempt';
            await tester.enterText(find.byType(TextField), text);
            talker.cleanHistory();
            await tester.tap(find.text('Unsupported step'));
            await tester.pumpAndSettle();
            expect(
              submitted.length,
              attempt * (expected['formEventsPerSubmit'] as int),
            );
            expect(find.byType(TextField), findsOneWidget);
            expect(
              tester.widget<TextField>(find.byType(TextField)).controller!.text,
              text,
            );
            expect(session.valueOf('answer'), text);
            expect(submitted.last.type, 'answer');
            expect(submitted.last.name, 'Unsupported step');
            expect(submitted.last.customProps?['answer'], text);
            expect(session.isFinished, expected['sourceOpen'] == false);
            expect(session.isSubmitting, false);
            expect(
              tester.widget<TextField>(find.byType(TextField)).readOnly,
              expected['editable'] == false,
            );
            expect(session.consumeStepTransition(), false);
            expect(
              callbacks.whereType<ContentCloseEvent>(),
              hasLength(expected['closeCallbacks'] as int),
            );
            expect(find.text('Unsupported destination'), findsNothing);
            final warning = targetMethod == 'tooltip'
                ? 'tooltip step $targetStep is not supported (no anchor selector)'
                : targetStep == 99
                ? 'step $targetStep not found'
                : 'cannot be shown from a form; the form stays open';
            expect(
              talker.history.map((entry) => entry.message).join('\n'),
              contains(warning),
            );
          }
          await tester.tap(find.text('Valid step'));
          await tester.pumpAndSettle();
          expect(submitted, hasLength(3));
          expect(find.text('Valid destination'), findsOneWidget);
          expect(find.byType(TextField), findsNothing);
          expect(
            callbacks.whereType<ContentCloseEvent>(),
            hasLength(expected['closeCallbacks'] as int),
          );
          expect(
            tester.widget<ModalContent>(find.byType(ModalContent)).session,
            same(session),
          );
          expect(session.consumeStepTransition(), false);
          Navigator.of(host).pop();
          await tester.pumpAndSettle();
          expect(callbacks.whereType<ContentCloseEvent>(), hasLength(1));
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
  }
}
