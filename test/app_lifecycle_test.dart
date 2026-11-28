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
      ..onRequest('logout', (params, _) {
        requests.add(params);
        return <String, dynamic>{};
      })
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
    expect(requests, [isEmpty, isEmpty]);
  });

  test(
    'agent connectWith rejects if its peer reaches EOF during work',
    () async {
      final pair = _ByteStreams();
      final started = Completer<AppContext>();
      final work = Completer<String>();
      final result = agent().connectWith(pair.agent, (context) {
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
}

Matcher _requestError(int code) =>
    isA<RequestError>().having((error) => error.code, 'code', code);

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
