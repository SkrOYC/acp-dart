import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'acp.dart';
import 'app.dart';
import 'stream.dart';
import 'stream_limits.dart';

const _connectionHeader = 'Acp-Connection-Id';
const _sessionHeader = 'Acp-Session-Id';

/// Creates an agent for one transport connection. The supplied connection can send requests and notifications back to the client.
typedef AcpAgentFactory = Agent Function(AgentSideConnection connection);
typedef _ConnectAgent = AppContext? Function(AcpStream, Future<void>);

/// Limits for an [AcpHttpServer].
class AcpHttpServerLimits {
  /// Maximum incoming HTTP POST body size in bytes.
  final int maxRequestBodyBytes;

  /// Maximum incoming WebSocket message size in bytes after reassembly.
  final int maxMessageBytes;

  /// Maximum queued bytes per connection before writes wait for capacity.
  final int maxBufferedBytes;

  /// Maximum session SSE queues with buffered output and no active reader.
  final int maxBufferedSessionStreams;

  /// Maximum UTF-16 length of a session or request ID.
  final int maxIdLength;

  /// Maximum wait for output capacity before closing a stalled connection.
  final Duration maxOutputStall;

  /// Configures server limits. At bind time, [maxRequestBodyBytes] must be nonnegative, and the other limits must be positive.
  const AcpHttpServerLimits({
    this.maxRequestBodyBytes = 16 * 1024 * 1024,
    this.maxMessageBytes = acpDefaultMaxMessageBytes,
    this.maxBufferedBytes = 64 * 1024 * 1024,
    this.maxBufferedSessionStreams = 1024,
    this.maxIdLength = 1024,
    this.maxOutputStall = const Duration(seconds: 60),
  });

  void _validate() {
    if (maxRequestBodyBytes < 0) {
      throw ArgumentError.value(maxRequestBodyBytes, 'maxRequestBodyBytes');
    }
    validateMessageLimit(maxMessageBytes);
    validateMessageLimit(maxBufferedBytes, 'maxBufferedBytes');
    validateMessageLimit(
      maxBufferedSessionStreams,
      'maxBufferedSessionStreams',
    );
    validateMessageLimit(maxIdLength, 'maxIdLength');
    if (maxOutputStall <= Duration.zero) {
      throw ArgumentError.value(maxOutputStall, 'maxOutputStall');
    }
  }
}

/// Streamable HTTP and WebSocket server over a Dart [HttpServer].
class AcpHttpServer {
  AcpHttpServer._(this._server, this._connectAgent, this._limits) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final _ConnectAgent _connectAgent;
  final AcpHttpServerLimits _limits;
  final Map<String, _HttpConnection> _connections = {};
  final math.Random _connectionIds = math.Random.secure();
  Future<void>? _closing;

  /// The local address selected by the listening socket. A wildcard address represents all interfaces of the corresponding IP family.
  InternetAddress get address => _server.address;

  /// The bound port. This reports the port assigned by the operating system when [bind] receives `0`.
  int get port => _server.port;

  /// Starts listening for HTTP and WebSocket connections using exactly one of [agent], [createAgent], or [agentFactory].
  ///
  /// [agent] shares one app's handlers across all connections. [createAgent] and [agentFactory] are called once for each new ACP connection. Throws [ArgumentError] for an invalid provider combination or invalid [limits].
  static Future<AcpHttpServer> bind(
    Object address,
    int port, {
    AgentApp? agent,
    AgentApp Function()? createAgent,
    AcpAgentFactory? agentFactory,
    AcpHttpServerLimits limits = const AcpHttpServerLimits(),
  }) async {
    if ([
          agent,
          createAgent,
          agentFactory,
        ].where((value) => value != null).length !=
        1) {
      throw ArgumentError(
        'Specify exactly one agent, createAgent, or agentFactory',
      );
    }
    limits._validate();
    final server = await HttpServer.bind(address, port);
    return AcpHttpServer._(server, (stream, initializeWritten) {
      if (agentFactory != null) {
        AgentSideConnection(agentFactory, stream);
        return null;
      }
      return connectAgentTransport(
        agent ?? createAgent!(),
        stream,
        initializeWritten,
      );
    }, limits);
  }

