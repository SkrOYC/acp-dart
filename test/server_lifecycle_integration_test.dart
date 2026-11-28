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

Future<AcpHttpServer> _serve(AgentApp app) async {
  final server = await AcpHttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
    agent: app,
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
  _Startup() {
    app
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

  final app = agent();
  final initializing = Completer<void>();
  final allowInitialize = Completer<void>();
  final started = Completer<AppContext>();
  final callback = Completer<Object?>();

  Future<void> releaseHandshake() async {
    await initializing.future.timeout(_timeout);
    expect(started.isCompleted, isFalse);
    allowInitialize.complete();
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
  test(
    'HTTP onConnect runs after initialize and can request the client',
    () async {
      final startup = _Startup();
      final peer = _HttpPeer(await _serve(startup.app));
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

  test('WebSocket initialize reply precedes onConnect traffic', () async {
    final startup = _Startup();
    final server = await _serve(startup.app);
    final socket = await WebSocket.connect(_uri(server, 'ws').toString());
    addTearDown(socket.close);
    final messages = StreamIterator(
      socket.map((data) => jsonDecode(data as String) as Map<String, dynamic>),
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
    expect(await startup.callback.future.timeout(_timeout), {'received': true});

    final context = await startup.started.future.timeout(_timeout);
    await context.ready.timeout(_timeout);
    context.close();
    expect(await messages.moveNext().timeout(_timeout), isFalse);
    expect(socket.closeCode, WebSocketStatus.goingAway);
  });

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
