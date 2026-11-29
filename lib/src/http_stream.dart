import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'cookie_store.dart';
import 'stream.dart';
import 'stream_limits.dart';

const _connectionHeader = 'Acp-Connection-Id';
const _sessionHeader = 'Acp-Session-Id';
const _connectionFailureStatuses = {401, 403, 404, 410};
const _sessionReattachMethods = {'session/load', 'session/resume'};
const _maxErrorBodyBytes = 8 * 1024;

/// Configuration for [createHttpStream].
class HttpStreamOptions {
  /// Headers sent with HTTP requests. The transport supplies `Acp-Connection-Id` and `Acp-Session-Id` from its own routing state.
  final Map<String, String> headers;

  /// Affinity cookie policy. `include` stores response cookies and adds them to requests. `omit` disables storage and merging but leaves a manually supplied `Cookie` header in place.
  final String cookies;

  /// Store for affinity cookies across requests. A shared store survives stream closure. With `null`, the stream owns a fresh in-memory store.
  final AcpCookieStore? cookieStore;

  /// Maximum size in bytes of an initialize response or SSE event payload.
  final int maxMessageBytes;

  /// Configures a Streamable HTTP endpoint. The only [cookies] values are `include` and `omit`. [maxMessageBytes] must be positive when opening the stream.
  const HttpStreamOptions({
    this.headers = const {},
    this.cookies = 'include',
    this.cookieStore,
    this.maxMessageBytes = acpDefaultMaxMessageBytes,
  }) : assert(cookies == 'include' || cookies == 'omit');
}

/// Opens a Streamable HTTP ACP connection with POST and SSE streams.
///
/// The first outgoing message must be an `initialize` request with an ID. A successful reply must include an `Acp-Connection-Id` header. The transport opens a connection event stream and uses session event streams for session-scoped traffic.
///
/// Cancelling the readable subscription or closing the writable sink disposes the connection. Disposal attempts an HTTP `DELETE` when the server has assigned a connection ID.
AcpStream createHttpStream(
  String serverUrl, {
  HttpStreamOptions options = const HttpStreamOptions(),
}) {
  validateMessageLimit(options.maxMessageBytes);
  return _HttpAcpStream(serverUrl, options).stream;
}

class _HttpAcpStream {
  final Uri _uri;
  final HttpStreamOptions _options;
  final HttpClient _client = HttpClient();
  final AcpCookieStore _cookieStore;
  final _readable = StreamController<Map<String, dynamic>>();
  final _writable = StreamController<Map<String, dynamic>>();
  final _eventStreams = <String?, _SseStream>{};
  final _sessionErrors = <String, _HttpResponseException>{};
  final _pendingServerRequestSessions = <Object, String>{};
  final _pendingSessionRequestSessions = <Object, String>{};
  String? _connectionId;
  Future<void> _writes = Future<void>.value();
  Future<void>? _disposeFuture;
  Future<void>? _deleteFuture;
  final _closing = Completer<void>();
  bool _closed = false;

  _HttpAcpStream(String url, this._options)
    : _uri = Uri.parse(url),
      _cookieStore = _options.cookieStore ?? MemoryAcpCookieStore() {
    _writable.stream.listen(
      (message) => _enqueueWrite(message).ignore(),
      onError: (Object error, StackTrace stack) => _fail(error, stack),
      onDone: () => unawaited(_closeAfterWrites()),
    );
    _readable.onCancel = _close;
  }

  AcpStream get stream => AcpStream(
    readable: _readable.stream,
    writable: _writable.sink,
    send: (message) => _writable.isClosed
        ? Future<void>.error(StateError('ACP HTTP stream is closed'))
        : _enqueueWrite(message),
  );

  Future<void> _enqueueWrite(Map<String, dynamic> message) {
    if (_closed) {
      return Future<void>.error(StateError('ACP HTTP stream is closed'));
    }
    final write = _writes.then<void>((_) async {
      await _write(message);
      if (_closed) throw StateError('ACP HTTP stream is closed');
    });
    _writes = write.catchError(_fail);
    return write;
  }