  /// Stops accepting requests and closes active ACP connections. Concurrent calls wait for the same shutdown.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await _server.close(force: true);
    final connections = _connections.values.toList();
    await Future.wait(connections.map((connection) => connection.close()));
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      switch (request.method) {
        case 'POST':
          await _post(request);
        case 'GET':
          await _get(request);
        case 'DELETE':
          await _delete(request);
        default:
          await _text(request.response, 405, 'Method Not Allowed');
      }
    } catch (_) {
      try {
        await _text(request.response, 500, 'Internal Server Error');
      } catch (_) {}
    }
  }

  Future<void> _post(HttpRequest request) async {
    if (request.headers.contentType?.mimeType != 'application/json') {
      await _text(request.response, 415, 'Unsupported Media Type');
      return;
    }
    dynamic message;
    try {
      if (request.contentLength > _limits.maxRequestBodyBytes) {
        throw AcpMessageTooLargeException(_limits.maxRequestBodyBytes);
      }
      message = jsonDecode(
        await readBoundedAcpText(request, _limits.maxRequestBodyBytes),
      );
    } on AcpMessageTooLargeException {
      request.response.persistentConnection = false;
      await _text(request.response, 413, 'Request body is too large');
      return;
    } on FormatException {
      await _text(request.response, 400, 'Invalid JSON');
      return;
    }
    if (message is List) {
      final response = request.response;
      response.statusCode = 400;
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(
          _protocolError(
            -32600,
            'Invalid request: JSON-RPC batches are not supported',
          ),
        ),
      );
      await response.close();
      return;
    }
    if (message is! Map<String, dynamic>) {
      await _text(request.response, 400, 'Invalid JSON-RPC message');
      return;
    }
    final connectionId = request.headers.value(_connectionHeader);
    if (message['method'] == 'initialize') {
      if (connectionId != null) {
        await _text(
          request.response,
          400,
          'Initialize not allowed on existing connection',
        );
        return;
      }
      await _initialize(request, message);
      return;
    }
    if (connectionId == null) {
      await _text(request.response, 400, 'Missing Acp-Connection-Id');
      return;
    }
    final connection = _connections[connectionId];
    if (connection == null || connection.isClosed) {
      await _text(request.response, 404, 'Unknown Acp-Connection-Id');
      return;
    }
    final method = message['method'];
    final params = message['params'];
    final sessionId = request.headers.value(_sessionHeader);
    final paramsSession = params is Map ? params['sessionId'] : null;
    if (!_validIdLength(sessionId) || !_validIdLength(message['id'])) {
      await _text(request.response, 400, 'Session or request ID is too long');
      return;
    }
    if ((method is String && _requiresSession(method) ||
            paramsSession is String) &&
        sessionId == null) {
      await _text(request.response, 400, 'Missing Acp-Session-Id');
      return;
    }
    if (sessionId != null &&
        paramsSession is String &&
        paramsSession != sessionId) {
      await _text(request.response, 400, 'Mismatched Acp-Session-Id');
      return;
    }
    if (!message.containsKey('method') && message['id'] != null) {
      final route = connection.clientRequestRoutes[message['id']];
      if (route != null && sessionId == null) {
        await _text(request.response, 400, 'Missing Acp-Session-Id');
        return;
      }
      if (route != null && sessionId != route) {
        await _text(request.response, 400, 'Mismatched Acp-Session-Id');
        return;
      }
      connection.clientRequestRoutes.remove(message['id']);
    }
    if (_isRequestId(message['id']) && method is String) {
      try {
        await connection.waitForOutputCapacity();
      } on StateError {
        await _text(request.response, 404, 'Unknown Acp-Connection-Id');
        return;
      }
      connection.responseRoutes[message['id']] =
          sessionId == null || message['method'] == 'session/load'
          ? null
          : sessionId;
    }
    if (!connection.forward(message)) {
      await _text(request.response, 404, 'Unknown Acp-Connection-Id');
      return;
    }
    request.response.statusCode = 202;
    await request.response.close();
  }

  Future<void> _initialize(
    HttpRequest request,
    Map<String, dynamic> message,
  ) async {
    final id = message['id'];
    if (!_isRequestId(id) ||
        !_validIdLength(id) ||
        message['params'] is! Map<String, dynamic>) {
      await _text(
        request.response,
        400,
        'Initialize request must include an ID and params',
      );
      return;
    }
    _HttpConnection? connection;
    try {
      connection = _newConnection();
      connection.expectInitial(id);
      connection.start(_connectAgent);
      connection.forward(message);
      final response = await Future.any([
        connection.receiveInitializeResponse(),
        request.response.done.then<Map<String, dynamic>>(
          (_) => throw const _ClientDisconnected(),
        ),
      ]);
      connection.requireAgentForInitialize();
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      request.response.headers.set(_connectionHeader, connection.id);
      request.response.write(jsonEncode(response));
      await request.response.close();
      if (response.containsKey('result') || !connection.hasApp) {
        await connection.finishInitialize();
      } else {
        await connection.close();
      }
    } catch (error) {
      final activeConnection = connection;
      if (activeConnection != null) {
        await activeConnection.close();
      }
      if (error is _ClientDisconnected) return;
      request.response.statusCode = 500;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(_initializeFailure(id, error)));
      await request.response.close();
    }
  }

  bool _validIdLength(Object? value) =>
      value is! String || value.length <= _limits.maxIdLength;

  _HttpConnection _newConnection() {
    if (_closing != null) throw StateError('ACP server is closing');
    final id = _newConnectionId();
    final connection = _HttpConnection(
      id,
      _limits,
      () => _connections.remove(id),
    );
    _connections[id] = connection;
    return connection;
  }

  Future<void> _get(HttpRequest request) async {
    if (request.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() ==
        'websocket') {
      await _upgradeWebSocket(request);
      return;
    }
    if (!(request.headers.value(HttpHeaders.acceptHeader) ?? '')
        .toLowerCase()
        .contains('text/event-stream')) {
      await _text(request.response, 406, 'Not Acceptable');
      return;
    }
    final id = request.headers.value(_connectionHeader);
    if (id == null) {
      await _text(request.response, 400, 'Missing Acp-Connection-Id');
      return;
    }
    final connection = _connections[id];
    if (connection == null || connection.isClosed) {
      await _text(request.response, 404, 'Unknown Acp-Connection-Id');
      return;
    }
    final sessionId = request.headers.value(_sessionHeader);
    if (!_validIdLength(sessionId)) {
      await _text(request.response, 400, 'Session ID is too long');
      return;
    }
    final queue = sessionId == null
        ? connection.connectionQueue
        : connection.sessionQueue(sessionId);
    if (!queue.acquire()) {
      await _text(
        request.response,
        409,
        'Outbound stream already has an active receiver',
      );
      return;
    }
    final response = request.response;
    response.bufferOutput = false;
    response.statusCode = 200;
    response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    // The detached socket closes after the terminal chunk.
    response.persistentConnection = false;
    response.contentLength = -1;
    Socket? socket;
    _SseReceiver? receiver;
    StreamSubscription<List<int>>? clientSubscription;
    void Function()? cancelPendingTake;
    var clientClosed = false;
    void clientDisconnected() {
      clientClosed = true;
      cancelPendingTake?.call();
    }

    try {
      socket = await response.detachSocket();
      // The write and close futures already report errors from the socket sink.
      socket.done.ignore();
      receiver = connection.attachSseSocket(socket);
      if (receiver == null) {
        await _finishChunks(socket).timeout(_limits.maxOutputStall);
        return;
      }
      clientSubscription = socket.listen(
        (_) {},
        onDone: clientDisconnected,
        onError: (Object _) => clientDisconnected(),
        cancelOnError: true,
      );
      await _writeChunk(socket, ':\n\n').timeout(_limits.maxOutputStall);
      while (!clientClosed) {
        final take = queue.take();
        cancelPendingTake = take.cancel;
        final message = await take.future.timeout(
          const Duration(seconds: 15),
          onTimeout: () => _BufferedMessage.keepAlive,
        );
        take.cancel();
        cancelPendingTake = null;
        if (message == null) break;
        try {
          await _writeChunk(
            socket,
            message.event,
          ).timeout(_limits.maxOutputStall);
        } finally {
          connection.releaseOutput(message);
        }
      }
      if (!clientClosed) {
        await _finishChunks(socket).timeout(_limits.maxOutputStall);
      }
    } on TimeoutException {
      unawaited(connection.close());
    } on IOException {
      // Client disconnected.
    } finally {
      connection.releaseQueue(sessionId, queue);
      try {
        await clientSubscription?.cancel();
      } finally {
        socket?.destroy();
        if (receiver != null) connection.detachSseSocket(receiver);
      }
    }
  }

  Future<void> _upgradeWebSocket(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      await _text(request.response, 400, 'Invalid WebSocket upgrade');
      return;
    }
    final connection = _newConnection();
    try {
      connection.start(_connectAgent);
    } catch (_) {
      await connection.close();
      await _text(request.response, 500, 'WebSocket agent creation failed');
      return;
    }
    request.response.headers.set(_connectionHeader, connection.id);
    try {
      final socket = await WebSocketTransformer.upgrade(request);
      connection.attachWebSocket(socket);
    } catch (_) {
      await connection.close();
    }
  }

  Future<void> _delete(HttpRequest request) async {
    final id = request.headers.value(_connectionHeader);
    if (id == null) {
      await _text(request.response, 400, 'Missing Acp-Connection-Id');
    } else {
      final connection = _connections[id];
      if (connection == null || connection.isClosed) {
        await _text(request.response, 404, 'Unknown Acp-Connection-Id');
      } else {
        await connection.close();
        request.response.statusCode = 202;
        await request.response.close();
      }
    }
  }

  static Future<void> _text(
    HttpResponse response,
    int status,
    String text,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.text;
    response.write(text);
    await response.close();
  }

  String _newConnectionId() {
    final bytes = List<int>.generate(16, (_) => _connectionIds.nextInt(256));
    return 'acp-${bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}';
  }
}

