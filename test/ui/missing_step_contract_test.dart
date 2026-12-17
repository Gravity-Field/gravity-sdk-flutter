import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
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
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    await sdk.initialize(apiKey: 'missing-step', section: 'missing-step', logLevel: LogLevel.none);
  });

  for (final hostMethod in ['modal', 'bottom_sheet', 'full_screen']) {
    for (final withForm in [false, true]) {
      for (final closeOnClick in [false, true]) {
        testWidgets('$hostMethod missing target closes=$closeOnClick form=$withForm', (tester) async {
          sdk.setUser('$hostMethod-$withForm-$closeOnClick', 'session');
          final events = <TrackingEvent>[];
          final tracked = <List<String>>[];
          sdk.gravityEventCallback = events.add;
          GravityRepo.triggerEventUrlsObserver = tracked.add;
          addTearDown(() {
            sdk.gravityEventCallback = null;
            GravityRepo.triggerEventUrlsObserver = null;
          });
          final raw = formStepCampaign(hostMethod, 'inline');
          final source = raw['payload'][0]['contents'][0] as Map;
          source['variables']['onClose'] = {'action': 'close'};
          final elements = source['variables']['elements'] as List;
          elements[1]['onClick'] = {'action': 'open_step', 'step': 99, 'closeOnClick': closeOnClick};
          if (!withForm) source['variables']['elements'] = [elements[1]];
          source['events'] = [{'type': 'close', 'urls': []}];
          final campaign = Campaign.fromJson(raw);
          late BuildContext host;
          await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
            host = context;
            return const Scaffold(body: Text('Host'));
          })));
          sdk.openStep(
            context: host, onClick: OnClick(action: Action.openStep, step: 1),
            currentContent: campaign.payload.single.contents[1], campaign: campaign,
          );
          await tester.pumpAndSettle();
          final session = tester.widget<GravityElementsColumn>(find.byType(GravityElementsColumn)).session!;
          if (withForm) await tester.enterText(find.byType(TextField), 'Keep this answer');
          tracked.clear();
          await tester.tap(find.text('Unsupported step'));
          await tester.pumpAndSettle();
          expect(find.text('Unsupported step'), closeOnClick ? findsNothing : findsOneWidget);
          expect(session.isFinished, closeOnClick);
          expect(events.whereType<ContentCloseEvent>(), hasLength(closeOnClick ? 1 : 0));
          expect(tracked, closeOnClick ? [[]] : []);
          if (!closeOnClick) {
            Navigator.of(tester.element(find.text('Unsupported step'))).pop();
            await tester.pumpAndSettle();
          }
          expect(events.whereType<ContentCloseEvent>(), hasLength(1));
        });
      }
    }
  }
}
