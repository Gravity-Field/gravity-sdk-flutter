import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// The platform answered the write with `false` (the Android plugin returns
/// the result of `commit()`), so nothing reached the disk.
class _RejectingStore extends InMemorySharedPreferencesStore {
  _RejectingStore(super.data) : super.withData();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async => false;

  @override
  Future<bool> remove(String key) async => false;
}

void main() {
  test('a write or removal the platform rejected is an error, not a silent success', () async {
    SharedPreferencesStorePlatform.instance = _RejectingStore({
      'flutter.gravity_outbox': '[]',
      'flutter.${Prefs.outboxEntryPrefix}ns:a': '{}',
    });
    final prefs = Prefs.forTesting();
    await expectLater(prefs.writeOutboxEntry('${Prefs.outboxEntryPrefix}ns:b', '{}'), throwsA(isA<StateError>()));
    await expectLater(prefs.removeOutboxEntry('${Prefs.outboxEntryPrefix}ns:a'), throwsA(isA<StateError>()));
    await expectLater(prefs.removeOutbox(), throwsA(isA<StateError>()));
  });

  test('a refused entry write is not read back from the plugin cache', () async {
    SharedPreferencesStorePlatform.instance = _RejectingStore({
      'flutter.${Prefs.outboxEntryPrefix}ns:a': '{"old":true}',
    });
    SharedPreferences.resetStatic();
    final prefs = Prefs.forTesting();
    await expectLater(prefs.writeOutboxEntry('${Prefs.outboxEntryPrefix}ns:b', '{}'), throwsA(isA<StateError>()));
    await expectLater(prefs.writeOutboxEntry('${Prefs.outboxEntryPrefix}ns:a', '{}'), throwsA(isA<StateError>()));
    expect(await prefs.readOutboxEntries(), {'${Prefs.outboxEntryPrefix}ns:a': '{"old":true}'});
  });

  test('readOutboxEntries returns only the per-entry queue keys', () async {
    SharedPreferences.setMockInitialValues({
      'gravity_outbox': '[]',
      'gravity_user_id': 'u',
      '${Prefs.outboxEntryPrefix}ns:a': '{"id":"a"}',
      '${Prefs.outboxEntryPrefix}other:b': '{"id":"b"}',
    });
    final prefs = Prefs.forTesting();
    expect(await prefs.readOutboxEntries(), {
      '${Prefs.outboxEntryPrefix}ns:a': '{"id":"a"}',
      '${Prefs.outboxEntryPrefix}other:b': '{"id":"b"}',
    });

    await prefs.writeOutboxEntry('${Prefs.outboxEntryPrefix}ns:c', '{"id":"c"}');
    await prefs.removeOutboxEntry('${Prefs.outboxEntryPrefix}ns:a');
    await prefs.removeOutbox();
    expect((await prefs.readOutboxEntriesFromPlatform())!.keys, {
      '${Prefs.outboxEntryPrefix}other:b',
      '${Prefs.outboxEntryPrefix}ns:c',
    });
    expect(await prefs.getOutbox(), isNull);
  });

  test('a value of another type reads as null and does not fail the rest', () async {
    SharedPreferences.setMockInitialValues({
      'gravity_outbox': 42,
      '${Prefs.outboxEntryPrefix}ns:odd': 42,
      '${Prefs.outboxEntryPrefix}ns:a': '{"id":"a"}',
    });
    final prefs = Prefs.forTesting();
    expect(await prefs.readOutboxEntries(), {
      '${Prefs.outboxEntryPrefix}ns:odd': null,
      '${Prefs.outboxEntryPrefix}ns:a': '{"id":"a"}',
    });
    expect(await prefs.getOutbox(), 42, reason: 'the migration decides what to do with it');
  });
}
