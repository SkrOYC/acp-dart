import 'dart:async';
import 'dart:collection';

import 'package:acp_dart/src/acp.dart';
import 'package:acp_dart/src/content_block_converter.dart';
import 'package:acp_dart/src/schema.dart';
import 'package:acp_dart/src/stream.dart';

typedef AppRequestHandler =
    FutureOr<dynamic> Function(dynamic params, AppContext context);
typedef AppNotificationHandler =
    FutureOr<void> Function(dynamic params, AppContext context);
typedef AppConnectHandler = FutureOr<void> Function(AppContext context);
typedef AppOperation<T> = FutureOr<T> Function(AppContext context);
typedef AppParamsParser<Params> = Params Function(Object? params);
typedef AppResponseEncoder<Response> = Object? Function(Response response);
typedef ParsedAppRequestHandler<Params, Response> =
    FutureOr<Response> Function(Params params, AppContext context);
typedef ParsedAppNotificationHandler<Params> =
    FutureOr<void> Function(Params params, AppContext context);

/// Context for making ACP requests and notifications on an active connection.
class AppContext {
  final Connection _connection;
  final Future<ActiveSession> Function(NewSessionRequest request)? _newSession;
  final RequestContext? _requestContext;
  Future<void> _ready = Future<void>.value();

  AppContext._(this._connection, [this._newSession, this._requestContext]);

  Future<void> get ready => _ready;
  Future<void> get closed => _connection.closed;
  bool get isClosed => _connection.isClosed;
  Object? get closeReason => _connection.closeReason;
  Object? get requestId => _requestContext?.requestId;
  bool get isCancelled => _requestContext?.isCancelled ?? false;
  Future<void>? get cancelled => _requestContext?.cancelled;
  Object? get cancelReason => _requestContext?.cancelReason;

  void close([Object? error]) {
    final scope =
        Zone.current[_operationCloseScopeKey] as _OperationCloseScope?;
    if (scope == null) {
      _connection.close(error);
    } else {
      scope.close(_connection, error);
    }
  }

  void _setReady(Future<void> ready) {
    _ready = ready;
  }

  Future<T> request<T>(
    String method, {
    dynamic params,
    Future<void>? cancellation,
    bool stopWaitingOnCancel = false,
  }) async {
    try {
      return cancellation == null
          ? await _connection.sendRequest<T>(method, params)
          : await _connection.sendRequestWithCancellation<T>(
              method,
              cancellation: cancellation,
              params: params,
              stopWaitingOnCancel: stopWaitingOnCancel,
            );
    } on RequestError catch (error) {
      if (_newSession != null &&
          (method == 'session/close' || method == 'session/delete') &&
          error.code == RequestError.resourceNotFoundCode) {
        return <String, dynamic>{} as T;
      }
      rethrow;
    }
  }

  Future<void> notify(String method, [dynamic params]) =>
      _connection.sendNotification(method, params);

  SessionBuilder buildSession(String cwd) {
    final start = _newSession;
    if (start == null) {
      throw StateError('Session creation is available from a client context.');
    }
    return SessionBuilder._(NewSessionRequest(cwd: cwd, mcpServers: []), start);
  }
}

/// A started session and its stream of session updates.
class ActiveSession {
  final NewSessionResponse response;
  final Stream<SessionNotification> updates;
  final Future<PromptResponse> Function(
    List<ContentBlock> prompt,
    Future<void>? cancellation,
    bool stopWaitingOnCancel,
  )
  _prompt;
  final Future<void> Function() _dispose;
  final Future<ActiveSessionMessage> Function() _nextUpdate;

  ActiveSession._(
    this.response,
    this.updates,
    this._prompt,
    this._dispose,
    this._nextUpdate,
  );

  String get sessionId => response.sessionId;

  Future<PromptResponse> prompt(
    Object prompt, {
    Future<void>? cancellation,
    bool stopWaitingOnCancel = false,
  }) => _prompt(_promptBlocks(prompt), cancellation, stopWaitingOnCancel);

  Future<void> dispose() => _dispose();

  Future<ActiveSessionMessage> nextUpdate() => _nextUpdate();
}

