import 'dart:convert';
import 'dart:io';

const preparationVectorIds = {
  'TIP-D7-005',
  'TIP-D7-006',
  'TIP-D7-008',
  'TIP-D8-005',
  'TIP-D11-011',
  'TIP-D11-012',
  'TIP-D11-015',
  'TIP-D13-007',
};

Map<String, dynamic> readTooltipDecisions() {
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/shared/tooltip-decisions.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  if (fixture['schemaVersion'] != 2 ||
      fixture['schema']['geometryTolerance'] != .5) {
    throw FormatException('Unsupported tooltip decision schema');
  }
  return fixture;
}

bool requiresPreparation(Map<String, dynamic> vector) {
  final requires = (vector['requires'] as List? ?? []).cast<String>();
  if (!requires.every((capability) => capability == 'inAppPreparation')) {
    throw FormatException('Unknown capability in ${vector['id']}');
  }
  return requires.contains('inAppPreparation');
}
