import 'dart:convert';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/ui/widgets/gravity_elements_column.dart';
import 'package:gravity_sdk/src/utils/logger.dart';
import '../fixtures/form_step_campaign.dart';

class _Pops extends NavigatorObserver {
  var count = 0;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => count++;
}

void main() {
  final sdk = GravitySDK.instance;
  setUp(() {
    ErrorReporter.disableNetworkForTests = true;
    LoggerManager.instance.configure(LogLevel.warn);
    GravityRepo.eventOverride = (_, _) async =>
        const CampaignIdsResponse(user: User());
  });
  tearDown(() {
    GravityRepo.eventOverride = null;
    sdk.gravityEventCallback = null;
  });
  for (final method in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final target in ['empty', 'inline', 'unknown', 'tooltip', 'missing']) {
      for (final click in ['close true', 'close false', 'button', 'submit']) {
        testWidgets(
          '$method unavailable $target $click follows missing-step policy',
          (tester) async {
            final events = <TrackingEvent>[];
            sdk.gravityEventCallback = events.add;
            final raw = formStepCampaign(
              method,
              target == 'empty' ? 'modal' : target,
            );
            final contents = raw['payload'][0]['contents'] as List;
            final step = target == 'missing' ? 99 : 2;
            final action = {
              'action': 'open_step',
              'step': step,
              'closeOnClick': click != 'close false',
            };
            contents[0]['variables']['frameUI']['close'] = {'onClick': action};
            if (target == 'empty') {
              contents[1]['variables']['elements'] = [
                {'type': 'unknown'},
              ];
            }
            contents[0]['variables']['elements'].add({
              'type': 'button',
              'text': 'Ordinary step',
              'style': {},
              'onClick': action,
            });
            if (target == 'missing') {
              contents[0]['variables']['elements'][1] = submitButton(
                'Unsupported step',
                step,
              );
            }
            final campaign = Campaign.fromJson(
              jsonDecode(jsonEncode(raw)) as Map<String, dynamic>,
            );
            final navigator = GlobalKey<NavigatorState>();
            final pops = _Pops();
            await tester.pumpWidget(
              MaterialApp(
                navigatorKey: navigator,
                navigatorObservers: [pops],
                home: const Scaffold(body: Text('root')),
              ),
            );
            navigator.currentState!.push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('host')),
              ),
            );
            await tester.pumpAndSettle();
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
            await tester.enterText(find.byType(TextField), 'Retained answer');
            final column = tester.widget<GravityElementsColumn>(
              find.byType(GravityElementsColumn),
            );
            final source = tester.element(find.byType(GravityElementsColumn));
            talker.cleanHistory();
            await tester.tap(
              click == 'submit'
                  ? find.text('Unsupported step')
                  : click == 'button'
                  ? find.text('Ordinary step')
                  : find.byIcon(Icons.close),
            );
            // A duplicate callback during the close animation must not pop the host.
            if (click == 'close true' || click == 'button') {
              sdk.openStep(
                context: source,
                onClick: OnClick(action: Action.openStep, step: step),
                currentContent: column.content,
                campaign: campaign,
                session: column.session,
              );
            }
            await tester.pumpAndSettle();
            final closes = click == 'close true' || click == 'button';
            expect(pops.count, closes ? 1 : 0);
            expect(
              navigator.currentState!.canPop(),
              isTrue,
              reason: 'host route must remain',
            );
            expect(column.session!.isFinished, closes);
            expect(
              events.whereType<ContentCloseEvent>(),
              hasLength(closes ? 1 : 0),
            );
            expect(
              talker.history.map((e) => e.message).join('\n'),
              contains('open_step:'),
            );
            if (closes) {
              expect(find.text('host'), findsOneWidget);
              expect(find.byType(TextField), findsNothing);
            } else {
              expect(column.session!.valueOf('answer'), 'Retained answer');
              expect(
                tester
                    .widget<TextField>(find.byType(TextField))
                    .controller!
                    .text,
                'Retained answer',
              );
            }
            await tester.pumpWidget(const SizedBox());
            await tester.pumpAndSettle();
          },
        );
      }
    }
  }
}