Future<void> _writeChunk(Socket socket, String value) async {
  final bytes = utf8.encode(value);
  socket.add(utf8.encode('${bytes.length.toRadixString(16)}\r\n'));
  socket.add(bytes);
  socket.add(utf8.encode('\r\n'));
  await socket.flush();
}

Future<void> _finishChunks(Socket socket) async {
  socket.add(ascii.encode('0\r\n\r\n'));
  await socket.flush();
  await socket.close();
}

class _ClientDisconnected implements Exception {
  const _ClientDisconnected();
}

bool _requiresSession(String method) => const {
  'session/cancel',
  'session/close',
  'session/delete',
  'session/fork',
  'session/load',
  'session/prompt',
  'session/resume',
  'session/set_config_option',
  'session/set_mode',
  'session/set_model',
  'nes/suggest',
  'nes/accept',
  'nes/reject',
  'nes/close',
  'document/didOpen',
  'document/didChange',
  'document/didClose',
  'document/didSave',
  'document/didFocus',
}.contains(method);

bool _isRequestId(Object? id) => id is String || (id is num && id.isFinite);

Map<String, dynamic> _protocolError(int code, String message) => {
  'jsonrpc': '2.0',
  'id': null,
  'error': {'code': code, 'message': message},
};

Map<String, dynamic> _initializeFailure(Object? id, Object error) => {
  'jsonrpc': '2.0',
  'id': id,
  'error': {'code': -32603, 'message': 'Initialize failed', 'data': '$error'},
};

