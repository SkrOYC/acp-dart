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

Future<HttpClientRequest> _flushPost(
  HttpClient client,
  Uri url,
  Map<String, dynamic> message,
  String connectionId,
) async {
  final request = await client.postUrl(url);
  final body = utf8.encode(jsonEncode(message));
  request.headers.contentType = ContentType.json;
  request.headers.set('Acp-Connection-Id', connectionId);
  request.contentLength = body.length;
  request.add(body);
  await request.flush().timeout(_timeout);
  return request;
}

class _HttpPeer {
  _HttpPeer(this.server, this.onMessage, {this.onDelete}) {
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
  final Future<void> Function()? onDelete;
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
    if (request.method == 'DELETE') await onDelete?.call();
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

class _ClosingCookieStore extends MemoryAcpCookieStore {
  _ClosingCookieStore(this.onCookie);

  final void Function() onCookie;

  @override
  void store(Iterable<String> setCookieHeaders) {
    super.store(setCookieHeaders);
    if (setCookieHeaders.any((header) => header.startsWith('close='))) {
      onCookie();
    }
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
    final peer = _HttpPeer(server, (_, _, _) {});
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
    final events = peer.streams[null]!;
    events.write('data: {"jsonrpc":"2.0",\ndata: "method":"${'x' * 45}"}\n\n');
    await events.flush();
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
    'closing aborts an in-flight HTTP write before DELETE completes',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final postStarted = Completer<void>();
      final deleteStarted = Completer<void>();
      final releasePost = Completer<void>();
      final releaseDelete = Completer<void>();
      final peer = _HttpPeer(
        server,
        (_, _, _) async {
          postStarted.complete();
          await releasePost.future;
        },
        onDelete: () async {
          deleteStarted.complete();
          await releaseDelete.future;
        },
      );
      final stream = createHttpStream(peer.url.toString());
      addTearDown(stream.writable.close);
      final incoming = StreamIterator(stream.readable);
      addTearDown(incoming.cancel);
      await stream.send(_request(1, 'initialize', {})).timeout(_timeout);
      expect(await incoming.moveNext().timeout(_timeout), isTrue);

      final failed = expectLater(
        stream.send(_request(2, '_held', {})),
        throwsA(anyOf(isA<IOException>(), isA<StateError>())),
      );
      Future<void>? closing;
      try {
        await postStarted.future.timeout(_timeout);
        closing = incoming.cancel();
        await deleteStarted.future.timeout(_timeout);
        await failed.timeout(_timeout);
        await expectLater(
          stream.send(_request(3, '_after_close', {})),
          throwsStateError,
        );
      } finally {
        releasePost.complete();
        releaseDelete.complete();
        await closing?.timeout(_timeout);
      }
    },
  );

  test(
    'closing the HTTP sink drains queued writes and rejects new sends',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final peer = _HttpPeer(server, (_, _, _) {});
      final stream = createHttpStream(peer.url.toString());
      final incoming = StreamIterator(stream.readable);
      addTearDown(incoming.cancel);
      stream.writable.add(_request(1, 'initialize', {}));
      final closing = stream.writable.close();
      await expectLater(
        stream.send(_request(2, '_late', {})),
        throwsStateError,
      );
      expect(await incoming.moveNext().timeout(_timeout), isTrue);
      expect(incoming.current['id'], 1);
      await closing.timeout(_timeout);
      await peer.deleted.future.timeout(_timeout);
    },
  );