sealed class ActiveSessionMessage {
  const ActiveSessionMessage();

  String get kind;
}

class ActiveSessionUpdate extends ActiveSessionMessage {
  final SessionNotification notification;

  const ActiveSessionUpdate(this.notification);

  @override
  String get kind => 'session_update';

  SessionUpdate get update => notification.update;
}

class ActiveSessionStop extends ActiveSessionMessage {
  final PromptResponse response;

  const ActiveSessionStop(this.response);

  @override
  String get kind => 'stop';

  StopReason get stopReason => response.stopReason;
}

/// Builder for starting a session.
class SessionBuilder {
  NewSessionRequest _request;
  final Future<ActiveSession> Function(NewSessionRequest request) _start;

  SessionBuilder._(this._request, this._start);

  NewSessionRequest get request => toRequest();

  SessionBuilder withMcpServer(McpServerBase server) {
    _request = NewSessionRequest(
      meta: _request.meta,
      cwd: _request.cwd,
      additionalDirectories: _request.additionalDirectories == null
          ? null
          : List.of(_request.additionalDirectories!),
      mcpServers: [..._request.mcpServers, server],
      systemPrompt: _request.systemPrompt,
    );
    return this;
  }

  SessionBuilder withAdditionalDirectories(List<String> directories) {
    _request = NewSessionRequest(
      meta: _request.meta,
      cwd: _request.cwd,
      additionalDirectories: List.of(directories),
      mcpServers: List.of(_request.mcpServers),
      systemPrompt: _request.systemPrompt,
    );
    return this;
  }

  /// Sets session instructions when the agent advertises system prompt support.
  SessionBuilder withSystemPrompt(SystemPrompt systemPrompt) {
    _request = NewSessionRequest(
      meta: _request.meta,
      cwd: _request.cwd,
      additionalDirectories: _request.additionalDirectories,
      mcpServers: _request.mcpServers,
      systemPrompt: systemPrompt,
    );
    return this;
  }

  NewSessionRequest toRequest() => NewSessionRequest(
    meta: _request.meta,
    cwd: _request.cwd,
    additionalDirectories: _request.additionalDirectories == null
        ? null
        : List.unmodifiable(_request.additionalDirectories!),
    mcpServers: List.unmodifiable(_request.mcpServers),
    systemPrompt: _request.systemPrompt,
  );

  Future<ActiveSession> start() => _start(toRequest());

  Future<T> withSession<T>(
    FutureOr<T> Function(ActiveSession) operation,
  ) async {
    final session = await start();
    try {
      return await operation(session);
    } finally {
      await session.dispose();
    }
  }
}

/// Agent-side app with request and notification handlers.
class AgentApp {
  final Map<String, AppRequestHandler> _requests = {};
  final Map<String, AppNotificationHandler> _notifications = {};
  final List<AppConnectHandler> _connectHandlers = [];

  AgentApp onRequest(String method, AppRequestHandler handler) {
    _requests[method] = handler;
    return this;
  }

