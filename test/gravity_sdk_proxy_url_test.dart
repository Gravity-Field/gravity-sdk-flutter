import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';

void main() {
  test('assigning proxyUrl before initialize does not create or wake the outbox', () {
    final sdk = GravitySDK.instance;
    expect(sdk.apiKey, isEmpty);
    final originalOwnerFactory = OutboxDispatcher.ownerFactory;
    var ownersCreated = 0;
    OutboxDispatcher.ownerFactory = () {
      ownersCreated++;
      return originalOwnerFactory();
    };
    addTearDown(() => OutboxDispatcher.ownerFactory = originalOwnerFactory);

    sdk.proxyUrl = 'http://127.0.0.1:9';
    expect(sdk.proxyUrl, 'http://127.0.0.1:9');
    sdk.proxyUrl = null;
    expect(sdk.proxyUrl, isNull);
    expect(ownersCreated, 0);
  });
}
