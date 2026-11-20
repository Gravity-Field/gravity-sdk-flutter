import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final sdk = GravitySDK.instance;

  tearDown(() {
    sdk.offlineQueue = const OfflineQueueSettings();
    sdk.proxyUrl = null;
  });

  test('row 25: maxEntries 0 is rejected with ArgumentError', () {
    expect(
      () => sdk.setOptions(offlineQueue: OfflineQueueSettings(maxEntries: 0)),
      throwsA(
        isA<ArgumentError>().having((e) => e.name, 'name', 'maxEntries'),
      ),
    );
  });

  test('negative maxEntries is rejected', () {
    expect(
      () => sdk.setOptions(offlineQueue: OfflineQueueSettings(maxEntries: -1)),
      throwsA(
        isA<ArgumentError>().having((e) => e.name, 'name', 'maxEntries'),
      ),
    );
  });

  test('zero maxAge is rejected', () {
    expect(
      () => sdk.setOptions(
        offlineQueue: OfflineQueueSettings(maxAge: Duration.zero),
      ),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'maxAge')),
    );
  });

  test('negative maxAge is rejected', () {
    expect(
      () => sdk.setOptions(
        offlineQueue: OfflineQueueSettings(maxAge: const Duration(seconds: -1)),
      ),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'maxAge')),
    );
  });

  test('a rejected call changes no other option', () {
    final before = sdk.proxyUrl;
    expect(
      () => sdk.setOptions(
        proxyUrl: 'http://127.0.0.1:9',
        offlineQueue: OfflineQueueSettings(maxEntries: 0),
      ),
      throwsArgumentError,
    );
    expect(sdk.proxyUrl, before);
    expect(sdk.offlineQueue.maxEntries, 500);
  });

  test('defaults stay valid and const', () {
    const s = OfflineQueueSettings();
    expect(s.maxEntries, 500);
    expect(s.maxAge, const Duration(days: 7));
    expect(s.validate, returnsNormally);
  });

  test(
    'row 25: direct assignment rejects invalid settings before initialize',
    () {
      const kept = OfflineQueueSettings(maxEntries: 42);
      sdk.offlineQueue = kept;
      expect(
        () => sdk.offlineQueue = OfflineQueueSettings(maxEntries: 0),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'maxEntries'),
        ),
      );
      expect(
        () => sdk.offlineQueue = OfflineQueueSettings(maxAge: Duration.zero),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'maxAge')),
      );
      expect(sdk.offlineQueue, same(kept));
    },
  );

  test(
    'row 25: direct assignment after initialize rejects invalid settings',
    () async {
      SharedPreferences.setMockInitialValues({});
      OutboxDispatcher.lifecycleObserverEnabled = false;
      addTearDown(() => OutboxDispatcher.lifecycleObserverEnabled = true);
      const kept = OfflineQueueSettings(maxEntries: 42);
      sdk.offlineQueue = kept;
      await sdk.initialize(apiKey: 'queue-key', section: 'queue-section');
      expect(
        () => sdk.offlineQueue = OfflineQueueSettings(maxEntries: -1),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'maxEntries'),
        ),
      );
      expect(sdk.offlineQueue, same(kept));
      // initialize() validates again and keeps working with valid settings.
      await sdk.initialize(apiKey: 'queue-key', section: 'queue-section');
      expect(sdk.offlineQueue, same(kept));
    },
  );
}
