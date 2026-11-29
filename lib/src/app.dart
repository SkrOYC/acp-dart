import 'dart:async';
import 'dart:collection';

import 'package:acp_dart/src/acp.dart';
import 'package:acp_dart/src/content_block_converter.dart';
import 'package:acp_dart/src/schema.dart';
import 'package:acp_dart/src/stream.dart';

/// Handles raw parameters for an incoming request. Returns the JSON-RPC result or throws a [RequestError] to send a protocol error.
typedef AppRequestHandler =
    FutureOr<dynamic> Function(dynamic params, AppContext context);

/// Handles a notification with raw parameters. The sender receives no response.
typedef AppNotificationHandler =
    FutureOr<void> Function(dynamic params, AppContext context);

/// Runs during connection startup. An error closes the connection and fails [AppContext.ready].
typedef AppConnectHandler = FutureOr<void> Function(AppContext context);

/// Runs on a ready connection owned by `connectWith`. Its return value becomes the result of that call.
typedef AppOperation<T> = FutureOr<T> Function(AppContext context);

/// Decodes JSON-RPC parameters before the app invokes the typed handler. The input can be `null` when the peer omits `params`.
typedef AppParamsParser<Params> = Params Function(Object? params);

/// Converts a typed handler result to a JSON-serializable response.
typedef AppResponseEncoder<Response> = Object? Function(Response response);

/// Handles decoded request parameters. A thrown [RequestError] becomes the response error.
typedef ParsedAppRequestHandler<Params, Response> =
    FutureOr<Response> Function(Params params, AppContext context);

/// Handles decoded notification parameters. Completion does not send a response to the peer.
typedef ParsedAppNotificationHandler<Params> =
    FutureOr<void> Function(Params params, AppContext context);

/// Context for making ACP requests and notifications on an active connection.
class AppContext {
  final Connection _connection;
  final Future<ActiveSession> Function(NewSessionRequest request)? _newSession;
  final RequestContext? _requestContext;
  Future<void> _ready = Future<void>.value();

  AppContext._(this._connection, [this._newSession, this._requestContext]);

  /// On the context returned by `connect`, completes after the app's connect handlers finish successfully. A handler failure completes this future with the same error. On a request-scoped context, the future is already complete.
  Future<void> get ready => _ready;

  /// Completes when the connection enters its closed state. [closeReason] carries the reason separately.
  Future<void> get closed => _connection.closed;

  /// Whether the connection has entered its closed state, including after the peer disconnects.
  bool get isClosed => _connection.isClosed;

  /// The error used to reject pending calls, or `null` while the connection is open.
  Object? get closeReason => _connection.closeReason;

  /// The peer's JSON-RPC ID for the incoming request associated with this context. It is `null` outside request handlers.
  Object? get requestId => _requestContext?.requestId;

  /// Whether cancellation has reached the incoming request associated with this context.
  bool get isCancelled => _requestContext?.isCancelled ?? false;

  /// Completes when cancellation reaches the incoming request. This future is available only within a request handler.
  Future<void>? get cancelled => _requestContext?.cancelled;

  /// The error associated with cancellation, or `null` if cancellation has not reached this context.
  Object? get cancelReason => _requestContext?.cancelReason;

  /// Closes the connection and rejects pending requests. If [error] is omitted, pending requests fail with a [StateError].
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

  /// Sends a JSON-RPC request and returns the result cast to `T`.
  ///
  /// If [cancellation] succeeds while the call is pending, the connection sends `$/cancel_request`. With [stopWaitingOnCancel] set, the call also completes locally with the cancellation error. A failed cancellation future closes the connection.
  ///
  /// From a client context, `session/close` and `session/delete` treat a `-32002` response as an empty JSON object.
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

  /// Sends a JSON-RPC notification. The returned future follows [AcpStream.send], which may complete when the transport queues the message. The peer sends no response.
  Future<void> notify(String method, [dynamic params]) =>
      _connection.sendNotification(method, params);

