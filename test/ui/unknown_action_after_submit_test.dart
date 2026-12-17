import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../fixtures/form_step_campaign.dart';

Map<String, dynamic> button(
  String text,
  String action, {
  int? step,
  bool close = true,
}) => {
  'type': 'button',
  'text': text,
  'style': <String, dynamic>{},
  'onClick': {
    'action': action,
    'closeOnClick': close,
    'step': ?step,
  },
};

void main() {
  final sdk = GravitySDK.instance;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    ErrorReporter.disableNetworkForTests = true;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    await sdk.initialize(
      apiKey: 'local-form-rule',
      section: 'local-form-rule',
      logLevel: LogLevel.none,
    );
  });
  tearDown(() {
    sdk.gravityEventCallback = null;
    GravityRepo.eventOverride = null;
    GravityRepo.triggerEventUrlsObserver = null;
  });
  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final scenario in [
      'accepted',
      'none',
      'none-same-value',
      'none-edit',
      'second-form',
      'invalid',
      'missing',
      'unsupported',
      'network-failure',
    ]) {
      testWidgets('$method unknown after submit $scenario', (tester) async {
        final callbacks = <TrackingEvent>[];
        final submitted = <CustomEvent>[];
        final tracked = <List<String>>[];
        sdk.gravityEventCallback = callbacks.add;
        GravityRepo.triggerEventUrlsObserver = tracked.add;
        GravityRepo.eventOverride = (events, _) async {
          submitted.addAll(events.cast<CustomEvent>());
          if (scenario == 'network-failure') {
            throw StateError('mock transport failure');
          }
          return const CampaignIdsResponse(user: User());
        };
        final raw = formStepCampaign(method, 'inline');
        final original = raw['payload'][0]['contents'] as List;
        final contents = <dynamic>[];
        raw['payload'][0]['contents'] = contents;
        final input = original[0]['variables']['elements'][0] as Map;
        input['required'] = true;
        final unknown = button('Unknown', 'future');
        final noClose = button('Stay', 'future', close: false);
        Map<String, dynamic> step(int number, List<Object> elements) => {
          'contentId': 'step-$number',
          'step': number,
          'contentType': 'native',
          'deliveryMethod': method,
          'variables': {
            'frameUI': {
              'container': {'style': <String, dynamic>{}},
            },
            'onClose': {'action': 'close'},
            'elements': elements,
          },
          'events': [
            {'type': 'close', 'urls': []},
            {
              'type': 'future',
              'urls': ['http://127.0.0.1:1/never'],
            },
          ],
        };
        final submit = submitButton(
          'Submit',
          scenario == 'missing'
              ? 99
              : scenario == 'unsupported'
              ? 7
              : 3,
        );
        if (scenario.startsWith('none')) {
          (submit['onClick'] as Map)['default'] = {
            'do': [
              {'effect': 'none'},
            ],
          };
        }
        contents.clear();
        contents.addAll([
          step(1, [unknown, button('Next', 'open_step', step: 2)]),
          step(2, [
            input,
            unknown,
            submit,
            button('Skip', 'open_step', step: 3),
          ]),
          step(3, [
            unknown,
            noClose,
            button('Second form', 'open_step', step: 4),
            button('Back', 'open_step', step: 2),
          ]),
          step(4, [input, unknown, button('Next', 'open_step', step: 5)]),
          step(5, [unknown, button('Next', 'open_step', step: 6)]),
          step(6, [input, submitButton('Submit again', 3)]),
          {
            ...step(7, [unknown]),
            'deliveryMethod': 'inline',
          },
        ]);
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
        Future<void> tap(String label) async {
          await tester.ensureVisible(find.text(label));
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
        }

        GravityElementsColumn column() => tester.widget<GravityElementsColumn>(
          find.byType(GravityElementsColumn),
        );
        // Reuse the campaign for two showings and switch users between them.
        for (var showing = 0; showing < 2; showing++) {
          sdk.setUser('$method-$scenario-$showing', 'session');
          callbacks.clear();
          submitted.clear();
          tracked.clear();
          sdk.openStep(
            context: host,
            onClick: OnClick(action: Action.openStep, step: 1),
            currentContent: campaign.payload.single.contents.last,
            campaign: campaign,
          );
          await tester.pumpAndSettle();
          final session = column().session!;
          expect(session.stateView, isEmpty);
          await tap('Unknown');
          expect(find.text('Next'), findsOneWidget);
          await tap('Next');
          if (scenario != 'invalid') {
            await tester.enterText(find.byType(TextField), 'Retained draft');
          }
          await tap('Unknown');
          expect(
            session.valueOf('answer'),
            scenario == 'invalid' ? isNull : 'Retained draft',
          );
          await tap('Submit');
          if (scenario.startsWith('none')) {
            expect(submitted, hasLength(1));
            await tap('Unknown');
            expect(find.byType(TextField), findsOneWidget);
            expect(callbacks.whereType<ContentCloseEvent>(), isEmpty);
            if (scenario == 'none-edit') {
              await tester.enterText(find.byType(TextField), 'Edited draft');
            } else if (scenario == 'none-same-value') {
              session.setValue('answer', 'Retained draft');
              await tester.pumpAndSettle();
            }
            await tap('Skip');
            if (scenario == 'none-edit') {
              await tap('Unknown');
              expect(find.text('Second form'), findsOneWidget);
              expect(session.valueOf('answer'), 'Edited draft');
              expect(callbacks.whereType<ContentCloseEvent>(), isEmpty);
              expect(submitted, hasLength(1));
            }
          }
          if (['invalid', 'missing', 'unsupported'].contains(scenario)) {
            expect(find.byType(TextField), findsOneWidget);
            // An unsubmitted input-free step after the form is protected too.
            await tap('Skip');
            await tap('Unknown');
            expect(find.text('Second form'), findsOneWidget);
            expect(callbacks.whereType<ContentCloseEvent>(), isEmpty);
            expect(submitted, hasLength(scenario == 'invalid' ? 0 : 1));
            nav.currentState!.pop();
            await tester.pumpAndSettle();
            continue;
          }
          expect(submitted, hasLength(1));
          await tap('Stay');
          expect(find.text('Second form'), findsOneWidget);
          if (scenario == 'second-form' || scenario == 'none-edit') {
            await tap('Second form');
            await tap('Unknown');
            expect(find.byType(TextField), findsOneWidget);
            expect(
              session.valueOf('answer'),
              scenario == 'none-edit' ? 'Edited draft' : 'Retained draft',
            );
            await tap('Next');
            await tap('Unknown');
            expect(find.text('Next'), findsOneWidget);
            await tap('Next');
            await tap('Submit again');
            expect(submitted, hasLength(2));
          }
          tracked.clear();
          final current = column();
          final element = current.content.variables.elements!.first;
          await tester.tap(find.text('Unknown'));
          current.onClickCallback(element, element.onClick!);
          await tester.pumpAndSettle();
          expect(find.byType(GravityElementsColumn), findsNothing);
          expect(callbacks.whereType<ContentCloseEvent>(), hasLength(1));
          expect(tracked, [[]]);
          expect(
            submitted,
            hasLength(
              scenario == 'second-form' || scenario == 'none-edit' ? 2 : 1,
            ),
          );
          expect(
            nav.currentState!.canPop(),
            isTrue,
            reason: 'Repeated tap preserves host',
          );
        }
        nav.currentState!.pop();
        await tester.pumpAndSettle();
      });
    }
  }
}
