import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// Answers the first [rejectWrites] writes and the first [rejectRemovals]
/// removals with `false`, as the Android plugin does when `commit()` fails,
/// and counts every call that reached the platform.
class _FlakyStore extends InMemorySharedPreferencesStore {
  _FlakyStore({Map<String, Object> data = const {}}) : super.withData(data);

  int rejectWrites = 0;
  String? rejectWriteKey;
  final writeKeys = <String>[];
  final states = <Map<String, Object>>[];
  int rejectRemovals = 0;
  int writeCalls = 0;
  int removeCalls = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writeCalls++;
    writeKeys.add(key);
    if (rejectWrites > 0 && (rejectWriteKey == null || rejectWriteKey == key)) {
      rejectWrites--;
      return false;
    }
    final result = await super.setValue(valueType, key, value);
    states.add(Map.of(await super.getAll()));
    return result;
  }

  @override
  Future<bool> remove(String key) async {
    removeCalls++;
    if (rejectRemovals > 0) {
      rejectRemovals--;
      return false;
    }
    return super.remove(key);
  }
}

/// The identity keys carry the promise the public API makes: resetUser() may
/// not report success while the uid is still on the device.
void main() {
  const key = 'flutter.gravity_user_id';

  Prefs prefsOver(_FlakyStore store) {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = store;
    return Prefs.forTesting();
  }

  test('a rejected uid write is tried once more and then lands', () async {
    final store = _FlakyStore()..rejectWrites = 1;
    final prefs = prefsOver(store);

    await prefs.setUserId('uid-1');

    expect(store.writeCalls, 2, reason: 'exactly one retry, not a loop');
    expect((await store.getAll())[key], 'uid-1', reason: 'the platform store really has it');
  });

  test('a uid write rejected twice is an error, not a silent success', () async {
    final store = _FlakyStore()..rejectWrites = 2;
    final prefs = prefsOver(store);

    await expectLater(prefs.setUserId('uid-1'), throwsA(isA<StateError>()));

    expect(store.writeCalls, 2);
    expect((await store.getAll()).containsKey(key), isFalse);
  });

  test('a rejected uid removal is tried once more and then wipes the key', () async {
    final store = _FlakyStore(data: {key: 'uid-1'})..rejectRemovals = 1;
    final prefs = prefsOver(store);

    await prefs.removeUserId();

    expect(store.removeCalls, 2, reason: 'exactly one retry, not a loop');
    expect((await store.getAll()).containsKey(key), isFalse, reason: 'gone from the platform store');
  });

  test('a uid removal rejected twice is an error, not a silent success', () async {
    final store = _FlakyStore(data: {key: 'uid-1'})..rejectRemovals = 2;
    final prefs = prefsOver(store);

    await expectLater(prefs.removeUserId(), throwsA(isA<StateError>()));

    expect(store.removeCalls, 2);
    expect((await store.getAll())[key], 'uid-1', reason: 'the uid the caller asked to drop is still there');
  });

  test('new identity writes remain readable by the old plain uid path', () async {
    final store = _FlakyStore(data: {key: 'legacy-uid'});
    final prefs = prefsOver(store);
    await prefs.setUserIdentity('new-uid', 'new-token');
    final oldReader = await SharedPreferences.getInstance();
    expect(oldReader.getString('gravity_user_id'), 'new-uid');
    expect((await store.getAll())[key], 'new-uid');
  });

  test('plain legacy uid gains a separate token before its replacement', () async {
    final store = _FlakyStore(data: {key: 'legacy-uid'});
    final prefs = prefsOver(store);
    expect(await prefs.getUserId(), 'legacy-uid');
    expect(await prefs.getEventLifetime(), isNull);
    await prefs.setUserIdentity('new-uid', 'lifetime-one');
    expect(store.writeKeys, ['flutter.gravity_event_lifetime', key]);
    expect((await store.getAll())[key], 'new-uid');
    expect(jsonDecode((await store.getAll())['flutter.gravity_event_lifetime'] as String), {
      'uid': 'new-uid',
      'eventLifetime': 'lifetime-one',
    });
    await prefs.setUserId('server-uid');
    expect(await prefs.getUserId(), 'server-uid');
    expect(await prefs.getEventLifetime(), 'lifetime-one');
    await prefs.removeUserId();
    expect(await prefs.getUserId(), isNull);
    expect(await prefs.getEventLifetime(), isNull);
  });

  test(
    'refused uid replacement retains the original plain uid and disables binding',
    () async {
      final store = _FlakyStore();
      final prefs = prefsOver(store);
      await prefs.setUserIdentity('old-uid', 'old-token');
      final original = (await store.getAll())[key];
      store.rejectWriteKey = key;
      store.rejectWrites = 2;
      await expectLater(
        prefs.setUserIdentity('later-uid', 'later-token'),
        throwsStateError,
      );
      expect((await store.getAll())[key], original);
      expect(await prefs.getUserId(), 'old-uid');
      expect(await prefs.getEventLifetime(), isNull);
    },
  );

  for (final target in <String?>['later-uid', null, 'old-uid']) {
    test('crash between marker and uid writes cannot bind to $target', () async {
      final store = _FlakyStore(data: {key: 'old-uid'});
      final prefs = prefsOver(store);
      await prefs.setEventLifetime('old-token');
      store.states.clear();
      store.writeKeys.clear();
      await prefs.setUserIdentity(target, 'new-token');
      expect(store.writeKeys.first, 'flutter.gravity_event_lifetime');
      final crashState = store.states.first;
      expect(crashState[key], 'old-uid');
      final restarted = prefsOver(_FlakyStore(data: crashState));
      expect(await restarted.getUserId(), 'old-uid');
      expect(await restarted.getEventLifetime(), target == 'old-uid' ? 'new-token' : isNull);
      expect(await restarted.getEventLifetime(), isNot('old-token'));
    });
  }

  test('refused token write never adds a uid refusal or attributes its old token', () async {
    final store = _FlakyStore();
    final prefs = prefsOver(store);
    await prefs.setUserIdentity('old-uid', 'old-token');
    store.rejectWriteKey = 'flutter.gravity_event_lifetime';
    store.rejectWrites = 2;
    expect(await prefs.setUserIdentity('new-uid', 'new-token'), isFalse);
    expect((await store.getAll())[key], 'new-uid');
    expect(await prefs.getUserId(), 'new-uid');
    expect(await prefs.getEventLifetime(), isNull);
  });

  test('a refused device id write keeps the id for this process instead of failing', () async {
    final store = _FlakyStore()..rejectWrites = 2;
    final prefs = prefsOver(store);

    await prefs.setDeviceId('device-1');

    expect(store.writeCalls, 1, reason: 'best effort: no retry, no error');
    expect(await prefs.getDeviceId(), 'device-1', reason: 'requests go on with the id this process minted');
    expect((await store.getAll()).containsKey('flutter.gravity_device_id'), isFalse);
  });
}
