import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cookie_store.dart';
import 'stream.dart';
import 'stream_limits.dart';

/// Options for [createWebSocketStream].
class WebSocketStreamOptions {
  /// Subprotocol names offered in the WebSocket handshake. With `null`, the handshake offers no subprotocol.
  final Iterable<String>? protocols;

  /// Additional WebSocket handshake headers. In `include` mode, a manually supplied `Cookie` value takes precedence over stored cookies with matching names.
  final Map<String, dynamic>? headers;

  /// Policy for sending managed affinity cookies. `include` adds stored cookies. `omit` leaves caller-supplied handshake headers in place.
  final String cookies;

  /// Source of managed cookies for the handshake. This transport does not capture cookies from the upgrade response.
  final AcpCookieStore? cookieStore;

  /// Maximum size in bytes of a received WebSocket message after reassembly.
  final int maxMessageBytes;

  /// Configures the WebSocket handshake and incoming message limit. [cookies] must be `include` or `omit`. [maxMessageBytes] must be positive when opening the stream.
  const WebSocketStreamOptions({
    this.protocols,
    this.headers,
    this.cookies = 'include',
    this.cookieStore,
    this.maxMessageBytes = acpDefaultMaxMessageBytes,
  }) : assert(cookies == 'include' || cookies == 'omit');
}

/// Starts a WebSocket connection immediately. Outgoing ACP messages are JSON text frames, and incoming binary frames are ignored.
///
/// The size limit applies to UTF-8 bytes after frame reassembly. Exceeding it reports [AcpMessageTooLargeException] on the readable stream and closes the socket.
AcpStream createWebSocketStream(
  String serverUrl, {
  WebSocketStreamOptions options = const WebSocketStreamOptions(),
}) {
  validateMessageLimit(options.maxMessageBytes);
  return _WebSocketAcpStream(serverUrl, options).stream;
}

class _WebSocketAcpStream {
  static const _noErrorData = Object();
  final String serverUrl;
  final WebSocketStreamOptions options;
  final AcpCookieStore cookieStore;
  final bool ownsCookieStore;
  final _readable = StreamController<Map<String, dynamic>>();
  final _writable = StreamController<Map<String, dynamic>>();
  WebSocket? _socket;
  Future<WebSocket>? _opening;
  Future<void> _writeChain = Future<void>.value();
  Future<void>? _closeFuture;
  bool _closed = false;

  _WebSocketAcpStream(this.serverUrl, this.options)
    : cookieStore = options.cookieStore ?? MemoryAcpCookieStore(),
      ownsCookieStore = options.cookieStore == null {
    _opening = _connect();
    _opening!.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        unawaited(_fail(error, stack));
      },
    );
    _writable.stream.listen(
      (message) {
        _writeChain = _writeChain.then((_) => _send(message)).catchError((
          Object error,
          StackTrace stack,
        ) {
          unawaited(_fail(error, stack));
        });
      },
      onError: (Object error, StackTrace stack) =>
          unawaited(_fail(error, stack)),
      onDone: _close,
    );
    _readable.onCancel = _close;
  }

  AcpStream get stream =>
      AcpStream(readable: _readable.stream, writable: _writable.sink);

  Future<void> _send(Map<String, dynamic> message) async {
    if (_closed) throw StateError('ACP WebSocket stream is closed');
    final socket = await (_opening ??= _connect());
    if (_closed) {
      await socket.close();
      throw StateError('ACP WebSocket stream is closed');
    }
    socket.add(jsonEncode(message));
  }

  Future<WebSocket> _connect() async {
    final socket = await WebSocket.connect(
      serverUrl,
      protocols: options.protocols,
      headers: _headers(),
    );
    _socket = socket;
    socket.listen(
      _receive,
      onError: (Object error, StackTrace stack) {
        if (!_readable.isClosed) _readable.addError(error, stack);
      },
      onDone: () {
        _closed = true;
        _clearOwnedCookies();
        if (!_readable.isClosed) unawaited(_readable.close());
      },
      cancelOnError: false,
    );
    return socket;
  }

  Map<String, dynamic>? _headers() {
    final headers = Map<String, dynamic>.from(options.headers ?? const {});
    if (options.cookies == 'include' && cookieStore.cookieHeader != null) {
      final managed = <String, String>{};
      for (final pair in cookieStore.cookieHeader!.split(';')) {
        final separator = pair.indexOf('=');
        if (separator > 0) {
          managed[pair.substring(0, separator).trim()] = pair
              .substring(separator + 1)
              .trim();
        }
      }
      final caller = <String, String>{};
      final current = headers.entries.firstWhere(
        (entry) => entry.key.toLowerCase() == HttpHeaders.cookieHeader,
        orElse: () => const MapEntry('', ''),
      );
      for (final pair
          in (current.value is String ? current.value as String : '').split(
            ';',
          )) {
        final separator = pair.indexOf('=');
        if (separator > 0) {
          caller[pair.substring(0, separator).trim()] = pair
              .substring(separator + 1)
              .trim();
        }
      }
      headers.removeWhere(
        (key, _) => key.toLowerCase() == HttpHeaders.cookieHeader,
      );
      managed.addAll(caller);
      if (managed.isNotEmpty) {
        headers[HttpHeaders.cookieHeader] = managed.entries
            .map((entry) => '${entry.key}=${entry.value}')
            .join('; ');
      }
    }
    return headers.isEmpty ? null : headers;
  }

  void _clearOwnedCookies() {
    if (ownsCookieStore) cookieStore.clear();
  }

  void _receive(dynamic frame) {
    if (_closed || frame is! String) return;
    if (acpUtf8ByteLength(frame) > options.maxMessageBytes) {
      unawaited(
        _fail(
          AcpMessageTooLargeException(options.maxMessageBytes),
          StackTrace.current,
          closeCode: WebSocketStatus.messageTooBig,
        ),
      );
      return;
    }
    dynamic value;
    try {
      value = jsonDecode(frame);
    } on FormatException {
      _sendProtocolError(-32700, 'Parse error');
      return;
    }
    if (value is List) {
      _sendProtocolError(
        -32600,
        'Invalid request: JSON-RPC batches are not supported',
      );
      return;
    }
    if (value is! Map<String, dynamic>) {
      _sendProtocolError(-32600, 'Invalid request', value);
      return;
    }
    _readable.add(value);
  }

  void _sendProtocolError(
    int code,
    String message, [
    dynamic data = _noErrorData,
  ]) {
    _writeChain = _writeChain
        .then((_) async {
          if (_closed) return;
          _socket?.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': null,
              'error': {
                'code': code,
                'message': message,
                if (!identical(data, _noErrorData)) 'data': data,
              },
            }),
          );
        })
        .catchError((Object error, StackTrace stack) {
          unawaited(_fail(error, stack));
        });
  }

  Future<void> _fail(
    Object error,
    StackTrace stack, {
    int closeCode = WebSocketStatus.internalServerError,
  }) async {
    if (_closed) return;
    _closed = true;
    _clearOwnedCookies();
    final socket = _socket;
    if (socket != null) unawaited(socket.close(closeCode));
    if (!_readable.isClosed) {
      _readable.addError(error, stack);
      await _readable.close();
    }
  }

  Future<void> _close() => _closeFuture ??= _closeImpl();

  Future<void> _closeImpl() async {
    await _writeChain;
    if (_closed) return;
    _closed = true;
    var socket = _socket;
    if (socket == null && _opening != null) {
      try {
        socket = await _opening;
      } catch (_) {}
    }
    if (socket != null) await socket.close();
    _clearOwnedCookies();
    if (!_readable.isClosed) await _readable.close();
  }
}