class _ExpectedInitializeResponse implements Exception {
  const _ExpectedInitializeResponse();

  @override
  String toString() => 'Expected initialize response from agent';
}

class _HttpConnection {
  _HttpConnection(this.id, this._limits, this._unregister) {
    _initialResponse.future.ignore();
    _initializeWritten.future.ignore();
    _outgoing.stream.listen(
      (message) => unawaited(
        _send(message).catchError((Object error) async {
          if (error is! _ExpectedInitializeResponse) await close();
        }),
      ),
      onDone: _handleAgentClosed,
    );
  }

  final String id;
  final AcpHttpServerLimits _limits;
  final void Function() _unregister;
  late final inbound = StreamController<Map<String, dynamic>>(
    onListen: () => agentTransportListened(_initializeWritten.future),
  );
  final _outgoing = StreamController<Map<String, dynamic>>();
  final connectionQueue = _MessageQueue();
  final _sessionQueues = <String, _MessageQueue>{};
  final _sseReceivers = <_SseReceiver>{};
  final responseRoutes = <Object?, String?>{};
  final clientRequestRoutes = <Object?, String?>{};
  final _initialResponse = Completer<Map<String, dynamic>>();
  final _initializeWritten = Completer<void>();
  Object? _initialId;
  AppContext? _app;
  WebSocket? _webSocket;
  Future<void> _webSocketChain = Future.value();
  Future<void> _webSocketWrites = Future.value();
  int _waitingWebSocketBytes = 0;
  int _bufferedBytes = 0;
  Completer<void>? _outputChanged;
  bool _webSocketInitialized = false;
  bool _closed = false;
  bool _agentClosed = false;
  Future<void>? _closing;

