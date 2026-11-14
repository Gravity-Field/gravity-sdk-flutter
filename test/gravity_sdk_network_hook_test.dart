import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';

void main() {
  test('network availability before initialize is a no-op', () {
    final sdk = GravitySDK.instance;
    expect(sdk.apiKey, isEmpty);
    expect(sdk.section, isEmpty);
    expect(sdk.notifyNetworkAvailable, returnsNormally);
    expect(sdk.apiKey, isEmpty);
    expect(sdk.section, isEmpty);
  });
}