  for (final closeDuringInitialize in [true, false]) {
    final responseType = closeDuringInitialize ? 'initialize' : 'session SSE';
    test('closing on $responseType headers settles the active write', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final deletes = <(String?, String?)>[];
      var posts = 0;
      server.listen((request) async {
        final response = request.response;
        response.done.ignore();
        if (request.method == 'POST') {
          posts++;
          final message =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          response.headers.set('Acp-Connection-Id', 'issued-connection');
          if (closeDuringInitialize) {
            response.headers.add(HttpHeaders.setCookieHeader, 'close=1');
          }
          response.write(
            jsonEncode(_result(message['id'], {'protocolVersion': 1})),
          );
        } else if (request.method == 'GET') {
          if (request.headers.value('Acp-Session-Id') == 'session-1') {
            response.headers.add(HttpHeaders.setCookieHeader, 'close=1');
          }
          response.headers.contentType = ContentType('text', 'event-stream');
          response.write(': ready\n\n');
          await response.flush();
          return;
        } else if (request.method == 'DELETE') {
          deletes.add((
            request.headers.value('Acp-Connection-Id'),
            request.headers.value(HttpHeaders.cookieHeader),
          ));
        }
        await response.close();
      });

      final closedByCookie = Completer<void>();
      late StreamSubscription<Map<String, dynamic>> subscription;
      final stream = createHttpStream(
        'http://${server.address.address}:${server.port}',
        options: HttpStreamOptions(
          cookieStore: _ClosingCookieStore(
            () => closedByCookie.complete(subscription.cancel()),
          ),
        ),
      );
      addTearDown(stream.writable.close);
      final received = <Map<String, dynamic>>[];
      final initialized = Completer<void>();
      subscription = stream.readable.listen((message) {
        received.add(message);
        if (!initialized.isCompleted) initialized.complete();
      });
      addTearDown(subscription.cancel);

      final initialize = stream.send(_request(1, 'initialize', {}));
      if (!closeDuringInitialize) {
        await initialize.timeout(_timeout);
        await initialized.future.timeout(_timeout);
      }
      final pending = closeDuringInitialize
          ? initialize
          : stream.send(
              _request(2, 'session/prompt', {
                'sessionId': 'session-1',
                'prompt': [],
              }),
            );
      await expectLater(pending.timeout(_timeout), throwsStateError);
      await closedByCookie.future.timeout(_timeout);
      expect(deletes, [('issued-connection', 'close=1')]);
      expect(posts, 1);
      expect(received, hasLength(closeDuringInitialize ? 0 : 1));
    });
  }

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
      const outputLimit = 128;
      final stalledContext = Completer<AppContext>();
      var blockedCalls = 0;
      var healthySessions = 0;
      final app = agent()
          .onConnect((context) {
            if (!stalledContext.isCompleted) stalledContext.complete(context);
          })
          .onRequest('initialize', (_, _) => {'protocolVersion': 1})
          .onRequest(
            'session/new',
            (_, _) => {'sessionId': 'healthy-${++healthySessions}'},
          )
          .onRequest('_blocked', (_, _) {
            blockedCalls++;
            return {};
          });
      final server = await AcpHttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        agent: app,
        limits: const AcpHttpServerLimits(
          maxBufferedBytes: outputLimit,
          maxOutputStall: Duration(seconds: 1),
        ),
      );
      addTearDown(server.close);
      final stalledClient = HttpClient();
      addTearDown(() => stalledClient.close(force: true));
      final url = Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
      );
      final initialized = await _post(
        stalledClient,
        url,
        _request(1, 'initialize', {'protocolVersion': 1}),
      ).timeout(_timeout);
      expect(initialized.statusCode, HttpStatus.ok);
      final stalledId = initialized.headers.value('Acp-Connection-Id')!;
      await initialized.drain<void>().timeout(_timeout);
      final stalled = await stalledContext.future.timeout(_timeout);

      final healthy = client().connect(createHttpStream(url.toString()));
      addTearDown(healthy.close);
      expect(
        await healthy
            .request<Map<String, dynamic>>(
              'initialize',
              params: {'protocolVersion': 1},
            )
            .timeout(_timeout),
        {'protocolVersion': 1},
      );
      Future<Map<String, dynamic>> startHealthySession() => healthy
          .request<Map<String, dynamic>>(
            'session/new',
            params: {'cwd': Directory.current.path, 'mcpServers': []},
          )
          .timeout(_timeout);

      // Awaiting the notification leaves the oversized event in the unread queue.
      await stalled
          .notify('session/update', {
            'sessionId': 'unread',
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'x' * outputLimit},
            },
          })
          .timeout(_timeout);

      final request = await _flushPost(
        stalledClient,
        url,
        _request(2, '_blocked', {}),
        stalledId,
      ).timeout(_timeout);
      final blocked = request.close();

      expect(await startHealthySession(), {'sessionId': 'healthy-1'});

      final rejected = await blocked.timeout(_timeout);
      expect(rejected.statusCode, HttpStatus.notFound);
      await rejected.drain<void>().timeout(_timeout);
      await stalled.closed.timeout(_timeout);
      expect(blockedCalls, 0);
      expect(await startHealthySession(), {'sessionId': 'healthy-2'});
    },
  );

  test(
    'draining an SSE queue admits the waiting request and its reply',
    () async {
      const outputLimit = 128;
      final connected = Completer<AppContext>();
      final barrier = Completer<void>();
      var sessionCalls = 0;
      final app = agent()
          .onConnect(connected.complete)
          .onRequest('initialize', (_, _) => {'protocolVersion': 1})
          .onRequest('session/new', (_, _) {
            sessionCalls++;
            return {'sessionId': 'after-drain'};
          })
          .onNotification('_probe_sent', (_, _) => barrier.complete());
      final server = await AcpHttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        agent: app,
        limits: const AcpHttpServerLimits(
          maxBufferedBytes: outputLimit,
          maxOutputStall: Duration(seconds: 30),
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
      ).timeout(_timeout);
      expect(initialized.statusCode, HttpStatus.ok);
      final connectionId = initialized.headers.value('Acp-Connection-Id')!;
      await initialized.drain<void>().timeout(_timeout);
      final context = await connected.future.timeout(_timeout);

      // The oversized notification fills the connection queue before any SSE reader opens.
      final queued = {'text': 'x' * outputLimit};
      await context.notify('_fill', queued).timeout(_timeout);
      final request = await _flushPost(
        client,
        url,
        _request(2, 'session/new', {
          'cwd': Directory.current.path,
          'mcpServers': [],
        }),
        connectionId,
      ).timeout(_timeout);
      var responseArrived = false;
      final pending = request.close().then((response) {
        responseArrived = true;
        return response;
      });
      pending.ignore();

      final observed = await _post(client, url, {
        'jsonrpc': '2.0',
        'method': '_probe_sent',
      }, connectionId: connectionId).timeout(_timeout);
      expect(observed.statusCode, HttpStatus.accepted);
      await observed.drain<void>().timeout(_timeout);
      await barrier.future.timeout(_timeout);
      expect(sessionCalls, 0);
      expect(responseArrived, isFalse);

      final get = await client.getUrl(url).timeout(_timeout);
      get.headers.set('Acp-Connection-Id', connectionId);
      get.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      final response = await get.close().timeout(_timeout);
      expect(response.statusCode, HttpStatus.ok);
      final events = StreamIterator(
        utf8.decoder
            .bind(response)
            .transform(const LineSplitter())
            .where((line) => line.startsWith('data: '))
            .map((line) => jsonDecode(line.substring(6))),
      );
      addTearDown(events.cancel);
      expect(await events.moveNext().timeout(_timeout), isTrue);
      expect(events.current, {
        'jsonrpc': '2.0',
        'method': '_fill',
        'params': queued,
      });

      final admitted = await pending.timeout(_timeout);
      expect(admitted.statusCode, HttpStatus.accepted);
      await admitted.drain<void>().timeout(_timeout);
      expect(await events.moveNext().timeout(_timeout), isTrue);
      expect(events.current, _result(2, {'sessionId': 'after-drain'}));
      expect(sessionCalls, 1);
      expect(context.isClosed, isFalse);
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
