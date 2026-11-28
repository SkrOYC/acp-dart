import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

const _timeout = Duration(seconds: 3);

Map<String, dynamic> _request(
  int id,
  String method,
  Map<String, dynamic> params,
) => {'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params};

Map<String, dynamic> _result(Object? id, Map<String, dynamic> result) => {
  'jsonrpc': '2.0',
  'id': id,
  'result': result,
};

Future<HttpClientResponse> _post(
  HttpClient client,
  Uri url,
  Map<String, dynamic> message, {
  String? connectionId,
}) async {
  final request = await client.postUrl(url);
  request.headers.contentType = ContentType.json;
  if (connectionId != null) {
    request.headers.set('Acp-Connection-Id', connectionId);
  }
  request.write(jsonEncode(message));
  return request.close();
}

class _HttpPeer {
  _HttpPeer(this.server, this.onMessage) {
    server.listen((request) async {
      try {
        await _handle(request);
      } on IOException {
        // The client can cancel an ignored body or an event stream.
      }
    });
  }

  final HttpServer server;
  final FutureOr<void> Function(
    _HttpPeer peer,
    HttpResponse response,
    Map<String, dynamic> message,
  )
  onMessage;
  final streams = <String?, HttpResponse>{};
  final deleted = Completer<void>();
  final _streamWaiters = <String?, Completer<HttpResponse>>{};

  Uri get url =>
      Uri(scheme: 'http', host: server.address.address, port: server.port);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.done.ignore();
    if (request.method == 'GET') {
      final session = request.headers.value('Acp-Session-Id');
      if (session == 'conflicting') {
        response.statusCode = 409;
        response.write('Already attached');
        await response.close();
        return;
      }
      response.bufferOutput = false;
      response.headers.contentType = ContentType('text', 'event-stream');
      if (session == 'child') {
        response.write(
          'data: {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Child text"}}}}\n\n',
        );
      }
      response.write(': ready\n\n');
      await response.flush();
      streams[session] = response;
      _streamWaiters.remove(session)?.complete(response);
      return;
    }

    if (request.method == 'POST') {
      final message =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      if (message['method'] == 'initialize') {
        response.headers.set('Acp-Connection-Id', 'test-peer');
        response.write(
          jsonEncode(_result(message['id'], {'protocolVersion': 1})),
        );
      } else {
        response.statusCode = HttpStatus.accepted;
        await onMessage(this, response, message);
      }
    }
    await response.close();
    if (request.method == 'DELETE' && !deleted.isCompleted) deleted.complete();
  }

  Future<void> emit(String? session, Map<String, dynamic> message) async {
    final response =
        streams[session] ??
        await _streamWaiters
            .putIfAbsent(session, Completer<HttpResponse>.new)
            .future
            .timeout(_timeout);
    response.write('data: ${jsonEncode(message)}\n\n');
    await response.flush();
  }
}