  Future<void> _write(Map<String, dynamic> message) async {
    if (_closed) throw StateError('ACP HTTP stream is closed');
    if (_connectionId == null) {
      await _initialize(message);
      return;
    }

    final method = message['method'];
    final requestId = method is String ? _messageId(message['id']) : null;
    final responseId = _responseId(message);
    final sessionId =
        _sessionId(message['params']) ??
        (responseId == null ? null : _pendingServerRequestSessions[responseId]);
    if (sessionId != null) {
      if (_sessionReattachMethods.contains(method)) {
        _sessionErrors.remove(sessionId);
      }
      try {
        await _openEvents(sessionId);
      } on _HttpResponseException catch (error) {
        if (error.status != 409) rethrow;
        if (requestId != null) _enqueueRequestError(requestId, error);
        if (responseId != null) {
          _pendingServerRequestSessions.remove(responseId);
        }
        return;
      }
    }

    if (sessionId != null && requestId != null) {
      _pendingSessionRequestSessions[requestId] = sessionId;
    }
    try {
      final response = await _post(message, sessionId: sessionId);
      _storeCookies(response);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw await _httpError('ACP POST failed', response);
      }
      _ignoreBody(response);
    } on _HttpResponseException catch (error) {
      final stillPending =
          sessionId == null ||
          (requestId != null &&
              _pendingSessionRequestSessions.remove(requestId) != null);
      if (sessionId != null && error.status == 409) {
        _failSession(sessionId, error);
      } else if (requestId == null ||
          _connectionFailureStatuses.contains(error.status)) {
        rethrow;
      }
      if (requestId != null && stillPending) {
        _enqueueRequestError(requestId, error);
      }
    } finally {
      if (responseId != null) _pendingServerRequestSessions.remove(responseId);
    }
  }

  Future<void> _initialize(Map<String, dynamic> message) async {
    if (message['method'] != 'initialize' || !message.containsKey('id')) {
      throw StateError('ACP HTTP stream first message must be initialize');
    }
    final response = await _post(message);
    final accepted = response.statusCode >= 200 && response.statusCode < 300;
    if (accepted) {
      final id = response.headers.value(_connectionHeader);
      if (id != null && id.isNotEmpty) _connectionId = id;
    }
    _storeCookies(response);
    if (_closed) {
      _ignoreBody(response);
      unawaited(_deleteConnection());
      throw StateError('ACP HTTP stream is closed');
    }
    if (!accepted) {
      throw await _httpError('ACP initialize failed', response);
    }
    if (_connectionId == null) {
      throw const HttpException(
        'Initialize response missing Acp-Connection-Id',
      );
    }
    final decoded = jsonDecode(
      await readBoundedAcpText(response, _options.maxMessageBytes),
    );
    if (_closed) throw StateError('ACP HTTP stream is closed');
    if (decoded is! Map<String, dynamic> ||
        decoded['jsonrpc'] != '2.0' ||
        decoded['id'] != message['id'] ||
        decoded.containsKey('method')) {
      throw const FormatException('Invalid initialize response');
    }
    unawaited(_openEvents(null));
    _readable.add(decoded);
  }

  Future<HttpClientResponse> _post(
    Map<String, dynamic> message, {
    String? sessionId,
  }) async {
    final request = await _client.postUrl(_uri);
    _setHeaders(request, sessionId);
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    request.write(jsonEncode(message));
    return request.close();
  }

  void _setHeaders(HttpClientRequest request, String? sessionId) {
    for (final header in _options.headers.entries) {
      request.headers.set(header.key, header.value);
    }
    request.headers.removeAll(_connectionHeader);
    request.headers.removeAll(_sessionHeader);
    final connectionId = _connectionId;
    if (connectionId != null) {
      request.headers.set(_connectionHeader, connectionId);
    }
    if (sessionId != null) request.headers.set(_sessionHeader, sessionId);
    _applyCookies(request);
  }

  Future<void> _openEvents(String? sessionId) {
    final failure = _sessionErrors[sessionId];
    if (failure != null) {
      final rejected = Future<void>.error(failure);
      unawaited(rejected.catchError((Object _) {}));
      return rejected;
    }
    final existing = _eventStreams[sessionId];
    if (existing != null) return existing.ready.future;
    final stream = _SseStream();
    _eventStreams[sessionId] = stream;
    unawaited(stream.ready.future.catchError((Object _) {}));
    unawaited(_consumeEvents(sessionId, stream));
    return stream.ready.future;
  }

  Future<void> _consumeEvents(String? sessionId, _SseStream stream) async {
    try {
      final request = await _client.getUrl(_uri);
      _setHeaders(request, sessionId);
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      final response = await request.close();
      _storeCookies(response);
      if (stream.cancelled) {
        _ignoreBody(response);
        return;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw await _httpError('ACP SSE failed', response);
      }
      stream.ready.complete();
      final messages = StreamIterator(
        _readSseMessages(response, _options.maxMessageBytes),
      );
      stream.messages = messages;
      try {
        while (await messages.moveNext()) {
          if (_closed || stream.cancelled) return;
          _emitEvent(messages.current, sessionId);
        }
      } finally {
        await messages.cancel();
      }
      if (_closed || stream.cancelled) return;
      if (sessionId == null) {
        throw const HttpException('ACP connection SSE stream closed');
      }
      _rejectPendingSessionRequests(
        sessionId,
        const HttpException('ACP session SSE stream closed'),
      );
    } catch (error, stack) {
      if (!stream.ready.isCompleted) stream.ready.completeError(error, stack);
      if (_closed || stream.cancelled) return;
      if (sessionId != null &&
          error is _HttpResponseException &&
          error.status == 409) {
        _failSession(sessionId, error);
      } else {
        _fail(error, stack);
      }
    } finally {
      if (identical(_eventStreams[sessionId], stream)) {
        _eventStreams.remove(sessionId);
      }
    }
  }

  void _emitEvent(Map<String, dynamic> message, String? streamSessionId) {
    final responseId = _responseId(message);
    if (responseId != null) _pendingSessionRequestSessions.remove(responseId);
    if (message['method'] is String && streamSessionId != null) {
      final requestId = _messageId(message['id']);
      if (requestId != null) {
        _pendingServerRequestSessions[requestId] = streamSessionId;
      }
    }
    final responseSessionId = _sessionId(message['result']);
    if (responseSessionId != null) unawaited(_openEvents(responseSessionId));
    _readable.add(message);
    final params = message['params'];
    final update = params is Map ? params['update'] : null;
    if (message['method'] == 'session/update' &&
        update is Map &&
        update['sessionUpdate'] == 'subagent_update') {
      final childSessionId = _sessionId(update);
      if (childSessionId != null) unawaited(_openEvents(childSessionId));
    }
  }

  void _failSession(String sessionId, _HttpResponseException error) {
    _sessionErrors[sessionId] = error;
    _eventStreams.remove(sessionId)?.cancel();
    _rejectPendingSessionRequests(sessionId, error);
  }

  void _rejectPendingSessionRequests(String sessionId, Object error) {
    final ids = _pendingSessionRequestSessions.entries
        .where((entry) => entry.value == sessionId)
        .map((entry) => entry.key)
        .toList();
    for (final id in ids) {
      _pendingSessionRequestSessions.remove(id);
      _enqueueRequestError(id, error);
    }
  }

  void _enqueueRequestError(Object id, Object error) {
    if (_closed) return;
    _readable.add({
      'jsonrpc': '2.0',
      'id': id,
      'error': {
        'code': -32603,
        'message': error is HttpException ? error.message : '$error',
        if (error is _HttpResponseException)
          'data': {'status': error.status, 'body': error.body},
      },
    });
  }

  String? _sessionId(Object? params) {
    final value = params is Map ? params['sessionId'] : null;
    return value is String && value.isNotEmpty ? value : null;
  }

  Object? _responseId(Map<String, dynamic> message) =>
      !message.containsKey('method') ? _messageId(message['id']) : null;

  Object? _messageId(Object? id) =>
      id is String || (id is num && id.isFinite) ? id : null;

  Future<_HttpResponseException> _httpError(
    String prefix,
    HttpClientResponse response,
  ) async {
    final body = await readBoundedAcpText(
      response,
      math.min(_options.maxMessageBytes, _maxErrorBodyBytes),
      truncate: true,
    );
    Object? data = body;
    try {
      data = jsonDecode(body);
    } on FormatException {
      // Plain text is also a valid diagnostic body.
    }
    final reason = response.reasonPhrase;
    return _HttpResponseException(
      '$prefix: ${response.statusCode} $reason${body.isEmpty ? '' : ': $body'}',
      response.statusCode,
      data,
    );
  }

  void _fail(Object error, StackTrace stack) {
    if (_closed) return;
    unawaited(_close());
    if (!_readable.isClosed) _readable.addError(error, stack);
  }

  Future<void> _closeAfterWrites() async {
    await Future.any([_writes, _closing.future]);
    await _close();
  }

  Future<void> _close() => _disposeFuture ??= _closeImpl();

  Future<void> _closeImpl() async {
    _closed = true;
    _closing.complete();
    for (final stream in _eventStreams.values) {
      stream.cancel();
    }
    _eventStreams.clear();
    _client.close(force: true);
    await _deleteConnection();
    if (_options.cookieStore == null) _cookieStore.clear();
    if (!_readable.isClosed) unawaited(_readable.close());
  }

  Future<void> _deleteConnection() => _connectionId == null
      ? Future<void>.value()
      : (_deleteFuture ??= _sendDelete());

  Future<void> _sendDelete() async {
    const timeout = Duration(seconds: 5);
    HttpClient? cleanupClient;
    try {
      // Aborting active I/O closes the original client, so DELETE needs its own.
      cleanupClient = HttpClient();
      final request = await cleanupClient.deleteUrl(_uri).timeout(timeout);
      _setHeaders(request, null);
      final response = await request.close().timeout(timeout);
      _storeCookies(response);
      await response.drain<void>().timeout(timeout);
    } catch (_) {
      // Local disposal must finish even if the connection has already gone.
    } finally {
      cleanupClient?.close(force: true);
    }
  }

  void _applyCookies(HttpClientRequest request) {
    if (_options.cookies == 'omit') return;
    final managed = _cookieStore.cookieHeader;
    final supplied = request.headers.value(HttpHeaders.cookieHeader);
    if (managed == null && supplied == null) return;
    final values = <String, String>{};
    for (final cookie in [managed, supplied].whereType<String>()) {
      for (final pair in cookie.split(';')) {
        final separator = pair.indexOf('=');
        if (separator > 0) {
          values[pair.substring(0, separator).trim()] = pair
              .substring(separator + 1)
              .trim();
        }
      }
    }
    request.headers.set(
      HttpHeaders.cookieHeader,
      values.entries.map((entry) => '${entry.key}=${entry.value}').join('; '),
    );
  }

  void _storeCookies(HttpClientResponse response) {
    if (_options.cookies == 'include') {
      _cookieStore.store(
        response.headers[HttpHeaders.setCookieHeader] ?? const [],
      );
    }
  }
}