  AgentApp onRequestParsed<Params, Response>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppRequestHandler<Params, Response> handler,
    AppResponseEncoder<Response>? encodeResponse,
  }) => onRequest(method, (params, context) async {
    final response = await handler(parse(params), context);
    return encodeResponse == null ? response : encodeResponse(response);
  });

  AgentApp onNotification(String method, AppNotificationHandler handler) {
    _notifications[method] = handler;
    return this;
  }

  AgentApp onNotificationParsed<Params>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppNotificationHandler<Params> handler,
  }) => onNotification(
    method,
    (params, context) => handler(parse(params), context),
  );

  AgentApp onConnect(AppConnectHandler handler) {
    _connectHandlers.add(handler);
    return this;
  }

  /// Opens an agent connection on [stream].
  ///
  /// If you wrap a server's readable stream and writable sink, pass `send: stream.send` to the [AcpStream] constructor. This preserves awaited writes and lets [onConnect] handlers wait until the server writes the initialize reply.
  AppContext connect(AcpStream stream) {
    final initialize = agentMethods['initialize']!;
    var initialized = false;
    late final AppContext context;
    late final Connection connection;
    Future<dynamic> dispatch(
      String method,
      dynamic params,
      RequestContext? requestContext,
    ) async {
      if (method != initialize &&
          !initialized &&
          _requests.containsKey(initialize)) {
        throw RequestError(
          -32600,
          "Invalid request: ACP connection must be initialized before '$method'",
        );
      }
      final handler = _requests[method];
      if (handler == null) throw RequestError.methodNotFound(method);
      final handlerContext = AppContext._(connection, null, requestContext);
      if (method == initialize) {
        final result = await handler(params, handlerContext);
        initialized = true;
        return result;
      }
      if (method == 'logout' || method == 'session/list') {
        params ??= <String, dynamic>{};
      }
      return handler(params, handlerContext);
    }

    Future<void>? initializeWritten;
    final previous = _receiveInitializeGate;
    // Capture the transport that this connection subscribes to, through stream wrappers.
    _receiveInitializeGate = (gate) {
      initializeWritten = gate;
    };
    try {
      connection = Connection(
        (method, params) => dispatch(method, params, null),
        (method, params) async {
          final handler = _notifications[method];
          if (handler != null) await handler(params, context);
        },
        stream,
        requestContextHandler: (method, params, requestContext) =>
            dispatch(method, params, requestContext),
      );
    } finally {
      _receiveInitializeGate = previous;
    }
    context = AppContext._(connection);
    _observeReady(
      context,
      _runConnectHandlers(
        _connectHandlers,
        context,
        connection,
        startWhen:
            initializeWritten ??
            _initializeGateBySink[stream.writable] ??
            _initializeGateForSender(stream),
      ),
    );
    return context;
  }

  Future<T> connectWith<T>(AcpStream stream, AppOperation<T> operation) async =>
      _runWhileConnected(connect(stream), operation);
}

void Function(Future<void>)? _receiveInitializeGate;
final _initializeGateBySink = Expando<Future<void>>();
(AcpStream, Future<void>)? _connectingTransport;

void agentTransportListened(Future<void> initializeWritten) {
  _receiveInitializeGate?.call(initializeWritten);
}

AppContext connectAgentTransport(
  AgentApp app,
  AcpStream stream,
  Future<void> initializeWritten,
) {
  _initializeGateBySink[stream.writable] = initializeWritten;
  final previous = _connectingTransport;
  _connectingTransport = (stream, initializeWritten);
  try {
    return app.connect(stream);
  } finally {
    _connectingTransport = previous;
  }
}

Future<void>? _initializeGateForSender(AcpStream stream) {
  final transport = _connectingTransport;
  if (transport == null) return null;
  final (source, initializeWritten) = transport;
  return forwardsAcpSend(stream, source) ? initializeWritten : null;
}

/// Client-side app with request and notification handlers.
class ClientApp {
  final Map<String, AppRequestHandler> _requests = {};
  final Map<String, AppNotificationHandler> _notifications = {};
  final List<AppConnectHandler> _connectHandlers = [];

  ClientApp onRequest(String method, AppRequestHandler handler) {
    _requests[method] = handler;
    return this;
  }

