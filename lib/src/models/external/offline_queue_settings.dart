/// Settings of the on-disk delivery queue that keeps `/event` requests when
/// the network is unavailable and re-sends them once it is back.
class OfflineQueueSettings {
  const OfflineQueueSettings({
    this.enabled = true,
    this.maxEntries = 500,
    this.maxAge = const Duration(days: 7),
  });

  /// When false optional offline events are neither queued nor drained.
  /// Their existing entries are kept until re-enabled. Modal WRIMP tracking
  /// always uses the durable engagement queue to protect frequency caps.
  final bool enabled;

  /// Maximum number of queued requests; the oldest is dropped on overflow.
  final int maxEntries;

  /// Optional queued requests older than this are dropped instead of sent.
  /// Mandatory modal WRIMP uses the cross-platform delivery TTL of seven days.
  final Duration maxAge;

  /// Throws [ArgumentError] when [maxEntries] or [maxAge] is not positive.
  /// `GravitySDK.setOptions`, `GravitySDK.initialize` and assignment to
  /// `GravitySDK.offlineQueue` call it in every build mode; the constructor
  /// stays `const` and does not check.
  void validate() {
    if (maxEntries <= 0) {
      throw ArgumentError.value(maxEntries, 'maxEntries', 'must be positive');
    }
    if (maxAge <= Duration.zero) {
      throw ArgumentError.value(maxAge, 'maxAge', 'must be positive');
    }
  }
}
