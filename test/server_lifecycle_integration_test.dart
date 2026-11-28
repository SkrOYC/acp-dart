import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

const _timeout = Duration(seconds: 3);
const _initialize = {
  'jsonrpc': '2.0',
  'id': 1,
  'method': 'initialize',
  'params': {'protocolVersion': 1},
};

Future<AcpHttpServer> _serve(AgentApp app, {bool useFactory = false}) async {
  final server = await AcpHttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
    agent: useFactory ? null : app,
    createAgent: useFactory ? () => app : null,
  );
  addTearDown(server.close);
  return server;
}

Uri _uri(AcpHttpServer server, String scheme) =>
    Uri(scheme: scheme, host: server.address.address, port: server.port);

class _HttpPeer {
  _HttpPeer(AcpHttpServer server) : uri = _uri(server, 'http') {
    addTearDown(() => client.close(force: true));
  }

  final Uri uri;
  final client = HttpClient();

  Future<HttpClientResponse> request(
    String method, {
    String? connectionId,
    Map<String, dynamic>? message,
  }) async {
    final request = await client.openUrl(method, uri);
    if (connectionId != null) {
      request.headers.set('Acp-Connection-Id', connectionId);
    }
    if (method == 'GET') {
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    }
    if (message != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(message));
    }
    return request.close().timeout(_timeout);
  }

  Future<(String, Map<String, dynamic>)> initialize() async {
    final response = await request('POST', message: _initialize);
    expect(response.statusCode, HttpStatus.ok);
    final body = await utf8.decoder.bind(response).join().timeout(_timeout);
    return (
      response.headers.value('Acp-Connection-Id')!,
      jsonDecode(body) as Map<String, dynamic>,
    );
  }

  Future<void> expectClosed(String connectionId) async {
    final response = await request(
      'POST',
      connectionId: connectionId,
      message: {'jsonrpc': '2.0', 'id': 2, 'method': '_ping'},
    );
    expect(response.statusCode, HttpStatus.notFound);
    await response.drain<void>().timeout(_timeout);
    final events = await request('GET', connectionId: connectionId);
    expect(events.statusCode, HttpStatus.notFound);
    await events.drain<void>().timeout(_timeout);
  }
}

class _Startup {
  _Startup({bool delegate = false, void Function()? beforeConnect})
    : app = _DecoratingAgent(
        delegate: delegate ? agent() : null,
        beforeConnect: beforeConnect,
      ) {
    (app.delegate ?? app)
        .onRequest('initialize', (_, _) async {
          initializing.complete();
          await allowInitialize.future;
          return {'protocolVersion': 1};
        })
        .onConnect((context) async {
          started.complete(context);
          await context.notify('_ready');
          final response = await context.request<Object?>('_startup_callback');
          callback.complete(response);
        });
    addTearDown(() {
      if (!allowInitialize.isCompleted) allowInitialize.complete();
    });
  }

  final _DecoratingAgent app;
  final initializing = Completer<void>();
  final allowInitialize = Completer<void>();
  final started = Completer<AppContext>();
  final callback = Completer<Object?>();

  Future<void> releaseHandshake() async {
    await initializing.future.timeout(_timeout);
    expect(app.connectCalls, 1);
    expect(app.incomingMethods, ['initialize']);
    expect(started.isCompleted, isFalse);
    allowInitialize.complete();
  }
}

class _DecoratingAgent extends AgentApp {
  _DecoratingAgent({this.delegate, this.beforeConnect});

  final AgentApp? delegate;
  final void Function()? beforeConnect;
  int connectCalls = 0;
  bool rejectNextConnect = false;
  final incomingMethods = <String>[];

  @override
  AppContext connect(AcpStream stream) {
    connectCalls++;
    if (rejectNextConnect) {
      rejectNextConnect = false;
      throw StateError('Connect override rejected the connection');
    }
    beforeConnect?.call();
    final decorated = AcpStream(
      readable: stream.readable.map((message) {
        if (message['method'] case final String method) {
          incomingMethods.add(method);
        }
        return message;
      }),
      writable: stream.writable,
      send: stream.send,
    );
    return delegate?.connect(decorated) ?? super.connect(decorated);
  }
}