  /// Creates a session builder with an empty server list. [cwd] must be an absolute path. Throws [StateError] on an agent context.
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
  /// The creation result containing the assigned session ID and any initial mode, model, or configuration state supplied by the agent.
  final NewSessionResponse response;

  /// Broadcast notifications for active listeners. The stream closes on disposal or disconnection. Notifications also enter the separate [nextUpdate] queue.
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

  /// The agent-assigned ID used to route requests and updates for this session.
  String get sessionId => response.sessionId;

  /// Sends a prompt as text, one [ContentBlock], or a `List<ContentBlock>`. Other values cause an [ArgumentError].
  ///
  /// If [cancellation] succeeds while the prompt is pending, the connection sends `$/cancel_request`. With [stopWaitingOnCancel] set, the returned future stops waiting for a reply. A failed cancellation future closes the connection.
  ///
  /// A successful prompt enqueues an [ActiveSessionStop] for [nextUpdate].
  Future<PromptResponse> prompt(
    Object prompt, {
    Future<void>? cancellation,
    bool stopWaitingOnCancel = false,
  }) => _prompt(_promptBlocks(prompt), cancellation, stopWaitingOnCancel);

  /// Stops local update delivery and fails pending [nextUpdate] calls. Disposing the handle does not send `session/close`.
  Future<void> dispose() => _dispose();

  /// Consumes the next queued notification or prompt completion in arrival order. This queue accumulates events independently of [updates].
  ///
  /// While waiting, a prompt failure, disposal, or disconnection completes the future with an error.
  Future<ActiveSessionMessage> nextUpdate() => _nextUpdate();
}

/// A queued session notification or successful prompt completion returned by [ActiveSession.nextUpdate].
sealed class ActiveSessionMessage {
  const ActiveSessionMessage();

  /// The event discriminator. `session_update` carries a notification and `stop` marks a completed prompt.
  String get kind;
}

/// A notification routed to the session identified by [notification].
class ActiveSessionUpdate extends ActiveSessionMessage {
  /// The received notification with its session identifier and update payload.
  final SessionNotification notification;

  const ActiveSessionUpdate(this.notification);

  @override
  String get kind => 'session_update';

  /// The variant payload from [notification], with the enclosing session identifier omitted.
  SessionUpdate get update => notification.update;
}

/// The event queued after a successful prompt response arrives.
class ActiveSessionStop extends ActiveSessionMessage {
  /// The prompt result containing the stop reason and any usage information sent by the agent.
  final PromptResponse response;

  const ActiveSessionStop(this.response);

  @override
  String get kind => 'stop';

  /// The protocol reason the agent stopped processing the prompt.
  StopReason get stopReason => response.stopReason;
}

/// Builder for starting a session.
class SessionBuilder {
  NewSessionRequest _request;
  final Future<ActiveSession> Function(NewSessionRequest request) _start;

  SessionBuilder._(this._request, this._start);

  /// A shallow snapshot of the current request, with unmodifiable directory and MCP server lists.
  NewSessionRequest get request => toRequest();

  /// Appends an MCP server to the request for session creation. The agent connects to it. HTTP and SSE descriptors require the corresponding [McpCapabilities].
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

  /// Replaces the session's extra workspace roots with a copy of [directories]. Supply absolute paths after the agent advertises [SessionCapabilities.additionalDirectories].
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

  /// Sets client-provided session instructions. Requires [SessionCapabilities.systemPrompt]. `override` mode additionally requires [SessionSystemPromptModeCapabilities.override].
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

  /// Copies the request for serialization or inspection. Changes to the builder's directory and server lists do not affect this snapshot.
  NewSessionRequest toRequest() => NewSessionRequest(
    meta: _request.meta,
    cwd: _request.cwd,
    additionalDirectories: _request.additionalDirectories == null
        ? null
        : List.unmodifiable(_request.additionalDirectories!),
    mcpServers: List.unmodifiable(_request.mcpServers),
    systemPrompt: _request.systemPrompt,
  );

  /// Sends `session/new` and starts local update delivery for the returned session ID.
  Future<ActiveSession> start() => _start(toRequest());

