Object? snapshotRequestValue(Object? value) =>
    _snapshotValue(value, Set<Object>.identity());

Object? _snapshotValue(Object? value, Set<Object> path) {
  if (value == null || value is String || value is bool) return value;
  if (value is num && value.isFinite) return value;
  if (!path.add(value)) return {'cycle': value.runtimeType.toString()};
  try {
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key is String
                  ? 'string:${entry.key}'
                  : 'other:${entry.key.runtimeType}:${_safeString(entry.key)}':
              _snapshotValue(entry.value, path),
      };
    }
    if (value is List) {
      return [for (final item in value) _snapshotValue(item, path)];
    }
    if (value is Iterable) {
      return {
        'iterable': value.runtimeType.toString(),
        'items': [
          for (final item in value) _snapshotValue(item, path),
        ],
      };
    }
    return _snapshotValue((value as dynamic).toJson(), path);
  } catch (_) {
    return {
      'nonJson': value.runtimeType.toString(),
      'value': _safeString(value),
    };
  } finally {
    path.remove(value);
  }
}

String _safeString(Object? value) {
  try {
    return value.toString();
  } catch (_) {
    return '<unprintable>';
  }
}