  ClientApp onRequestParsed<Params, Response>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppRequestHandler<Params, Response> handler,
    AppResponseEncoder<Response>? encodeResponse,
  }) => onRequest(method, (params, context) async {
    final response = await handler(parse(params), context);
    return encodeResponse == null ? response : encodeResponse(response);
  });

  ClientApp onNotification(String method, AppNotificationHandler handler) {
    _notifications[method] = handler;
    return this;
  }

  ClientApp onNotificationParsed<Params>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppNotificationHandler<Params> handler,
  }) => onNotification(
    method,
    (params, context) => handler(parse(params), context),
  );

  ClientApp onConnect(AppConnectHandler handler) {
    _connectHandlers.add(handler);
    return this;
  }

  AppContext connect(AcpStream stream) => _connect(stream);

  Future<T> connectWith<T>(AcpStream stream, AppOperation<T> operation) async =>
      _runWhileConnected(connect(stream), operation);

  AppContext _connect(AcpStream stream) {
    late final AppContext context;
    final sessions = <String, _ActiveSessionUpdates>{};
    late final Connection connection;
    Future<dynamic> dispatch(
      String method,
      dynamic params,
      RequestContext? requestContext,
    ) async {
      final handler = _requests[method];
      if (handler == null) throw RequestError.methodNotFound(method);
      return handler(
        params,
        AppContext._(
          connection,
          (request) => _startSession(connection, sessions, request),
          requestContext,
        ),
      );
    }

    connection = Connection(
      (method, params) => dispatch(method, params, null),
      (method, params) async {
        if (method == clientMethods['sessionUpdate'] && params != null) {
          final notification = params is SessionNotification
              ? params
              : SessionNotification.fromJson(params as Map<String, dynamic>);
          sessions[notification.sessionId]?.add(notification);
        }
        final handler = _notifications[method];
        if (handler != null) await handler(params, context);
      },
      stream,
      requestContextHandler: (method, params, requestContext) =>
          dispatch(method, params, requestContext),
    );
    unawaited(
      connection.closed.then((_) async {
        final activeSessions = sessions.values.toList();
        sessions.clear();
        for (final session in activeSessions) {
          await session.close(
            connection.closeReason ?? StateError('ACP connection closed'),
          );
        }
      }),
    );
    context = AppContext._(
      connection,
      (request) => _startSession(connection, sessions, request),
    );
    _observeReady(
      context,
      _runConnectHandlers(_connectHandlers, context, connection),
    );
    return context;
  }

  Future<ActiveSession> _startSession(
    Connection connection,
    Map<String, _ActiveSessionUpdates> sessions,
    NewSessionRequest request,
  ) async {
    final response = await connection.sendRequest<dynamic>(
      agentMethods['sessionNew']!,
      request.toJson(),
    );
    final parsed = response is NewSessionResponse
        ? response
        : NewSessionResponse.fromJson(response as Map<String, dynamic>);
    final updates = _ActiveSessionUpdates();
    sessions[parsed.sessionId] = updates;
    return ActiveSession._(
      parsed,
      updates.stream,
      (prompt, cancellation, stopWaitingOnCancel) async {
        updates.events.clearErrors();
        final params = {
          'sessionId': parsed.sessionId,
          'prompt': prompt.map(_encodeContentBlock).toList(),
        };
        try {
          final result = cancellation == null
              ? await connection.sendRequest<dynamic>(
                  agentMethods['sessionPrompt']!,
                  params,
                )
              : await connection.sendRequestWithCancellation<dynamic>(
                  agentMethods['sessionPrompt']!,
                  cancellation: cancellation,
                  params: params,
                  stopWaitingOnCancel: stopWaitingOnCancel,
                );
          final promptResponse = result is PromptResponse
              ? result
              : PromptResponse.fromJson(result as Map<String, dynamic>);
          updates.events.enqueue(ActiveSessionStop(promptResponse));
          return promptResponse;
        } catch (error) {
          updates.events.reject(error);
          rethrow;
        }
      },
      () async {
        if (identical(sessions[parsed.sessionId], updates)) {
          sessions.remove(parsed.sessionId);
        }
        await updates.close(StateError('Active session disposed'));
      },
      updates.events.next,
    );
  }
}

class _ActiveSessionUpdates {
  final StreamController<SessionNotification> _controller =
      StreamController<SessionNotification>.broadcast();
  final _ActiveSessionEventQueue events = _ActiveSessionEventQueue();
  bool _isClosed = false;

  Stream<SessionNotification> get stream => _controller.stream;

  void add(SessionNotification notification) {
    if (_isClosed) return;
    _controller.add(notification);
    events.enqueue(ActiveSessionUpdate(notification));
  }

  Future<void> close(Object error) async {
    if (_isClosed) return;
    _isClosed = true;
    events.fail(error);
    await _controller.close();
  }
}

class _ActiveSessionEventQueue {
  final Queue<Object> _values = Queue<Object>();
  final Queue<Completer<ActiveSessionMessage>> _waiters =
      Queue<Completer<ActiveSessionMessage>>();
  bool _isClosed = false;
  Object? _failure;

