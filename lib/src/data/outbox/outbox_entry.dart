import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:gravity_sdk/src/utils/time_format.dart';

enum OutboxKind { event, engagement, visit }

/// One deferred request persisted by the outbox.
class OutboxEntry {
  const OutboxEntry({
    required this.id,
    required this.kind,
    required this.createdAt,
    this.attempts = 0,
    this.body,
    this.url,
    this.anonymousGeneration,
    this.eventLifetime,
    this.namespace,
    this.sequence = 0,
    this.firstServerErrorAt,
  });

  /// 2: one entry per key, with [namespace] and [sequence]. Version 1 entries
  /// (the legacy single-key array) are still read, to migrate them.
  static const int schemaVersion = 2;
  static const modalDeliveryMaxAge = Duration(days: 7);

  final String id;
  final OutboxKind kind;

  /// UTC time the request was originally attempted.
  final DateTime createdAt;

  /// Failed sends counted against the entry: server failures and local
  /// exceptions for ordinary entries (the retry budget), all retryable
  /// failures for modal WRIMP (its backoff).
  final int attempts;

  /// Frozen request body for events/visits; captured context and retry
  /// metadata for modal engagements (their URLs and identity stay frozen).
  final Map<String, dynamic>? body;

  /// Engagement URL for [OutboxKind.engagement].
  final String? url;

  /// Process-local ordering for an event raised before it reaches storage.
  /// Loading starts at the anonymous process lifetime (zero); custom users
  /// are never restored from disk.
  final int? anonymousGeneration;

  /// Opaque durable identity lifetime; absent legacy tokens never bind.
  final String? eventLifetime;

  /// The api key and section the entry was queued under ([outboxNamespace]);
  /// part of [storageKey].
  final String? namespace;

  /// FIFO position across the whole queue: one more than the largest
  /// sequence queued before. Ties (none in practice) fall back to
  /// [createdAt], then [id].
  final int sequence;

  /// UTC time of the first server failure or local exception of this entry.
  /// Set once and never moved: the retry budget counts from it.
  final DateTime? firstServerErrorAt;

  /// The SharedPreferences key this entry is stored under.
  String get storageKey => '${Prefs.outboxEntryPrefix}${namespace ?? ''}:$id';

  bool get hasUserIdentity => body?['user'] is Map &&
      ((body!['user'] as Map)['uid'] != null || (body!['user'] as Map)['custom'] != null);
  bool get unboundAnonymous => kind == OutboxKind.event && !hasUserIdentity;

  /// Modal WRIMP uses the same engagement queue, including when optional
  /// offline event buffering is disabled. Its URL already binds the user.
  bool get isModalImpression => kind == OutboxKind.engagement && body?['modalImpression'] == true;

  /// Retry metadata lives alongside the frozen modal request, in its body.
  DateTime? get modalRetryAt =>
      isModalImpression && body?['retryAt'] is String ? DateTime.tryParse(body!['retryAt'] as String)?.toUtc() : null;
  bool get modalRetryOnNetworkRestore => body?['retryOnNetworkRestore'] == true;

  Duration effectiveMaxAge(Duration configured) => isModalImpression ? modalDeliveryMaxAge : configured;

  /// How long ago the entry was created, as of [now]. A creation time taken
  /// before the device clock was set says nothing about the age: once the
  /// clock is set, such an entry counts as just created until [restampedAt]
  /// gives it a real time.
  Duration ageAt(DateTime now) =>
      isPlausibleWallClock(now) && !isPlausibleWallClock(createdAt) ? Duration.zero : now.difference(createdAt);

  bool isExpired(Duration maxAge, DateTime now) {
    if (!isPlausibleWallClock(now)) return false;
    final age = ageAt(now);
    return age >= effectiveMaxAge(maxAge);
  }