  bool get hasApp => _app != null;

  bool get isClosed => _closed || _agentClosed || (_app?.isClosed ?? false);

  void expectInitial(Object? id) => _initialId = id;

  void start(_ConnectAgent connect) {
    final app = _app = connect(
      AcpStream(
        readable: inbound.stream,
        writable: _outgoing.sink,
        send: _send,
      ),
      _initializeWritten.future,
    );
    if (app != null) unawaited(app.closed.then((_) => _handleAgentClosed()));
  }

  void _handleAgentClosed() {
    if (_closed) return;
    _agentClosed = true;
    if (_initialId == null) {
      unawaited(close());
    } else if (!_initialResponse.isCompleted) {
      _initialResponse.completeError(const _ExpectedInitializeResponse());
    }
  }

  void requireAgentForInitialize() {
    if (isClosed) throw const _ExpectedInitializeResponse();
  }

  Future<Map<String, dynamic>> receiveInitializeResponse() =>
      _initialResponse.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw const _ExpectedInitializeResponse(),
      );

  Future<void> finishInitialize() async {
    _initialId = null;
    if (isClosed) {
      await close();
    } else {
      _initializeWritten.complete();
    }
  }

  bool forward(Map<String, dynamic> message) {
    if (isClosed) return false;
    inbound.add(message);
    return true;
  }

  _MessageQueue sessionQueue(String id) =>
      _sessionQueues.putIfAbsent(id, _MessageQueue.new);

  void releaseQueue(String? sessionId, _MessageQueue queue) {
    queue.release();
    if (sessionId != null && !queue.hasMessages) {
      _sessionQueues.remove(sessionId);
    } else if (!_closed && !_canBufferSessions()) {
      unawaited(close());
    }
  }

  bool _canBufferSessions() =>
      _sessionQueues.values
          .where((queue) => !queue.isAcquired && queue.hasMessages)
          .length <=
      _limits.maxBufferedSessionStreams;

  _SseReceiver? attachSseSocket(Socket socket) {
    if (isClosed) return null;
    final receiver = _SseReceiver(socket);
    _sseReceivers.add(receiver);
    return receiver;
  }

  void detachSseSocket(_SseReceiver receiver) {
    _sseReceivers.remove(receiver);
    receiver.finished.complete();
  }

  Future<void> waitForOutputCapacity([int nextBytes = 1]) async {
    while (!_closed &&
        _bufferedBytes > 0 &&
        nextBytes > _limits.maxBufferedBytes - _bufferedBytes) {
      try {
        await (_outputChanged ??= Completer<void>()).future.timeout(
          _limits.maxOutputStall,
        );
      } on TimeoutException {
        unawaited(close());
        throw StateError('ACP connection output stalled');
      }
    }
    if (_closed) throw StateError('ACP connection is closed');
  }

  void releaseOutput(_BufferedMessage message) {
    _bufferedBytes -= message.bytes;
    _signalOutputChange();
  }

  void _signalOutputChange() {
    final changed = _outputChanged;
    _outputChanged = null;
    changed?.complete();
  }

  Future<void> _send(Map<String, dynamic> output) async {
    if (isClosed) throw StateError('ACP connection is closed');
    if (!_initializeWritten.isCompleted) {
      if (!_initialResponse.isCompleted) {
        try {
          _initialResponse.complete(_decodeInitializeResponse(output));
          return;
        } on _ExpectedInitializeResponse catch (error) {
          _initialResponse.completeError(error);
          rethrow;
        }
      }
      await _initializeWritten.future;
      if (isClosed) throw StateError('ACP connection is closed');
    }

    final text = jsonEncode(output);
    final message = jsonDecode(text) as Map<String, dynamic>;
    final requestId = message['id'];
    final isResponse =
        !message.containsKey('method') && message.containsKey('id');
    final params = message['params'];
    final result = message['result'];
    final session = params is Map ? params['sessionId'] : null;
    final resultSession = result is Map ? result['sessionId'] : null;
    if (!_validId(requestId) ||
        !_validId(session) ||
        !_validId(resultSession)) {
      unawaited(close(WebSocketStatus.policyViolation, 'ACP ID is too long'));
      throw StateError('ACP session or request ID is too long');
    }
    if (_webSocket != null) {
      await _sendWebSocketText(text);
      return;
    }

    final route = isResponse ? responseRoutes.remove(requestId) : session;
    if (!isResponse && _isRequestId(requestId)) {
      clientRequestRoutes[requestId] = session is String ? session : null;
    }
    final messageBytes = acpUtf8ByteLength(text);
    await waitForOutputCapacity(messageBytes);
    final queue = route is String && route.isNotEmpty
        ? sessionQueue(route)
        : connectionQueue;
    _bufferedBytes += messageBytes;
    queue.add(_BufferedMessage('data: $text\n\n', messageBytes));
    if (!_canBufferSessions()) {
      unawaited(close());
      throw StateError('ACP connection has too many buffered session streams');
    }
  }

  Map<String, dynamic> _decodeInitializeResponse(Map<String, dynamic> output) {
    if (output['jsonrpc'] != '2.0' ||
        _initialId == null ||
        output['id'] != _initialId ||
        output.containsKey('method') ||
        output.containsKey('result') == output.containsKey('error')) {
      throw const _ExpectedInitializeResponse();
    }
    try {
      return jsonDecode(jsonEncode(output)) as Map<String, dynamic>;
    } on JsonUnsupportedObjectError {
      throw const _ExpectedInitializeResponse();
    }
  }

  bool _validId(Object? value) =>
      value is! String || value.length <= _limits.maxIdLength;

  Future<void> close([
    int code = WebSocketStatus.goingAway,
    String reason = 'Server shutting down',
  ]) => _closing ??= _close(code, reason);

  Future<void> _close(int code, String reason) async {
    _closed = true;
    _unregister();
    _app?.close();
    if (!_initializeWritten.isCompleted) {
      _initializeWritten.completeError(const _ExpectedInitializeResponse());
    }
    _signalOutputChange();
    if (!_initialResponse.isCompleted) {
      _initialResponse.completeError(const _ExpectedInitializeResponse());
    }
    connectionQueue.close();
    for (final queue in _sessionQueues.values) {
      queue.close();
    }
    _sessionQueues.clear();
    responseRoutes.clear();
    clientRequestRoutes.clear();
    final sseFinished = _finishSseReceivers();

    final hasInboundListener = inbound.hasListener;
    final inboundClose = inbound.close();
    if (hasInboundListener) {
      await inboundClose;
    } else {
      unawaited(inboundClose);
    }
    await _outgoing.close();
    final socket = _webSocket;
    if (socket != null && socket.readyState == WebSocket.open) {
      try {
        await socket.close(code, reason).timeout(_limits.maxOutputStall);
      } on Object {
        // The socket may already be disconnected or unable to flush.
      }
    }
    await sseFinished;
  }

  Future<void> _finishSseReceivers() async {
    final receivers = _sseReceivers.toList();
    if (receivers.isEmpty) return;
    try {
      await Future.wait(
        receivers.map((receiver) => receiver.finished.future),
      ).timeout(_limits.maxOutputStall);
    } on TimeoutException {
      for (final receiver in _sseReceivers) {
        receiver.socket.destroy();
      }
    }
  }

  void attachWebSocket(WebSocket socket) {
    _webSocket = socket;
    if (_closed) {
      unawaited(socket.close(WebSocketStatus.goingAway));
      return;
    }
    socket.listen(
      (data) {
        if (_closed || data is! String) return;
        final messageBytes = acpUtf8ByteLength(data);
        if (messageBytes > _limits.maxMessageBytes) {
          unawaited(
            close(WebSocketStatus.messageTooBig, 'ACP message is too large'),
          );
          return;
        }
        final waitingBytes = messageBytes + 1024;
        if (_waitingWebSocketBytes > 0 &&
            waitingBytes > _limits.maxBufferedBytes - _waitingWebSocketBytes) {
          unawaited(
            close(WebSocketStatus.policyViolation, 'ACP input queue is full'),
          );
          return;
        }
        _waitingWebSocketBytes += waitingBytes;
        _webSocketChain = _webSocketChain
            .then((_) {
              _waitingWebSocketBytes -= waitingBytes;
              return _handleWebSocketData(data);
            })
            .catchError((Object _) {
              unawaited(
                close(
                  WebSocketStatus.internalServerError,
                  'Message handling failed',
                ),
              );
            });
      },
      onDone: () => unawaited(close()),
      onError: (Object _) => unawaited(close()),
      cancelOnError: true,
    );
  }

  Future<void> _sendWebSocketText(String text, {bool initializeReply = false}) {
    final write = _webSocketWrites.then((_) async {
      final socket = _webSocket;
      if (_closed || socket == null || socket.readyState != WebSocket.open) {
        throw StateError('ACP WebSocket is closed');
      }
      if (initializeReply) requireAgentForInitialize();
      await socket
          .addStream(Stream.value(text))
          .timeout(_limits.maxOutputStall);
    });
    _webSocketWrites = write.catchError((Object error) {
      if (error is _ExpectedInitializeResponse) return;
      unawaited(
        close(WebSocketStatus.internalServerError, 'ACP output stalled'),
      );
    });
    return write;
  }

  Future<void> _handleWebSocketData(String text) async {
    if (_closed) return;
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      await _sendWebSocketText(
        jsonEncode(_protocolError(-32700, 'Parse error')),
      );
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      final message = decoded is List
          ? 'Invalid request: JSON-RPC batches are not supported'
          : 'Invalid request';
      await _sendWebSocketText(jsonEncode(_protocolError(-32600, message)));
      return;
    }
    final id = decoded['id'];
    final params = decoded['params'];
    if (!_validId(id) ||
        !_validId(params is Map ? params['sessionId'] : null)) {
      await close(WebSocketStatus.policyViolation, 'ACP ID is too long');
      return;
    }
    if (!_webSocketInitialized) {
      if (!decoded.containsKey('method') && decoded.containsKey('id')) return;
      if (decoded['method'] != 'initialize' || !_isRequestId(id)) {
        await close(
          WebSocketStatus.protocolError,
          'First message must be initialize',
        );
        return;
      }
      expectInitial(id);
      forward(decoded);
      await _sendWebSocketInitialize(id);
      return;
    }
    if (decoded['method'] == 'initialize' && _isRequestId(id)) {
      await _sendWebSocketText(
        jsonEncode({
          ..._protocolError(
            -32600,
            'Initialize not allowed on existing connection',
          ),
          'id': id,
        }),
      );
      return;
    }
    forward(decoded);
  }

  Future<void> _sendWebSocketInitialize(Object? id) async {
    try {
      final response = await receiveInitializeResponse();
      await _sendWebSocketText(jsonEncode(response), initializeReply: true);
      if (response.containsKey('result')) {
        _webSocketInitialized = true;
        await finishInitialize();
      } else {
        await close(WebSocketStatus.internalServerError, 'Initialize failed');
      }
    } on _ExpectedInitializeResponse catch (error) {
      if (_closed) return;
      try {
        await _sendWebSocketText(jsonEncode(_initializeFailure(id, error)));
      } finally {
        await close(WebSocketStatus.internalServerError, 'Initialize failed');
      }
    }
  }
}

