import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/tooltip_decision_fixture.dart';
import '../support/tooltip_geometry_runner.dart';
import '../support/tooltip_contract_runner.dart';
import '../support/tooltip_scenario_runner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = readTooltipDecisions();
  final vectors = (fixture['vectors'] as List).cast<Map<String, dynamic>>();
  final skipped = vectors
      .where(requiresPreparation)
      .map((v) => v['id'])
      .toSet();
  final executed = <String>{};
  final server = DecisionServer();
  setUpAll(server.start);
  tearDownAll(() async {
    File(
      '${Directory.systemTemp.path}/flutter-canonical-wire.log',
    ).writeAsStringSync('${server.exchanges.join('\n')}\n');
    await server.close();
  });
  test('canonical capabilities are exactly the eight preparation vectors', () {
    expect(vectors.length, 119);
    expect(vectors.map((v) => v['id']).toSet().length, 119);
    expect(skipped, preparationVectorIds);
  });
  test('arrow outline runner rejects an absent production outlineColor', () {
    final vector =
        jsonDecode(
              jsonEncode(vectors.singleWhere((v) => v['id'] == 'TIP-D2-006')),
            )
            as Map<String, dynamic>;
    vector['input']['config']['frameUI']['container']['style'] = {
      'outline': {'color': '#000000'},
    };
    expect(() => runContract(vector), throwsA(isA<TestFailure>()));
  });
  for (final vector in vectors) {
    if (requiresPreparation(vector)) {
      test(
        '${vector['id']} requires unshipped inAppPreparation',
        () {},
        skip: true,
      );
    } else if (vector['kind'] != 'scenario') {
      final contract = vector['kind'] == 'release-contract'
          ? 'public API contract'
          : vector['kind'];
      testWidgets('${vector['id']} canonical $contract', (
        tester,
      ) async {
        switch (vector['kind']) {
          case 'geometry':
            await runGeometry(tester, vector);
          case 'wire-contract':
          case 'drawing':
            runContract(vector);
          case 'release-contract':
            runPublicTooltipContract();
          default:
            fail('Unknown canonical kind ${vector['kind']}');
        }
        expect(executed.add(vector['id']), true);
      });
    }
  }
  // The singleton SDK serializes durable event writes. Keep all scene lifetimes
  // on one FakeAsync clock so their completion chains never cross test zones.
  testWidgets('all 81 supported canonical scenarios through production SDK', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final failures = <String>[];
    Future<void> runScene(Map<String, dynamic> vector) async {
      final scene = TooltipScenario(tester, server, vector);
      try {
        await scene.mount();
        await scene.operations(vector['input']['operations']);
        scene.assertFields(vector['expectedOutcome']);
      } catch (error, stack) {
        failures.add('${vector['id']}: $error\n$stack');
      } finally {
        await scene.dispose();
      }
    }

    try {
      for (final vector in vectors.where(
        (v) => v['kind'] == 'scenario' && !requiresPreparation(v),
      )) {
        await runScene(vector);
        expect(executed.add(vector['id']), true);
        debugPrint('Executed canonical ${vector['id']}');
      }
      for (final stage in ['attached', 'hidden', 'pre-attachment', 'idle']) {
        final template = vectors.singleWhere((v) => v['id'] == 'TIP-D11-026');
        await runScene({
          'id': 'identity-$stage',
          'input': {
            'anchors': template['input']['anchors'],
            'operations': [
              {'verb': 'evaluate-request', 'anchor': 'a', 'request': 'r'},
              if (stage == 'idle')
                {'verb': 'deliver-empty-response', 'request': 'r'}
              else
                {
                  'verb': 'deliver-response',
                  'request': 'r',
                  'content': 'one',
                  'delivery': 'tooltip',
                },
              if (stage == 'attached' || stage == 'hidden')
                {'verb': 'render-frames', 'count': 3, 'intervalMs': 0},
              if (stage == 'hidden')
                {
                  'verb': 'set-anchor-clip',
                  'anchor': 'a',
                  'rect': {'x': 180, 'y': 300, 'width': 40, 'height': 0},
                },
              {
                'verb': 'change-identity',
                'user': 'identity-$stage-next',
                'session': 'next',
              },
            ],
          },
          'expectedOutcome': {'chooseRequestsTotal': stage == 'idle' ? 2 : 1},
        });
        debugPrint('Verified identity change with $stage anchor');
      }
      for (final stage in ['attached', 'hidden', 'pre-attachment']) {
        final template = vectors.singleWhere((v) => v['id'] == 'TIP-D11-026');
        await runScene({
          'id': 'identity-return-$stage',
          'input': {
            'anchors': template['input']['anchors'],
            'operations': [
              {'verb': 'evaluate-request', 'anchor': 'a', 'request': 'r'},
              {
                'verb': 'deliver-response',
                'request': 'r',
                'content': 'one',
                'delivery': 'tooltip',
              },
              if (stage != 'pre-attachment')
                {'verb': 'render-frames', 'count': 3, 'intervalMs': 0},
              if (stage == 'hidden')
                {
                  'verb': 'set-anchor-clip',
                  'anchor': 'a',
                  'rect': {'x': 180, 'y': 300, 'width': 40, 'height': 0},
                },
              {
                'verb': 'change-identity',
                'user': 'new-$stage',
                'session': 'new',
              },
              {'verb': 'render-frames', 'count': 3, 'intervalMs': 0},
              {'verb': 'snapshot', 'label': 'retired'},
              {
                'verb': 'set-screen-current',
                'screen': 'home',
                'current': false,
              },
              {'verb': 'set-screen-current', 'screen': 'home', 'current': true},
              if (stage == 'hidden')
                {'verb': 'snapshot', 'label': 'ineligible'},
              if (stage == 'hidden')
                {
                  'verb': 'set-anchor-clip',
                  'anchor': 'a',
                  'rect': {'x': 180, 'y': 300, 'width': 40, 'height': 40},
                },
              {'verb': 'render-frames', 'count': 3, 'intervalMs': 0},
              {
                'verb': 'set-screen-current',
                'screen': 'home',
                'current': false,
              },
              {'verb': 'set-screen-current', 'screen': 'home', 'current': true},
            ],
          },
          'expectedOutcome': {
            'chooseRequestsTotal': 2,
            'closeCallbacks': 0,
            'userClosedInstances': [],
            'snapshots': {
              'retired': {'shown': false, 'chooseRequestsTotal': 1},
              if (stage == 'hidden') 'ineligible': {'chooseRequestsTotal': 1},
            },
          },
        });
      }
      for (final screenHidden in [false, true]) {
        for (final backdrop in [false, true]) {
          final template = vectors.singleWhere(
            (v) => v['id'] == (screenHidden ? 'TIP-D6-019' : 'TIP-D6-015'),
          );
          await runScene({
            'id': 'hidden-outside-screen=$screenHidden-backdrop=$backdrop',
            'input': {
              ...template['input'] as Map<String, dynamic>,
              'config': {
                'tooltipConfig': {'showBackdrop': backdrop},
              },
              'operations': [
                for (final op in template['input']['operations'])
                  if (op['verb'] == 'dismiss') ...[
                    {
                      'verb': 'pointer-down',
                      'point': {'x': 0, 'y': 0},
                    },
                    {
                      'verb': 'pointer-up',
                      'point': {'x': 0, 'y': 0},
                    },
                  ] else
                    op,
              ],
            },
            'expectedOutcome': {
              'closeEvents': 0,
              'closeCallbacks': 0,
              'hostTapCount': 1,
              'chooseRequestsTotal': 1,
              'shown': true,
              'attached': true,
              'impressionCallbacks': 1,
              'visibleImpressionCallbacks': 1,
            },
          });
        }
      }
      final hiddenEscape = vectors.singleWhere((v) => v['id'] == 'TIP-D6-016');
      await runScene({
        ...hiddenEscape,
        'id': 'hidden-backdrop-keyboard-escape',
        'input': {
          ...hiddenEscape['input'] as Map<String, dynamic>,
          'config': {
            'tooltipConfig': {'showBackdrop': true},
          },
        },
      });
      debugPrint(
        'Verified keyboard Escape forwarding from a hidden focused backdrop',
      );
    } finally {
      semantics.dispose();
    }
    expect(failures, isEmpty, reason: failures.join('\n\n'));
  });
  test('all 111 supported canonical IDs executed', () {
    expect(
      executed,
      vectors.where((v) => !requiresPreparation(v)).map((v) => v['id']).toSet(),
    );
    expect(
      executed.length,
      111,
      reason: 'Every supported canonical ID must execute',
    );
    debugPrint(
      'Canonical execution count: ${executed.length}; capability skips: ${skipped.length}',
    );
  });
}