void _ignoreBody(HttpClientResponse response) {
  unawaited(
    response
        .listen(null, onError: (Object _) {})
        .cancel()
        .catchError((Object _) {}),
  );
}

class _HttpResponseException extends HttpException {
  final int status;
  final Object? body;

  const _HttpResponseException(super.message, this.status, this.body);
}

class _SseStream {
  final ready = Completer<void>();
  StreamIterator<Map<String, dynamic>>? messages;
  bool cancelled = false;

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    if (!ready.isCompleted) {
      ready.completeError(StateError('ACP SSE stream is closed'));
    }
    unawaited(messages?.cancel().catchError((Object _) {}));
  }
}

Stream<Map<String, dynamic>> _readSseMessages(
  Stream<List<int>> input,
  int limit,
) async* {
  final maxLineOverhead = 9; // UTF-8 BOM and "data: ".
  final lines = readBoundedAcpLines(
    input,
    limit + maxLineOverhead,
    splitOnCarriageReturn: true,
  );
  final event = BytesBuilder(copy: false);
  const dataPrefix = [100, 97, 116, 97, 58];
  var hasData = false;
  var firstLine = true;

  Map<String, dynamic>? takeEvent() {
    if (!hasData) return null;
    hasData = false;
    final bytes = event.takeBytes();
    // Dart's UTF-8 decoder strips a leading BOM. A BOM inside an SSE event
    // belongs to its payload, where it is invalid at the start of JSON.
    if (_startsWithUtf8Bom(bytes)) return null;
    try {
      final value = jsonDecode(utf8.decode(bytes));
      return value is Map<String, dynamic> ? value : null;
    } on FormatException {
      return null;
    }
  }

  try {
    await for (var line in lines) {
      if (firstLine) {
        firstLine = false;
        if (_startsWithUtf8Bom(line)) {
          line = Uint8List.sublistView(line, 3);
        }
      }
      if (line.isEmpty) {
        final message = takeEvent();
        if (message != null) yield message;
        continue;
      }
      if (line.length < dataPrefix.length ||
          dataPrefix.indexed.any((byte) => line[byte.$1] != byte.$2)) {
        continue;
      }
      var start = dataPrefix.length;
      if (line.length > start && line[start] == 32) start++;
      if (event.length + line.length - start + (hasData ? 1 : 0) > limit) {
        throw AcpMessageTooLargeException(limit);
      }
      if (hasData) event.addByte(10);
      event.add(Uint8List.sublistView(line, start));
      hasData = true;
    }
    final message = takeEvent();
    if (message != null) yield message;
  } on AcpMessageTooLargeException {
    throw AcpMessageTooLargeException(limit);
  }
}

bool _startsWithUtf8Bom(Uint8List bytes) =>
    bytes.length >= 3 &&
    bytes[0] == 0xef &&
    bytes[1] == 0xbb &&
    bytes[2] == 0xbf;
