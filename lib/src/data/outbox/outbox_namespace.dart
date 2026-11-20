import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The queue an entry belongs to: the first 16 hex digits of the SHA-256 of
/// `[apiKey, section]` as JSON. The JSON array keeps the two values apart
/// (`'ab' + 'c'` and `'a' + 'bc'` differ), and the hash keeps the api key
/// itself out of storage keys.
String outboxNamespace(String apiKey, String section) =>
    sha256.convert(utf8.encode(jsonEncode([apiKey, section]))).toString().substring(0, 16);
