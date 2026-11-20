import 'dart:convert';

import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Every queued entry the SDK has on disk (per-entry keys), in FIFO order of
/// their stored sequence. Reads the current [SharedPreferences] instance, the
/// one the last `setMockInitialValues` installed.
Future<List<Map<String, dynamic>>> readDiskOutbox() async {
  final prefs = await SharedPreferences.getInstance();
  final entries = [
    for (final key in prefs.getKeys())
      if (key.startsWith(Prefs.outboxEntryPrefix))
        (jsonDecode(prefs.getString(key)!) as Map).cast<String, dynamic>(),
  ];
  entries.sort(_fifo);
  return entries;
}

/// Initial values for `SharedPreferences.setMockInitialValues` holding a
/// queue the way 0.23.0–0.26.2 stored it: one JSON array under one key.
Map<String, Object> legacyOutboxSeed(List<Object?> entries) => {'gravity_outbox': jsonEncode(entries)};

/// Whether a platform store key (`flutter.`-prefixed) holds a queue entry.
bool isOutboxEntryKey(String platformKey) => platformKey.contains(Prefs.outboxEntryPrefix);

/// The queue entries in a platform store's `getAll()`, in FIFO order.
List<Map<String, dynamic>> outboxEntriesIn(Map<String, Object> all) {
  final entries = [
    for (final MapEntry(:key, :value) in all.entries)
      if (isOutboxEntryKey(key)) (jsonDecode(value as String) as Map).cast<String, dynamic>(),
  ];
  entries.sort(_fifo);
  return entries;
}

/// The store's FIFO order: sequence, then creation time, then id.
int _fifo(Map<String, dynamic> a, Map<String, dynamic> b) {
  int seq(Map<String, dynamic> e) => e['seq'] is int ? e['seq'] as int : 0;
  final bySequence = seq(a).compareTo(seq(b));
  if (bySequence != 0) return bySequence;
  final byTime = '${a['createdAt']}'.compareTo('${b['createdAt']}');
  return byTime != 0 ? byTime : '${a['id']}'.compareTo('${b['id']}');
}