  Future<ActiveSessionMessage> next() {
    if (_values.isNotEmpty) {
      final value = _values.removeFirst();
      if (value is _QueuedSessionError) return Future.error(value.error);
      return Future.value(value as ActiveSessionMessage);
    }
    if (_isClosed) return Future.error(_failure!);
    final waiter = Completer<ActiveSessionMessage>();
    _waiters.addLast(waiter);
    return waiter.future;
  }

  void enqueue(ActiveSessionMessage value) {
    if (_isClosed) return;
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete(value);
    } else {
      _values.addLast(value);
    }
  }

  void reject(Object error) {
    if (_isClosed) return;
    if (_waiters.isNotEmpty) {
      while (_waiters.isNotEmpty) {
        _waiters.removeFirst().completeError(error);
      }
    } else {
      _values.addLast(_QueuedSessionError(error));
    }
  }

  void clearErrors() {
    _values.removeWhere((value) => value is _QueuedSessionError);
  }

  void fail(Object error) {
    if (_isClosed) return;
    _isClosed = true;
    _failure = error;
    while (_waiters.isNotEmpty) {
      _waiters.removeFirst().completeError(error);
    }
  }
}

class _QueuedSessionError {
  final Object error;

  const _QueuedSessionError(this.error);
}

final _operationCloseScopeKey = Object();

// Observe the public connection state so this also works with AppContext wrappers.
class _OperationCloseScope {
  final AppContext context;
  final _parent =
      Zone.current[_operationCloseScopeKey] as _OperationCloseScope?;
  bool closedByOperation = false;

  _OperationCloseScope(this.context);

  void close(Connection connection, Object? error) {
    final wasClosed = context.isClosed;
    final parent = _parent;
    if (parent == null) {
      connection.close(error);
    } else {
      parent.close(connection, error);
    }
    if (!wasClosed && context.isClosed) closedByOperation = true;
  }
}

Future<T> _runWhileConnected<T>(
  AppContext context,
  AppOperation<T> operation,
) async {
  final closeScope = _OperationCloseScope(context);
  try {
    final result = context.ready.then<T>((_) {
      if (context.isClosed) throw context.closeReason!;
      return runZoned(
        () => operation(context),
        zoneValues: {_operationCloseScopeKey: closeScope},
      );
    });
    return await Future.any([
      result,
      context.closed.then((_) {
        if (closeScope.closedByOperation) return result;
        throw context.closeReason!;
      }),
    ]);
  } finally {
    context.close();
  }
}

Future<void> _runConnectHandlers(
  List<AppConnectHandler> handlers,
  AppContext context,
  Connection connection, {
  Future<void>? startWhen,
}) async {
  try {
    if (startWhen != null) {
      await Future.any([startWhen, context.closed]);
      if (context.isClosed) throw context.closeReason!;
    }
    for (final handler in handlers) {
      await handler(context);
    }
  } catch (error) {
    connection.close(error);
    rethrow;
  }
}

void _observeReady(AppContext context, Future<void> ready) {
  context._setReady(ready);
  unawaited(ready.catchError((Object _) {}));
}

AgentApp agent() => AgentApp();
ClientApp client() => ClientApp();

List<ContentBlock> _promptBlocks(Object prompt) {
  if (prompt is String) return [TextContentBlock(text: prompt)];
  if (prompt is ContentBlock) return [prompt];
  if (prompt is List<ContentBlock>) return List.of(prompt);
  throw ArgumentError.value(prompt, 'prompt', 'Unsupported prompt content');
}

Map<String, dynamic> _encodeContentBlock(ContentBlock block) =>
    _removeNullFields(const ContentBlockConverter().toJson(block));

Map<String, dynamic> _removeNullFields(Map<String, dynamic> source) {
  final result = <String, dynamic>{};
  for (final entry in source.entries) {
    final value = entry.value;
    if (value == null) continue;
    result[entry.key] = switch (value) {
      Map<String, dynamic>() => _removeNullFields(value),
      List<dynamic>() => value.map(_removeNullValue).toList(),
      _ => value,
    };
  }
  return result;
}

dynamic _removeNullValue(dynamic value) => switch (value) {
  Map<String, dynamic>() => _removeNullFields(value),
  List<dynamic>() => value.map(_removeNullValue).toList(),
  _ => value,
};