class _SseReceiver {
  final Socket socket;
  final finished = Completer<void>();

  _SseReceiver(this.socket);
}

class _BufferedMessage {
  static const keepAlive = _BufferedMessage(':\n\n', 0);

  final String event;
  final int bytes;

  const _BufferedMessage(this.event, this.bytes);
}

class _MessageQueue {
  final _messages = ListQueue<_BufferedMessage>();
  Completer<_BufferedMessage?>? _waiter;
  bool _closed = false;
  bool isAcquired = false;

  bool get hasMessages => _messages.isNotEmpty;

  bool acquire() {
    if (isAcquired) return false;
    isAcquired = true;
    return true;
  }

  void release() => isAcquired = false;

  void add(_BufferedMessage message) {
    final waiter = _waiter;
    if (waiter != null) {
      _waiter = null;
      waiter.complete(message);
    } else if (!_closed) {
      _messages.addLast(message);
    }
  }

  _MessageQueueTake take() {
    if (_messages.isNotEmpty) {
      return _MessageQueueTake(Future.value(_messages.removeFirst()), () {});
    }
    if (_closed) return _MessageQueueTake(Future.value(null), () {});
    final waiter = _waiter = Completer<_BufferedMessage?>();
    return _MessageQueueTake(waiter.future, () {
      if (identical(_waiter, waiter)) {
        _waiter = null;
        waiter.complete(null);
      }
    });
  }

  void close() {
    _closed = true;
    _messages.clear();
    _waiter?.complete(null);
    _waiter = null;
  }
}

class _MessageQueueTake {
  final Future<_BufferedMessage?> future;
  final void Function() cancel;
  const _MessageQueueTake(this.future, this.cancel);
}