void main() {
  test(
    'NDJSON enforces a byte limit, excluding CRLF split across chunks',
    () async {
      final output = StreamController<List<int>>();
      output.stream.listen((_) {});
      final stream = ndJsonStream(
        Stream.fromIterable([utf8.encode('{}\r'), utf8.encode('\n{ }\n')]),
        output.sink,
        maxMessageBytes: 2,
      );
      final incoming = StreamIterator(stream.readable);
      expect(await incoming.moveNext(), isTrue);
      expect(incoming.current, isEmpty);
      await expectLater(
        incoming.moveNext(),
        throwsA(isA<AcpMessageTooLargeException>()),
      );
      await incoming.cancel();
      await stream.writable.close();
    },
  );

  test('HTTP client bounds the complete multiline SSE payload', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final peer = _HttpPeer(server, (peer, response, message) async {
      final events = peer.streams[null]!;
      events.write(
        'data: {"jsonrpc":"2.0",\ndata: "method":"${'x' * 45}"}\n\n',
      );
      await events.flush();
    });
    final stream = createHttpStream(
      peer.url.toString(),
      options: const HttpStreamOptions(maxMessageBytes: 64),
    );
    final incoming = StreamIterator(stream.readable);
    addTearDown(incoming.cancel);
    addTearDown(stream.writable.close);
    await stream.send(_request(1, 'initialize', {}));
    expect(await incoming.moveNext().timeout(_timeout), isTrue);
    expect(incoming.current['id'], 1);
    await peer
        .emit(null, {'jsonrpc': '2.0', 'method': 'ready'})
        .timeout(_timeout);
    expect(await incoming.moveNext().timeout(_timeout), isTrue);
    await stream.send(_request(2, '_oversized', {}));
    await expectLater(
      incoming.moveNext().timeout(_timeout),
      throwsA(isA<AcpMessageTooLargeException>()),
    );
  });

  test(
    'request and session HTTP failures leave unrelated traffic connected',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final peer = _HttpPeer(server, (peer, response, message) async {
        final method = message['method'];
        final session = (message['params'] as Map?)?['sessionId'] as String?;
        if (method == '_bad_request') {
          response.statusCode = 422;
          response.write('{"reason":"Rejected"}');
          return;
        }
        if (method == '_bad_session') {
          response.statusCode = 409;
          response.write('Session requires reload');
          return;
        }
        if (method == '_session_eof') {
          await peer.streams.remove(session)!.close();
          return;
        }
        await peer
            .emit(session, _result(message['id'], {'ok': true}))
            .timeout(_timeout);
      });
      final connection = Connection(
        (_, _) async => null,
        (_, _) async {},
        createHttpStream(peer.url.toString()),
      );
      addTearDown(connection.close);
      await connection.sendRequest<Object?>('initialize', {}).timeout(_timeout);

      await expectLater(
        connection.sendRequest<Object?>('_bad_request').timeout(_timeout),
        throwsA(
          isA<RequestError>().having(
            (error) => error.data,
            'transport diagnostics',
            {
              'status': 422,
              'body': {'reason': 'Rejected'},
            },
          ),
        ),
      );
      for (final method in ['_bad_session', '_healthy']) {
        await expectLater(
          connection
              .sendRequest<Object?>(method, {'sessionId': 'rejected'})
              .timeout(_timeout),
          throwsA(
            isA<RequestError>().having((error) => error.data, 'status', {
              'status': 409,
              'body': 'Session requires reload',
            }),
          ),
        );
      }
      await expectLater(
        connection
            .sendRequest<Object?>('_healthy', {'sessionId': 'conflicting'})
            .timeout(_timeout),
        throwsA(
          isA<RequestError>().having((error) => error.data, 'status', {
            'status': 409,
            'body': 'Already attached',
          }),
        ),
      );
      await expectLater(
        connection
            .sendRequest<Object?>('_session_eof', {'sessionId': 'detached'})
            .timeout(_timeout),
        throwsA(
          isA<RequestError>().having(
            (error) => error.message,
            'message',
            contains('session SSE stream closed'),
          ),
        ),
      );
      expect(
        await connection
            .sendRequest<Object?>('_healthy', {'sessionId': 'detached'})
            .timeout(_timeout),
        {'ok': true},
      );
      expect(
        await connection
            .sendRequest<Object?>('session/resume', {'sessionId': 'rejected'})
            .timeout(_timeout),
        {'ok': true},
      );
      expect(
        await connection.sendRequest<Object?>('_healthy').timeout(_timeout),
        {'ok': true},
      );
    },
  );

  test('HTTP client subscribes to an announced subagent session', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final peer = _HttpPeer(server, (_, _, _) {});
    final receive = StreamController<Map<String, dynamic>>();
    addTearDown(receive.close);
    final connection = Connection(
      (_, _) async => null,
      (_, params) async => receive.add(params as Map<String, dynamic>),
      createHttpStream(peer.url.toString()),
    );
    addTearDown(connection.close);
    final incoming = StreamIterator(receive.stream);
    addTearDown(incoming.cancel);
    await connection.sendRequest<Object?>('initialize', {}).timeout(_timeout);
    await peer
        .emit(null, {
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': 'parent',
            'update': {
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child',
            },
          },
        })
        .timeout(_timeout);
    expect(await incoming.moveNext().timeout(_timeout), isTrue);
    expect(incoming.current['sessionId'], 'parent');
    expect(await incoming.moveNext().timeout(_timeout), isTrue);
    expect(incoming.current['sessionId'], 'child');
  });

  test('ignored POST bodies do not block the next request or close', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final release = Completer<void>();
    final stalled = Completer<void>();
    addTearDown(release.complete);
    final peer = _HttpPeer(server, (peer, response, message) async {
      final method = message['method'];
      if (method == '_stalled') {
        stalled.complete();
        await release.future;
        return;
      }
      if (method == '_ignore_body') {
        response.bufferOutput = false;
        response.write('Unfinished HTTP response body');
        await response.flush();
      }
      await peer.emit(null, _result(message['id'], {'ok': true}));
      if (method == '_ignore_body') await release.future;
    });
    final connection = Connection(
      (_, _) async => null,
      (_, _) async {},
      createHttpStream(peer.url.toString()),
    );
    addTearDown(connection.close);
    await connection.sendRequest<Object?>('initialize', {}).timeout(_timeout);
    for (final method in ['_ignore_body', '_next']) {
      expect(await connection.sendRequest<Object?>(method).timeout(_timeout), {
        'ok': true,
      });
    }
    final pending = expectLater(
      connection.sendRequest<Object?>('_stalled'),
      throwsStateError,
    );
    await stalled.future.timeout(_timeout);
    connection.close();
    await pending.timeout(_timeout);
    await peer.deleted.future.timeout(_timeout);
  });

  test(
    'HTTP server rejects both declared and streamed oversized bodies',
    () async {
      final server = await AcpHttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        agent: agent(),
        limits: const AcpHttpServerLimits(maxRequestBodyBytes: 64),
      );
      addTearDown(server.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final url = Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
      );
      for (final chunked in [false, true]) {
        final post = await client.postUrl(url);
        post.headers.contentType = ContentType.json;
        if (!chunked) post.contentLength = 65;
        post.add(List.filled(65, 32));
        final response = await post.close().timeout(_timeout);
        expect(response.statusCode, HttpStatus.requestEntityTooLarge);
        await response.drain<void>();
      }
    },
  );

  test(
    'an unconsumed SSE queue stalls requests and closes only its connection',
    () async {
      final closed = Completer<void>();
      var accepted = 0;
      final app = agent()
          .onConnect(
            (context) =>
                unawaited(context.closed.then((_) => closed.complete())),
          )
          .onRequest('initialize', (_, _) => {'protocolVersion': 1})
          .onRequest('_buffer_response', (_, context) async {
            await context.notify('session/update', {
              'sessionId': 'unread',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'x' * 128},
              },
            });
            return {};
          })
          .onRequest('_count', (_, _) {
            accepted++;
            return {};
          });
      final server = await AcpHttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        agent: app,
        limits: const AcpHttpServerLimits(
          maxBufferedBytes: 128,
          maxOutputStall: Duration(milliseconds: 200),
        ),
      );
      addTearDown(server.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final url = Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
      );
      final initialized = await _post(
        client,
        url,
        _request(1, 'initialize', {'protocolVersion': 1}),
      );
      final connection = initialized.headers.value('Acp-Connection-Id')!;
      await initialized.drain<void>();
      final sent = await _post(
        client,
        url,
        _request(2, '_buffer_response', {}),
        connectionId: connection,
      );
      expect(sent.statusCode, HttpStatus.accepted);
      await sent.drain<void>();
      await closed.future.timeout(_timeout);
      final rejected = await _post(
        client,
        url,
        _request(3, '_count', {}),
        connectionId: connection,
      );
      expect(rejected.statusCode, HttpStatus.notFound);
      await rejected.drain<void>();
      expect(accepted, 0);
    },
  );

  test(
    'the server closes a connection with too many unread session streams',
    () async {
      final closed = Completer<void>();
      final app = agent()
          .onConnect(
            (context) =>
                unawaited(context.closed.then((_) => closed.complete())),
          )
          .onRequest('initialize', (_, _) => {'protocolVersion': 1})
          .onRequest('_overflow', (_, context) async {
            for (final id in ['first', 'second']) {
              await context.notify('session/update', {
                'sessionId': id,
                'update': {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': id},
                },
              });
            }
            return {};
          });
      final server = await AcpHttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        createAgent: () => app,
        limits: const AcpHttpServerLimits(
          maxBufferedSessionStreams: 1,
          maxIdLength: 8,
        ),
      );
      addTearDown(server.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final url = Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
      );
      final initialized = await _post(
        client,
        url,
        _request(1, 'initialize', {'protocolVersion': 1}),
      );
      final connection = initialized.headers.value('Acp-Connection-Id')!;
      await initialized.drain<void>();
      final badId = await _post(client, url, {
        ..._request(2, '_overflow', {}),
        'id': 'too-long-id',
      }, connectionId: connection);
      expect(badId.statusCode, HttpStatus.badRequest);
      await badId.drain<void>();
      final oversized = await _post(
        client,
        url,
        _request(3, '_overflow', {}),
        connectionId: connection,
      );
      expect(oversized.statusCode, HttpStatus.accepted);
      await oversized.drain<void>();
      await closed.future.timeout(_timeout);
    },
  );

  test('WebSocket server rejects oversized complete text messages', () async {
    final server = await AcpHttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
      agent: agent(),
      limits: const AcpHttpServerLimits(maxMessageBytes: 32),
    );
    addTearDown(server.close);
    final socket = await WebSocket.connect(
      'ws://${server.address.address}:${server.port}',
    );
    socket.add('é' * 17);
    await socket.drain<void>().timeout(_timeout);
    expect(socket.closeCode, WebSocketStatus.messageTooBig);
  });

  test('WebSocket client rejects oversized complete text messages', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add('é' * 17);
    });
    final stream = createWebSocketStream(
      'ws://${server.address.address}:${server.port}',
      options: const WebSocketStreamOptions(maxMessageBytes: 32),
    );
    addTearDown(stream.writable.close);
    await expectLater(
      stream.readable.first.timeout(_timeout),
      throwsA(isA<AcpMessageTooLargeException>()),
    );
  });
}