  /// Starts a session, runs [operation], and disposes the local session handle when it returns or throws.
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

  /// Registers a raw request handler for [method], replacing any existing request handler for that method.
  AgentApp onRequest(String method, AppRequestHandler handler) {
    _requests[method] = handler;
    return this;
  }

  /// Registers a typed request handler for [method]. [parse] runs before [handler], and [encodeResponse] can convert the handler's result for transmission.
  AgentApp onRequestParsed<Params, Response>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppRequestHandler<Params, Response> handler,
    AppResponseEncoder<Response>? encodeResponse,
  }) => onRequest(method, (params, context) async {
    final response = await handler(parse(params), context);
    return encodeResponse == null ? response : encodeResponse(response);
  });

  /// Registers a raw notification handler for [method], replacing any existing notification handler for that method.
  AgentApp onNotification(String method, AppNotificationHandler handler) {
    _notifications[method] = handler;
    return this;
  }

  /// Registers a notification handler that receives the result of [parse]. Notifications produce no protocol response.
  AgentApp onNotificationParsed<Params>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppNotificationHandler<Params> handler,
  }) => onNotification(
    method,
    (params, context) => handler(parse(params), context),
  );

  /// Appends a startup handler. Handlers run in registration order. On server-backed transports, they start after the initialize reply is written.
  AgentApp onConnect(AppConnectHandler handler) {
    _connectHandlers.add(handler);
    return this;
  }

  /// Opens an agent connection on [stream].
  ///
  /// If you wrap a server's readable stream and writable sink, pass `send: stream.send` to the [AcpStream] constructor. This preserves awaited writes and lets [onConnect] handlers wait until the server writes the initialize reply.
  ///
  /// A registered initialize handler gates requests on this connection. Other requests receive `-32600` until initialization succeeds.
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

  /// Runs [operation] after connection startup and closes the connection when it completes. If the peer disconnects first, the call fails with the connection's close reason.
  ///
  /// If [operation] closes its context, its result or error determines the outcome.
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

  /// Registers a handler for an agent's raw request. A registration for [method] replaces its previous request handler.
  ClientApp onRequest(String method, AppRequestHandler handler) {
    _requests[method] = handler;
    return this;
  }

  /// Registers a handler for an agent's request with decoded parameters. [encodeResponse], when supplied, runs on the successful result.
  ClientApp onRequestParsed<Params, Response>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppRequestHandler<Params, Response> handler,
    AppResponseEncoder<Response>? encodeResponse,
  }) => onRequest(method, (params, context) async {
    final response = await handler(parse(params), context);
    return encodeResponse == null ? response : encodeResponse(response);
  });

  /// Registers a handler for an agent's raw notification, replacing any existing notification handler for [method]. Session updates still reach the matching active session.
  ClientApp onNotification(String method, AppNotificationHandler handler) {
    _notifications[method] = handler;
    return this;
  }

  /// Registers a handler for decoded agent notifications. Session updates also reach active sessions regardless of this registration.
  ClientApp onNotificationParsed<Params>({
    required String method,
    required AppParamsParser<Params> parse,
    required ParsedAppNotificationHandler<Params> handler,
  }) => onNotification(
    method,
    (params, context) => handler(parse(params), context),
  );

  /// Appends a startup handler and runs it in registration order when opening a connection. A failure closes the connection.
  ClientApp onConnect(AppConnectHandler handler) {
    _connectHandlers.add(handler);
    return this;
  }

  /// Starts accepting agent messages on [stream]. The returned context exposes startup readiness and supports creating sessions.
  AppContext connect(AcpStream stream) => _connect(stream);

  /// Runs [operation] after connect handlers finish. The connection closes when the operation completes, and an earlier peer disconnect fails the call.
  ///
  /// If [operation] closes its context, its result or error determines the outcome.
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

/// Creates an agent app with no handlers registered. Requests without a registered handler receive a method-not-found response.
AgentApp agent() => AgentApp();

/// Creates a client app with no handlers registered. Each connection has independent active-session update delivery.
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
