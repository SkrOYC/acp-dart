import 'dart:async';

import 'package:acp_dart/src/acp.dart';
import 'package:acp_dart/src/app.dart';
import 'package:acp_dart/src/protocol_version.dart';
import 'package:acp_dart/src/schema.dart';
import 'package:acp_dart/src/stream.dart';
import 'package:test/test.dart';

void main() {
  test(
    'agent requests wait for successful initialization per connection',
    () async {
      var sessionsCreated = 0;
      final server = agent()
        ..onRequestParsed<InitializeRequest, InitializeResponse>(
          method: 'initialize',
          parse: (value) =>
              InitializeRequest.fromJson(value as Map<String, dynamic>),
          handler: (params, context) =>
              InitializeResponse(protocolVersion: acpProtocolVersion),
        )
        ..onRequest('session/new', (_, _) {
          sessionsCreated++;
          return NewSessionResponse(sessionId: 'session-$sessionsCreated');
        });

      AppContext connectClient() {
        final pair = _ByteStreams();
        final agentContext = server.connect(pair.agent);
        final clientContext = client().connect(pair.client);
        addTearDown(() async {
          agentContext.close();
          clientContext.close();
          await pair.close();
        });
        return clientContext;
      }

      final first = connectClient();
      final request = NewSessionRequest(
        cwd: '/workspace',
        mcpServers: [],
      ).toJson();
      await expectLater(
        first.request<Object?>('session/new', params: request),
        throwsA(_requestError(-32600)),
      );
      await expectLater(
        first.request<Object?>('initialize', params: <String, dynamic>{}),
        throwsA(_requestError(-32602)),
      );
      await expectLater(
        first.request<Object?>('session/new', params: request),
        throwsA(_requestError(-32600)),
      );

      final initialize = InitializeRequest(protocolVersion: acpProtocolVersion);
      for (var attempt = 0; attempt < 2; attempt++) {
        final response = await first.request<Map<String, dynamic>>(
          'initialize',
          params: initialize.toJson(),
        );
        expect(response['protocolVersion'], acpProtocolVersion);
      }
      final second = connectClient();
      await expectLater(
        second.request<Object?>('session/new', params: request),
        throwsA(_requestError(-32600)),
      );
      expect(sessionsCreated, 0);

      final created = await first.request<Map<String, dynamic>>(
        'session/new',
        params: request,
      );
      expect(created['sessionId'], 'session-1');
    },
  );

  test('parameterless stable methods accept omitted and null params', () async {
    final pair = _ByteStreams();
    final requests = <Object?>[];
    final app = agent()
      ..onRequestParsed<ListSessionsRequest, ListSessionsResponse>(
        method: 'session/list',
        parse: (value) =>
            ListSessionsRequest.fromJson(value as Map<String, dynamic>),
        handler: (params, _) => ListSessionsResponse(sessions: []),
      )
      ..onRequestParsed<LogoutRequest, LogoutResponse>(
        method: 'logout',
        parse: (value) => LogoutRequest.fromJson(value as Map<String, dynamic>),
        handler: (params, _) {
          requests.add(params.toJson());
          return LogoutResponse(meta: params.meta);
        },
      )
      ..onRequest('_echo', (params, _) => params);
    final context = app.connect(pair.agent);
    final replies = StreamIterator(pair.client.readable);
    addTearDown(() async {
      context.close();
      await replies.cancel();
      await pair.close();
    });

    var id = 0;
    Future<Map<String, dynamic>> request(
      String method, {
      bool includeParams = false,
      Object? params,
    }) async {
      await pair.client.send({
        'jsonrpc': '2.0',
        'id': ++id,
        'method': method,
        if (includeParams) 'params': params,
      });
      expect(await replies.moveNext(), isTrue);
      expect(replies.current['id'], id);
      return replies.current;
    }

    for (final includeParams in [false, true]) {
      final list = await request('session/list', includeParams: includeParams);
      expect(list['result'], containsPair('sessions', isEmpty));
      final logout = await request('logout', includeParams: includeParams);
      expect(logout['result'], isEmpty);
      final custom = await request('_echo', includeParams: includeParams);
      expect(custom, containsPair('result', isNull));
    }
    final invalid = await request(
      'session/list',
      includeParams: true,
      params: [],
    );
    expect(invalid['error'], containsPair('code', -32602));
    final next = await request('session/list');
    expect(next['result'], containsPair('sessions', isEmpty));
    final malformed = await request(
      'logout',
      includeParams: true,
      params: {'_meta': []},
    );
    expect(malformed['result'], isEmpty);
    final metadata = {
      '_meta': {'traceId': 'example'},
    };
    final valid = await request(
      'logout',
      includeParams: true,
      params: metadata,
    );
    expect(valid['result'], metadata);
    expect(requests, [isEmpty, isEmpty, isEmpty, metadata]);
  });

  test(
    'client connectWith preserves the result after the callback closes',
    () async {
      final pair = _ByteStreams();
      final peer = agent()
          .onRequest('example/value', (_, _) => 42)
          .connect(pair.agent);
      addTearDown(() async {
        peer.close();
        await pair.close();
      });

      final result = await client().connectWith(pair.client, (context) async {
        final value = await context.request<int>('example/value');
        context.close();
        await context.closed;
        return value;
      });
      expect(result, 42);
    },
  );

  test(
    'agent connectWith preserves the callback error after it closes a wrapped context',
    () async {
      final pair = _ByteStreams();
      final peer = client().connect(pair.client);
      final closeReason = StateError('local close');
      final operationError = StateError('callback failed');
      addTearDown(() async {
        peer.close();
        await pair.close();
      });

      late final AppContext context;
      final result = _WrappingAgent().connectWith(pair.agent, (
        connected,
      ) async {
        context = connected;
        context.close(closeReason);
        await context.closed;
        throw operationError;
      });
      await expectLater(result, throwsA(same(operationError)));
      expect(context.closeReason, same(closeReason));
    },
  );

  test('connectWith reports a failed startup handler and closes', () async {
    final pair = _ByteStreams();
    final peer = agent().connect(pair.agent);
    final started = Completer<AppContext>();
    final startup = Completer<void>();
    final startupError = StateError('startup failed');
    final app = client()
      ..onConnect((context) {
        started.complete(context);
        return startup.future;
      });
    addTearDown(() async {
      peer.close();
      await pair.close();
    });

    final result = app.connectWith(pair.client, (_) {
      fail('The operation must wait for successful startup');
    });
    final failure = expectLater(result, throwsA(same(startupError)));
    final context = await started.future;
    startup.completeError(startupError);
    await failure;
    await expectLater(context.ready, throwsA(same(startupError)));
    await context.closed;
    expect(context.closeReason, same(startupError));
  });

  test(
    'agent connectWith rejects if its peer reaches EOF during work',
    () async {
      final pair = _ByteStreams();
      final peer = client().connect(pair.client);
      final started = Completer<AppContext>();
      final work = Completer<String>();
      final result = agent().connectWith(pair.agent, (context) {
        peer.close();
        started.complete(context);
        return work.future;
      });
      final failure = expectLater(result, throwsA(isA<StateError>()));
      final context = await started.future;
      await pair.client.writable.close();
      await failure;
      expect(context.isClosed, isTrue);
      work.complete('late result');
      await pair.close();
    },
  );

  test(
    'client connectWith rejects peer read failure during readiness',
    () async {
      final pair = _ByteStreams();
      final started = Completer<AppContext>();
      final finishReady = Completer<void>();
      final peerError = StateError('peer read failed');
      var ranOperation = false;
      final app = client()
        ..onConnect((context) {
          started.complete(context);
          return finishReady.future;
        });
      final result = app.connectWith(pair.client, (context) {
        ranOperation = true;
      });
      final failure = expectLater(result, throwsA(same(peerError)));
      final context = await started.future;
      pair.agent.writable.addError(peerError);
      await failure;
      expect(context.closeReason, same(peerError));
      finishReady.complete();
      await context.ready;
      expect(ranOperation, isFalse);
      await pair.close();
    },
  );
  test('connectWith reports a transport write failure during work', () async {
    final pair = _ByteStreams();
    final received = Completer<void>();
    final peer = agent()
        .onNotification('example/write', (_, _) => received.complete())
        .connect(pair.agent);
    final transmission = Completer<void>();
    final work = Completer<void>();
    final writeError = StateError('peer write failed');
    final stream = AcpStream(
      readable: pair.client.readable,
      writable: pair.client.writable,
      send: (message) async {
        await pair.client.send(message);
        await transmission.future;
      },
    );
    addTearDown(() async {
      peer.close();
      await pair.close();
    });

    final result = client().connectWith(stream, (context) async {
      await expectLater(
        context.notify('example/write'),
        throwsA(same(writeError)),
      );
      await work.future;
    });
    final failure = expectLater(result, throwsA(same(writeError)));
    await received.future;
    transmission.completeError(writeError);
    await failure;
    work.complete();
  });
}

Matcher _requestError(int code) =>
    isA<RequestError>().having((error) => error.code, 'code', code);

class _WrappingAgent extends AgentApp {
  @override
  AppContext connect(AcpStream stream) {
    final context = super.connect(stream);
    final wrapper = _LifecycleContextWrapper(context);
    expect(wrapper.closed, isNot(same(context.closed)));
    return wrapper;
  }
}

class _LifecycleContextWrapper implements AppContext {
  final AppContext _delegate;

  _LifecycleContextWrapper(this._delegate);

  @override
  Future<void> get ready => _delegate.ready;

  @override
  Future<void> get closed async => await _delegate.closed;

  @override
  bool get isClosed => _delegate.isClosed;

  @override
  Object? get closeReason => _delegate.closeReason;

  @override
  void close([Object? error]) => _delegate.close(error);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ByteStreams {
  final _agentInput = StreamController<List<int>>();
  final _clientInput = StreamController<List<int>>();

  late final agent = ndJsonStream(_agentInput.stream, _clientInput.sink);
  late final client = ndJsonStream(_clientInput.stream, _agentInput.sink);

  Future<void> close() async {
    await agent.writable.close();
    await client.writable.close();
  }
}