  /// This entry with its times made sense of at [now], or null when they
  /// need no change. Nothing changes while the device clock is not set
  /// ([isPlausibleWallClock]): its [now] is no time to stamp. Once it is, a
  /// creation time in the future (row 23) or from before the clock was set
  /// becomes [now], so the entry expires a full lifetime after it was first
  /// seen with a set clock; a [firstServerErrorAt] from before the clock was
  /// set is forgotten, so the retry budget starts at the next counted failure.
  OutboxEntry? restampedAt(DateTime now) {
    if (!isPlausibleWallClock(now)) return null;
    final restamp = createdAt.isAfter(now) || !isPlausibleWallClock(createdAt);
    final first = firstServerErrorAt;
    final forgetFirst = first != null && !isPlausibleWallClock(first);
    if (!restamp && !forgetFirst) return null;
    return OutboxEntry(
      id: id,
      kind: kind,
      createdAt: restamp ? now.toUtc() : createdAt,
      attempts: attempts,
      body: body,
      url: url,
      anonymousGeneration: anonymousGeneration,
      eventLifetime: eventLifetime,
      namespace: namespace,
      sequence: sequence,
      firstServerErrorAt: forgetFirst ? null : first,
    );
  }

  OutboxEntry copyWith({
    int? attempts,
    Map<String, dynamic>? body,
    String? namespace,
    int? sequence,
    DateTime? createdAt,
    DateTime? firstServerErrorAt,
  }) => OutboxEntry(
    id: id,
    kind: kind,
    createdAt: createdAt ?? this.createdAt,
    attempts: attempts ?? this.attempts,
    body: body ?? this.body,
    url: url,
    anonymousGeneration: anonymousGeneration,
    eventLifetime: eventLifetime,
    namespace: namespace ?? this.namespace,
    sequence: sequence ?? this.sequence,
    firstServerErrorAt: firstServerErrorAt ?? this.firstServerErrorAt,
  );

  Map<String, dynamic> toJson() => {
    'v': schemaVersion,
    'id': id,
    'kind': kind.name,
    'createdAt': formatEventTime(createdAt),
    'attempts': attempts,
    if (body != null) 'body': body,
    if (url != null) 'url': url,
    if (eventLifetime != null) 'eventLifetime': eventLifetime,
    'ns': ?namespace,
    'seq': sequence,
    if (firstServerErrorAt != null) 'firstServerErrorAt': formatEventTime(firstServerErrorAt!),
  };

  /// Whether [json] was written by a newer SDK: such an entry is kept on disk
  /// for it, in case the app goes back to that version.
  static bool isFutureVersion(Map<String, dynamic> json) {
    final version = json['v'];
    return version is int && version > schemaVersion;
  }

  /// Returns `null` for entries written by another schema version or with
  /// missing/invalid fields; such entries are skipped on load. Reads schema
  /// 1 (legacy array items, no namespace or sequence) and 2.
  static OutboxEntry? fromJson(Map<String, dynamic> json) {
    final version = json['v'];
    if (version != 1 && version != schemaVersion) return null;
    final id = json['id'];
    final kindName = json['kind'];
    final createdRaw = json['createdAt'];
    if (id is! String || kindName is! String || createdRaw is! String) {
      return null;
    }

    final kind = OutboxKind.values.cast<OutboxKind?>().firstWhere(
      (k) => k!.name == kindName,
      orElse: () => null,
    );
    if (kind == null) return null;

    final createdAt = DateTime.tryParse(createdRaw)?.toUtc();
    if (createdAt == null) return null;

    final body = json['body'];
    final url = json['url'];
    switch (kind) {
      case OutboxKind.event:
      case OutboxKind.visit:
        if (body is! Map<String, dynamic>) return null;
      case OutboxKind.engagement:
        if (url is! String) return null;
    }

    // Pre-fingerprint modal entries stored credentials and redundant user
    // data. Drop them rather than retain or replay that insecure format.
    if (kind == OutboxKind.engagement &&
        body is Map<String, dynamic> &&
        body['modalImpression'] == true &&
        (body.containsKey('apiKey') ||
            body.containsKey('user') ||
            body.containsKey('section'))) {
      return null;
    }

    final attempts = json['attempts'];
    final namespace = json['ns'];
    final sequence = json['seq'];
    final firstServerError = json['firstServerErrorAt'];
    return OutboxEntry(
      id: id,
      kind: kind,
      createdAt: createdAt,
      attempts: attempts is int ? attempts : 0,
      body: body is Map<String, dynamic> ? body : null,
      url: url is String ? url : null,
      eventLifetime: json['eventLifetime'] is String ? json['eventLifetime'] as String : null,
      anonymousGeneration: 0,
      namespace: namespace is String ? namespace : null,
      sequence: sequence is int ? sequence : 0,
      firstServerErrorAt: firstServerError is String ? DateTime.tryParse(firstServerError)?.toUtc() : null,
    );
  }
}
