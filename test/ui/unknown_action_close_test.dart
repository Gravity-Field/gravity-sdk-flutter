import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../fixtures/form_step_campaign.dart';

void main() {
  final sdk = GravitySDK.instance;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    await sdk.initialize(
      apiKey: 'unknown-action',
      section: 'unknown-action',
      logLevel: LogLevel.none,
    );
  });

  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final form in ['none', 'current', 'other-step', 'transition']) {
      for (final kind in ['button', 'text']) {
        for (final action in [
          'future',
          'future-no-close',
          'malformed-submit',
        ]) {
          testWidgets('$method unknown close $form $kind $action', (
            tester,
          ) async {
            sdk.setUser('$method-$form-$kind-$action', 'session');
            final events = <TrackingEvent>[];
            final tracked = <List<String>>[];
            sdk.gravityEventCallback = events.add;
            GravityRepo.triggerEventUrlsObserver = tracked.add;
            addTearDown(() {
              sdk.gravityEventCallback = null;
              GravityRepo.triggerEventUrlsObserver = null;
            });
            final raw = formStepCampaign(method, 'inline');
            final contents = raw['payload'][0]['contents'] as List;
            final source = contents[0] as Map;
            final input = source['variables']['elements'][0];
            final click = <String, dynamic>{
              'action': action.startsWith('future') ? 'future' : 'submit_form',
              'closeOnClick': action != 'future-no-close',
            };
            final target = {
              'type': kind,
              'text': 'Unknown target',
              'style': <String, dynamic>{},
              'onClick': click,
            };
            source['variables']['elements'] = [
              if (form == 'current' || form == 'transition') input,
              if (form == 'transition')
                {
                  'type': 'button',
                  'text': 'Next',
                  'style': <String, dynamic>{},
                  'onClick': {'action': 'open_step', 'step': 3},
                }
              else
                target,
            ];
            if (form == 'other-step') {
              contents[1]['variables']['elements'] = [input];
            }
            if (form == 'transition') {
              contents[2]['deliveryMethod'] = method;
              contents[2]['variables']['elements'] = [target];
            }
            for (final content in contents) {
              content['variables']['onClose'] = {'action': 'close'};
              content['events'] = [
                {'type': 'close', 'urls': []},
                {
                  'type': 'future',
                  'urls': ['http://127.0.0.1:1/unknown-must-not-fire'],
                },
              ];
            }
            final campaign = Campaign.fromJson(raw);
            final nav = GlobalKey<NavigatorState>();
            late BuildContext host;
            await tester.pumpWidget(
              MaterialApp(
                navigatorKey: nav,
                home: const Scaffold(body: Text('Root')),
              ),
            );
            nav.currentState!.push(
              MaterialPageRoute<void>(
                builder: (context) {
                  host = context;
                  return const Scaffold(body: Text('Host'));
                },
              ),
            );
            await tester.pumpAndSettle();
            sdk.openStep(
              context: host,
              onClick: OnClick(action: Action.openStep, step: 1),
              currentContent: campaign.payload.single.contents[1],
              campaign: campaign,
            );
            await tester.pumpAndSettle();
            final session = tester
                .widget<GravityElementsColumn>(
                  find.byType(GravityElementsColumn),
                )
                .session!;
            if (find.byType(TextField).evaluate().isNotEmpty) {
              await tester.enterText(find.byType(TextField), 'Keep this draft');
            }
            if (form == 'transition') {
              await tester.tap(find.text('Next'));
              await tester.pumpAndSettle();
              expect(
                tester
                    .widget<GravityElementsColumn>(
                      find.byType(GravityElementsColumn),
                    )
                    .session,
                same(session),
              );
            }
            tracked.clear();
            final callback = tester
                .widget<GravityElementsColumn>(
                  find.byType(GravityElementsColumn),
                )
                .onClickCallback;
            final column = tester.widget<GravityElementsColumn>(
              find.byType(GravityElementsColumn),
            );
            final element = column.content.variables.elements!.last;
            await tester.tap(find.text('Unknown target'));
            // Re-enter the very same callback before route removal, as a
            // second tap during the reverse transition would do.
            callback(element, element.onClick!);
            await tester.pumpAndSettle();
            final closes =
                action == 'future' && kind == 'button' && form == 'none';
            expect(
              find.text('Unknown target'),
              closes ? findsNothing : findsOneWidget,
            );
            expect(session.isFinished, closes);
            expect(
              events.whereType<ContentCloseEvent>(),
              hasLength(closes ? 1 : 0),
            );
            expect(tracked, closes ? [[]] : []);
            expect(
              nav.currentState!.canPop(),
              isTrue,
              reason: 'The host route must survive repeated clicks',
            );
            if (form == 'current' || form == 'transition') {
              expect(session.valueOf('answer'), 'Keep this draft');
            }
            if (!closes) {
              nav.currentState!.pop();
              await tester.pumpAndSettle();
            }
            nav.currentState!.pop();
            await tester.pumpAndSettle();
          });
        }
      }
    }
  }
}
