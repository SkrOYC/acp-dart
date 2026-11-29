/// Stores affinity cookies between ACP transport requests.
abstract interface class AcpCookieStore {
  /// Records `Set-Cookie` header values received from the server, one value per header.
  void store(Iterable<String> setCookieHeaders);

  /// Serialized `Cookie` header value for a subsequent request, or `null` when the store is empty.
  String? get cookieHeader;

  /// Removes stored cookie values so subsequent requests carry no cookies from this store.
  void clear();
}

/// An in-memory store that keys affinity cookies by name and ignores domain, path, and expiry attributes. The caller scopes each store to one trusted endpoint or affinity group.
class MemoryAcpCookieStore implements AcpCookieStore {
  final Map<String, String> _cookies = {};

  /// Replaces a stored value when the cookie name matches. Skips headers that lack a nonempty name or an `=` separator.
  @override
  void store(Iterable<String> setCookieHeaders) {
    for (final header in setCookieHeaders) {
      final pair = header.split(';').first;
      final separator = pair.indexOf('=');
      if (separator > 0) {
        final name = pair.substring(0, separator).trim();
        final value = pair.substring(separator + 1).trim();
        if (name.isNotEmpty) _cookies[name] = value;
      }
    }
  }

  /// Joins stored name-value pairs with `; ` for use as a request header.
  @override
  String? get cookieHeader => _cookies.isEmpty
      ? null
      : _cookies.entries
            .map((entry) => '${entry.key}=${entry.value}')
            .join('; ');

  /// Drops all retained name-value pairs, including entries supplied on previous connections.
  @override
  void clear() => _cookies.clear();
}
