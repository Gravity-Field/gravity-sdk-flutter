import 'package:gravity_sdk/src/data/outbox/outbox_owner.dart';

/// The owner of every dispatcher a test builds: tests construct several
/// dispatchers in one process, one after the other, and each must drain as
/// the only engine would. `outbox_owner_test.dart` covers the real owner.
class AlwaysOutboxOwner implements OutboxOwner {
  @override
  bool get isOwner => true;

  @override
  bool get hasPeers => false;

  @override
  Future<bool> acquire() async => true;

  @override
  void release() {}

  @override
  set onPeer(bool Function()? callback) {}
}