class _HandshakeAgent extends AgentApp {
  _HandshakeAgent(this._duringInitialize);

  final FutureOr<void> Function(AppContext, AcpStream) _duringInitialize;

  @override
  AppContext connect(AcpStream stream) {
    onRequest('initialize', (_, context) async {
      await _duringInitialize(context, stream);
      return {'protocolVersion': 1};
    });
    return super.connect(stream);
  }
}

Map<String, dynamic> _callbackReply(Map<String, dynamic> request) => {
  'jsonrpc': '2.0',
  'id': request['id'],
  'result': {'received': true},
};

Stream<Map<String, dynamic>> _sseMessages(HttpClientResponse response) => utf8
    .decoder
    .bind(response)
    .transform(const LineSplitter())
    .where((line) => line.startsWith('data: '))
    .map((line) => jsonDecode(line.substring(6)) as Map<String, dynamic>);

void main() {
  for (final (useFactory, delegate) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    final binding = useFactory ? 'createAgent' : 'agent';
    final override = delegate
        ? 'delegates a wrapped stream'
        : 'wraps its stream';
    test(
      'HTTP $binding binding preserves startup for an app that $override',
      () async {
        final startup = _Startup(delegate: delegate);
        final peer = _HttpPeer(
          await _serve(startup.app, useFactory: useFactory),
        );
        final initialized = peer.initialize();
        await startup.releaseHandshake();
        final (connectionId, initializeResult) = await initialized;
        expect(initializeResult['result'], {'protocolVersion': 1});

        final eventsResponse = await peer.request(
          'GET',
          connectionId: connectionId,
        );
        expect(eventsResponse.statusCode, HttpStatus.ok);
        final messages = StreamIterator(_sseMessages(eventsResponse));
        addTearDown(messages.cancel);
        expect(await messages.moveNext().timeout(_timeout), isTrue);
        expect(messages.current['method'], '_ready');
        expect(await messages.moveNext().timeout(_timeout), isTrue);
        expect(messages.current['method'], '_startup_callback');
        final accepted = await peer.request(
          'POST',
          connectionId: connectionId,
          message: _callbackReply(messages.current),
        );
        expect(accepted.statusCode, HttpStatus.accepted);
        await accepted.drain<void>().timeout(_timeout);
        expect(await startup.callback.future.timeout(_timeout), {
          'received': true,
        });

        final context = await startup.started.future.timeout(_timeout);
        await context.ready.timeout(_timeout);
        context.close();
        expect(await messages.moveNext().timeout(_timeout), isFalse);
        await peer.expectClosed(connectionId);
      },
    );

    test(
      'WebSocket $binding binding preserves startup for an app that $override',
      () async {
        final startup = _Startup(delegate: delegate);
        final server = await _serve(startup.app, useFactory: useFactory);
        final socket = await WebSocket.connect(_uri(server, 'ws').toString());
        addTearDown(socket.close);
        final messages = StreamIterator(
          socket.map(
            (data) => jsonDecode(data as String) as Map<String, dynamic>,
          ),
        );
        addTearDown(messages.cancel);
        expect(startup.started.isCompleted, isFalse);
        socket.add(jsonEncode(_initialize));
        await startup.releaseHandshake();

        expect(await messages.moveNext().timeout(_timeout), isTrue);
        expect(messages.current['result'], {'protocolVersion': 1});
        expect(await messages.moveNext().timeout(_timeout), isTrue);
        expect(messages.current['method'], '_ready');
        expect(await messages.moveNext().timeout(_timeout), isTrue);
        expect(messages.current['method'], '_startup_callback');
        socket.add(jsonEncode(_callbackReply(messages.current)));
        expect(await startup.callback.future.timeout(_timeout), {
          'received': true,
        });

        final context = await startup.started.future.timeout(_timeout);
        await context.ready.timeout(_timeout);
        context.close();
        expect(await messages.moveNext().timeout(_timeout), isFalse);
        expect(socket.closeCode, WebSocketStatus.goingAway);
      },
    );
  }

  test(
    'only the connection returned by the override waits for initialize',
    () async {
      final directInput = StreamController<Map<String, dynamic>>();
      final directOutput = StreamController<Map<String, dynamic>>();
      final directMessage = directOutput.stream.first;
      final directApp = agent().onConnect(
        (context) => context.notify('_direct'),
      );
      AppContext? direct;
      addTearDown(() async {
        direct?.close();
        await directInput.close();
        await directOutput.close();
      });
      final startup = _Startup(
        delegate: true,
        beforeConnect: () {
          direct = directApp.connect(
            AcpStream(
              readable: directInput.stream,
              writable: directOutput.sink,
            ),
          );
        },
      );
      final peer = _HttpPeer(await _serve(startup.app));
      final initialized = peer.initialize();
      await startup.initializing.future.timeout(_timeout);
      expect((await directMessage.timeout(_timeout))['method'], '_direct');
      await startup.releaseHandshake();
      final (_, response) = await initialized;
      expect(response['result'], {'protocolVersion': 1});
    },
  );

  test(
    'a reused app starts direct connections during a network handshake',
    () async {
      final entered = Completer<void>();
      final allowInitialize = Completer<void>();
      addTearDown(() {
        if (!allowInitialize.isCompleted) allowInitialize.complete();
      });
      final app = _DecoratingAgent()..rejectNextConnect = true;
      app
          .onRequest('initialize', (_, _) async {
            entered.complete();
            await allowInitialize.future;
            return {'protocolVersion': 1};
          })
          .onConnect((context) => context.notify('_ready'));
      final peer = _HttpPeer(await _serve(app));
      final rejected = await peer.request('POST', message: _initialize);
      expect(rejected.statusCode, HttpStatus.internalServerError);
      await rejected.drain<void>().timeout(_timeout);

      final network = peer.initialize();
      await entered.future.timeout(_timeout);
      final incoming = StreamController<Map<String, dynamic>>();
      final outgoing = StreamController<Map<String, dynamic>>();
      final directMessage = outgoing.stream.first;
      final direct = app.connect(
        AcpStream(readable: incoming.stream, writable: outgoing.sink),
      );
      addTearDown(() async {
        direct.close();
        await incoming.close();
        await outgoing.close();
      });
      await direct.ready.timeout(_timeout);
      expect(
        await directMessage.timeout(_timeout),
        containsPair('method', '_ready'),
      );

      allowInitialize.complete();
      final (connectionId, _) = await network;
      final events = await peer.request('GET', connectionId: connectionId);
      expect(
        await _sseMessages(events).first.timeout(_timeout),
        containsPair('method', '_ready'),
      );
      expect(app.connectCalls, 3);
    },
  );

  final initializeFailures =
      <String, FutureOr<void> Function(AppContext, AcpStream)>{
        'a notification before the reply': (context, _) =>
            context.notify('_too_early'),
        'an awaited request before the reply': (context, _) async {
          await context.request<Object?>('_too_early');
        },
        'an unmatched reply': (_, stream) {
          stream.writable.add({
            'jsonrpc': '2.0',
            'id': 2,
            'result': {'protocolVersion': 1},
          });
        },
        'app closure before replying': (context, _) => context.close(),
        'app closure after queuing a reply': (context, stream) async {
          final write = stream.send({
            'jsonrpc': '2.0',
            'id': context.requestId,
            'result': {'protocolVersion': 1},
          });
          context.close();
          await write;
        },
      };
  for (final failure in initializeFailures.entries) {
    for (final webSocket in [false, true]) {
      final transport = webSocket ? 'WebSocket' : 'HTTP';
      test(
        '$transport initialize fails promptly with ${failure.key}',
        () async {
          var starts = 0;
          final app = _HandshakeAgent(failure.value).onConnect((_) {
            starts++;
          });
          final server = await _serve(app);
          Map<String, dynamic> failureReply;
          if (webSocket) {
            final socket = await WebSocket.connect(
              _uri(server, 'ws').toString(),
            );
            addTearDown(socket.close);
            final messages = StreamIterator(socket);
            addTearDown(messages.cancel);
            socket.add(jsonEncode(_initialize));
            expect(await messages.moveNext().timeout(_timeout), isTrue);
            failureReply =
                jsonDecode(messages.current as String) as Map<String, dynamic>;
            expect(await messages.moveNext().timeout(_timeout), isFalse);
            expect(socket.closeCode, WebSocketStatus.internalServerError);
          } else {
            final peer = _HttpPeer(server);
            final response = await peer.request('POST', message: _initialize);
            expect(response.statusCode, HttpStatus.internalServerError);
            expect(response.headers.value('Acp-Connection-Id'), isNull);
            final body = await utf8.decoder
                .bind(response)
                .join()
                .timeout(_timeout);
            failureReply = jsonDecode(body) as Map<String, dynamic>;
          }
          expect(failureReply, {
            'jsonrpc': '2.0',
            'id': 1,
            'error': {
              'code': -32603,
              'message': 'Initialize failed',
              'data': 'Expected initialize response from agent',
            },
          });
          expect(starts, 0);
        },
      );
    }
  }

  for (final closeByDelete in [true, false]) {
    test(
      'SSE ends cleanly when ${closeByDelete ? 'DELETE closes the connection' : 'the server shuts down'}',
      () async {
        final server = await _serve(
          agent().onRequest('initialize', (_, _) => {'protocolVersion': 1}),
        );
        final peer = _HttpPeer(server);
        final (connectionId, _) = await peer.initialize();
        final response = await peer.request('GET', connectionId: connectionId);
        expect(response.statusCode, HttpStatus.ok);
        final body = utf8.decoder.bind(response).join();
        if (closeByDelete) {
          final deleted = await peer.request(
            'DELETE',
            connectionId: connectionId,
          );
          expect(deleted.statusCode, HttpStatus.accepted);
          await deleted.drain<void>().timeout(_timeout);
          await peer.expectClosed(connectionId);
        } else {
          await server.close().timeout(_timeout);
        }
        expect(await body.timeout(_timeout), ':\n\n');
      },
    );
  }

  test(
    'failed onConnect closes SSE and rejects traffic for the old ID',
    () async {
      final contextReady = Completer<AppContext>();
      final fail = Completer<void>();
      addTearDown(() {
        if (!fail.isCompleted) fail.complete();
      });
      final peer = _HttpPeer(
        await _serve(
          agent()
              .onRequest('initialize', (_, _) => {'protocolVersion': 1})
              .onConnect((context) async {
                contextReady.complete(context);
                await fail.future;
                throw StateError('Startup failed');
              }),
        ),
      );
      final (connectionId, initialized) = await peer.initialize();
      expect(initialized['result'], {'protocolVersion': 1});
      final response = await peer.request('GET', connectionId: connectionId);
      expect(response.statusCode, HttpStatus.ok);
      final body = utf8.decoder.bind(response).join();
      final context = await contextReady.future.timeout(_timeout);
      final failed = expectLater(context.ready, throwsStateError);
      fail.complete();
      await failed.timeout(_timeout);
      await context.closed.timeout(_timeout);
      expect(await body.timeout(_timeout), ':\n\n');
      await peer.expectClosed(connectionId);
    },
  );

  test('failed initialize replies never run onConnect', () async {
    var starts = 0;
    final server = await _serve(
      agent()
          .onRequest('initialize', (_, _) => throw RequestError.invalidParams())
          .onConnect((_) {
            starts++;
          }),
    );
    final peer = _HttpPeer(server);
    final (connectionId, initialized) = await peer.initialize();
    expect(initialized['error']['code'], -32602);
    await peer.expectClosed(connectionId);

    final socket = await WebSocket.connect(_uri(server, 'ws').toString());
    addTearDown(socket.close);
    final messages = StreamIterator(
      socket.map((data) => jsonDecode(data as String) as Map<String, dynamic>),
    );
    addTearDown(messages.cancel);
    socket.add(jsonEncode(_initialize));
    expect(await messages.moveNext().timeout(_timeout), isTrue);
    expect(messages.current['error']['code'], -32602);
    expect(await messages.moveNext().timeout(_timeout), isFalse);
    expect(starts, 0);
  });
}
