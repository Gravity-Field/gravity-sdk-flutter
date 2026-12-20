import 'dart:async';
import 'package:gravity_sdk/src/utils/campaign_content_binding.dart';
import 'package:gravity_sdk/src/forms/submit_executor.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/modal/modal_content.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/data/api/content_ids_response.dart';
import 'package:flutter/material.dart' hide Action;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/tooltip/tooltip_overlay.dart';
import '../support/in_app_regression_harness.dart';
import '../support/preparation_regression_init.dart';

void main() {
  setUpHarness();
  for (final h in [false, if (hasPreparation) true]) {
    testWidgets(
      'T25 handler=$h page opened over the anchor while waiting, then closed',
      (t) async {
        contents['t1'] = [c('t1', method: 'tooltip')];
        final slow = Completer<void>();
        var calls = 0;
        if (h) {
          await t.runAsync(
            () => initSdk((x, _) async {
              calls++;
              if (calls == 1) await slow.future;
              return x;
            }),
          );
        } else {
          chooseGate['t1'] = slow;
        }
        final nav = GlobalKey<NavigatorState>();
        await t.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            home: Scaffold(
              body: Center(
                child: GravityAnchor(
                  selector: 't1',
                  builder: (_, r) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => r());
                    return const SizedBox(width: 40, height: 40);
                  },
                ),
              ),
            ),
          ),
        );
        await settle(t, 200);
        expect(chosen, ['t1']);
        unawaited(
          nav.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('above')),
            ),
          ),
        );
        await settle(t, 100);
        expect(find.text('above'), findsOneWidget);
        slow.complete();
        await settle(t, 150);
        nav.currentState!.pop();
        await settle(t, 400);
        final shown = TooltipOverlay.isShowing;
        debugPrint('T25 h=$h shown=$shown chosen=$chosen calls=$calls');
        await clean(t);
        expect(shown, isTrue);
      },
    );

    testWidgets('T26 handler=$h anchor widget replaced while waiting', (
      t,
    ) async {
      contents['t1'] = [c('t1', method: 'tooltip')];
      final slow = Completer<void>();
      var calls = 0;
      if (h) {
        await t.runAsync(
          () => initSdk((x, _) async {
            calls++;
            if (calls == 1) await slow.future;
            return x;
          }),
        );
      } else {
        chooseGate['t1'] = slow;
      }
      late StateSetter set;
      var gen = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, s) {
                set = s;
                return Center(
                  child: GravityAnchor(
                    key: ValueKey(gen),
                    selector: 't1',
                    builder: (_, r) {
                      WidgetsBinding.instance.addPostFrameCallback((_) => r());
                      return const SizedBox(width: 40, height: 40);
                    },
                  ),
                );
              },
            ),
          ),
        ),
      );
      await settle(t, 200);
      expect(chosen, ['t1']);
      set(() => gen++);
      await settle(t, 100);
      slow.complete();
      await settle(t, 600);
      final shown = TooltipOverlay.isShowing;
      debugPrint('T26 h=$h shown=$shown chosen=$chosen calls=$calls');
      await clean(t);
      expect(shown, isTrue);
    });
  }
  testWidgets(
    'stale shared prepared result preserves the shown form attribution',
    (t) async {
      contents['A'] = [c('A')];
      contents['B'] = [c('B')];
      final shared = CampaignContent.fromJson(
        c(
          'shared',
          elements: [
            {
              'type': 'text-input',
              'attributeName': 'answer',
              'style': <String, dynamic>{},
            },
          ],
        ),
      );
      final pending = Completer<CampaignContent?>.sync();
      final entered = Completer<void>.sync();
      await t.runAsync(
        () => initSdk((content, _) {
          if (content.contentId == 'A') {
            entered.complete();
            return pending.future;
          }
          return Future.value(shared);
        }),
      );
      late BuildContext context;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (x) {
              context = x;
              return const Scaffold(body: Text('host'));
            },
          ),
        ),
      );
      campaigns = [
        {'campaignId': 'A', 'priority': 1},
      ];
      late Future<void> first;
      await t.runAsync(() async {
        first = sdk.trackView(context: context, pageContext: page('/same'));
        await entered.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {
            throw StateError('Handler not entered: $chosen');
          },
        );
      });
      campaigns = [
        {'campaignId': 'B', 'priority': 1},
      ];
      await t.runAsync(
        () => sdk.trackView(context: context, pageContext: page('/same')),
      );
      await t.pumpAndSettle();
      expect(presentationContentOf(shared).contentId, 'B');
      pending.complete(shared);
      await t.runAsync(() => first);
      final modal = t.widget<ModalContent>(find.byType(ModalContent));
      modal.session!.setValue('answer', 'draft');
      final sent = <Map<String, dynamic>>[];
      GravityRepo.eventOverride = (events, _) async {
        sent.addAll(events.map((event) => event.toJson()));
        return const CampaignIdsResponse(user: User());
      };
      addTearDown(() => GravityRepo.eventOverride = null);
      await SubmitExecutor().execute(
        onClick: OnClick.fromJson({
          'action': 'submit_form',
          'event': {'type': 'custom', 'name': 'answer'},
          'default': {
            'do': [
              {'effect': 'none'},
            ],
          },
        }),
        content: modal.content,
        campaign: modal.campaign,
        session: modal.session!,
        context: t.element(find.byType(ModalContent)),
      );
      await t.pump();
      expect(sent.single['customProps'], {
        'answer': 'draft',
        'campaignId': 'B',
        'experienceId': 'e',
      });
      expect(presentationContentOf(shared).contentId, 'B');
      await clean(t);
    },
  );
  testWidgets(
    'automatic replacement without required placement tries next campaign',
    (t) async {
      contents['A'] = [c('A')];
      contents['B'] = [c('B')];
      campaigns = [
        {'campaignId': 'A', 'priority': 2},
        {'campaignId': 'B', 'priority': 1},
      ];
      await t.runAsync(
        () => initSdk(
          (content, _) async => content.contentId == 'A'
              ? CampaignContent.fromJson(c('tip', method: 'tooltip'))
              : content,
        ),
      );
      late BuildContext context;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (x) {
              context = x;
              return const Scaffold(body: Text('host'));
            },
          ),
        ),
      );
      await t.runAsync(
        () => sdk.trackView(context: context, pageContext: page('/')),
      );
      await t.pumpAndSettle();
      expect(chosen, ['A', 'B']);
      expect(find.text('B'), findsOneWidget);
      await clean(t);
    },
  );
}
