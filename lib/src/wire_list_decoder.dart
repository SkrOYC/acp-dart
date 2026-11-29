/// Decodes recognized objects from a wire array, skipping invalid elements.
List<T>? decodeValidWireList<T>(
  Object? value,
  T Function(Map<String, dynamic>) decode,
) {
  if (value is! List) return null;
  final items = <T>[];
  for (final item in value.whereType<Map<String, dynamic>>()) {
    try {
      items.add(decode(item));
    } on TypeError {
      continue;
    } on ArgumentError {
      continue;
    } on FormatException {
      continue;
    }
  }
  return items;
}
