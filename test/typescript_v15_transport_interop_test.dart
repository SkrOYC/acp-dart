import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

import 'typescript_peer_configuration.dart';

const _callbackScenarios = {
  'allow-permission': (
    permission: 'allow-allow-permission',
    content: 'alpha fixture',
  ),
  'reject-permission': (
    permission: 'reject-reject-permission',
    content: 'bravo fixture',
  ),
  'cancel-permission': (permission: 'cancelled', content: 'charlie fixture'),
  'reconnect': (permission: 'allow-reconnect', content: 'delta fixture'),
};

String _filePath(String label) => '/virtual/$label.txt';

class _ToolProcess {
  _ToolProcess(this.process, this.lines, this.stderr);

  final Process process;
  final StreamIterator<String> lines;
  final Future<String> stderr;

  Future<void> stop() async {
    process.kill(ProcessSignal.sigterm);
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
    await lines.cancel();
  }
}

class _DartStressState {
  int connections = 0;
  int initializes = 0;
  int prompts = 0;
  int sessionCancels = 0;
  int requestCancels = 0;
  final callbacks = <String, Map<String, String>>{};
}

class _DartStressAgent extends Agent implements ProtocolCancellationHandler {
  _DartStressAgent(this.client, this.state) {
    state.connections += 1;
  }

  final AgentSideConnection client;
  final _DartStressState state;
  final Set<String> sessions = {};
  final Map<String, Completer<void>> sessionCancellation = {};
  Completer<void>? requestCancellation;
  int nextSession = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<InitializeResponse> initialize(InitializeRequest params) async {
    state.initializes += 1;
    return InitializeResponse(
      protocolVersion: acpProtocolVersion,
      agentCapabilities: AgentCapabilities(loadSession: false),
      authMethods: const [],
    );
  }

  @override
  Future<NewSessionResponse> newSession(NewSessionRequest params) async {
    nextSession += 1;
    final sessionId = 'dart-${state.connections}-$nextSession';
    sessions.add(sessionId);
    return NewSessionResponse(sessionId: sessionId);
  }

  Future<void> _sendText(String sessionId, String text) => client.sessionUpdate(
    SessionNotification(
      sessionId: sessionId,
      update: AgentMessageChunkSessionUpdate(
        content: TextContentBlock(text: text),
      ),
    ),
  );

  @override
  Future<PromptResponse> prompt(PromptRequest params) async {
    state.prompts += 1;
    if (!sessions.contains(params.sessionId)) {
      throw RequestError.resourceNotFound(params.sessionId);
    }
    final text = params.prompt
        .whereType<TextContentBlock>()
        .map((block) => block.text)
        .join();
    if (text == 'cancel-with-session') {
      final cancellation = Completer<void>();
      sessionCancellation[params.sessionId] = cancellation;
      await _sendText(params.sessionId, '$text:ready');
      await cancellation.future;
      sessionCancellation.remove(params.sessionId);
      return PromptResponse(stopReason: StopReason.cancelled);
    }
    if (text == 'cancel-with-request') {
      final cancellation = Completer<void>();
      requestCancellation = cancellation;
      await _sendText(params.sessionId, '$text:ready');
      await cancellation.future;
      requestCancellation = null;
      return PromptResponse(stopReason: StopReason.cancelled);
    }

    await _sendText(params.sessionId, '$text:first');
    final permission = await client.requestPermission(
      RequestPermissionRequest(
        sessionId: params.sessionId,
        toolCall: ToolCallUpdate(
          toolCallId: '$text-${params.sessionId}',
          title: 'Read file',
        ),
        options: [
          PermissionOption(
            optionId: 'allow-$text',
            name: 'Allow once',
            kind: PermissionOptionKind.allowOnce,
          ),
          PermissionOption(
            optionId: 'reject-$text',
            name: 'Reject once',
            kind: PermissionOptionKind.rejectOnce,
          ),
        ],
      ),
    );
    final outcome = switch (permission.outcome) {
      SelectedOutcome selected => selected.optionId,
      CancelledOutcome() => 'cancelled',
      _ => 'unknown',
    };
    final file = await client.readTextFile(
      ReadTextFileRequest(
        sessionId: params.sessionId,
        path: _filePath(text),
        line: 1,
        limit: 20,
      ),
    );
    state.callbacks[text] = {
      'sessionId': params.sessionId,
      'permission': outcome,
      'content': file.content,
    };
    await _sendText(params.sessionId, '$text:second:$outcome:${file.content}');
    return PromptResponse(stopReason: StopReason.endTurn);
  }

  @override
  Future<void> cancel(CancelNotification params) async {
    state.sessionCancels += 1;
    final cancellation = sessionCancellation[params.sessionId];
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  @override
  Future<void> cancelRequest(CancelRequestNotification params) async {
    state.requestCancels += 1;
    final cancellation = requestCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }
}

Future<_ToolProcess> _startTool(
  String script,
  Map<String, String> environment,
) async {
  final process = await Process.start(
    'bun',
    ['run', script],
    environment: {...Platform.environment, ...environment},
  );
  final lines = StreamIterator(
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  return _ToolProcess(
    process,
    lines,
    process.stderr.transform(utf8.decoder).join(),
  );
}

Map<String, dynamic> _map(dynamic value) =>
    Map<String, dynamic>.from(value as Map);

String _sessionId(dynamic response) => _map(response)['sessionId'] as String;

Future<void> _expectRequestError(
  Future<dynamic> request,
  int expectedCode,
) async {
  try {
    await request;
    fail('Expected request error $expectedCode');
  } on RequestError catch (error) {
    expect(error.code, expectedCode);
  }
}

Future<int> _malformedHttpProbe(String url) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(Uri.parse(url));
    request.headers.contentType = ContentType.json;
    request.write('{malformed-json');
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, dynamic>> _httpJson(String url) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    expect(response.statusCode, HttpStatus.ok, reason: body);
    return _map(jsonDecode(body));
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, String>> _runDartClientRound(
  AcpStream stream, {
  required bool full,
}) async {
  final sessionsById = <String, String>{};
  final permissions = <String, int>{};
  final reads = <String, int>{};
  final updates = <String, List<String>>{};
  final unexpectedEvents = <String>[];
  final cancellationReady = <String, (String, Completer<void>)>{};
  final app = client()
      .onRequest('session/request_permission', (params, _) {
        final request = _map(params);
        final sessionId = request['sessionId'] as String;
        final label = sessionsById[sessionId];
        final scenario = _callbackScenarios[label];
        if (scenario == null) {
          final message = 'Permission requested for unknown session $sessionId';
          unexpectedEvents.add(message);
          fail(message);
        }
        expect(_map(request['toolCall'])['toolCallId'], '$label-$sessionId');
        if (scenario.permission != 'cancelled') {
          final options = request['options'] as List;
          expect(
            options.map((option) => _map(option)['optionId']),
            contains(scenario.permission),
          );
        }
        permissions.update(sessionId, (count) => count + 1, ifAbsent: () => 1);
        return {
          'outcome': scenario.permission == 'cancelled'
              ? {'outcome': 'cancelled'}
              : {'outcome': 'selected', 'optionId': scenario.permission},
        };
      })
      .onRequest('fs/read_text_file', (params, _) {
        final request = _map(params);
        final sessionId = request['sessionId'] as String;
        final label = sessionsById[sessionId];
        final scenario = _callbackScenarios[label];
        if (label == null || scenario == null) {
          final message = 'File read requested for unknown session $sessionId';
          unexpectedEvents.add(message);
          fail(message);
        }
        expect(request['path'], _filePath(label));
        reads.update(sessionId, (count) => count + 1, ifAbsent: () => 1);
        return {'content': scenario.content};
      })
      .onNotification('session/update', (params, _) {
        if (params case {
          'sessionId': final String sessionId,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': final String text},
          },
        }) {
          if (cancellationReady[sessionId] case (final expected, final ready)) {
            if (text != expected || ready.isCompleted) {
              unexpectedEvents.add(
                'Unexpected readiness for $sessionId: $text',
              );
            }
            if (!ready.isCompleted) ready.complete();
            return;
          }
          if (!sessionsById.containsKey(sessionId)) {
            unexpectedEvents.add('Unknown session $sessionId received $text');
            return;
          }
          final received = updates[sessionId] ??= [];
          received.add(text);
          if (received.length > 2) {
            unexpectedEvents.add('Extra update for $sessionId: $text');
          }
          return;
        }
        unexpectedEvents.add('Unexpected session update: $params');
      });
  final context = app.connect(stream);
  await context.ready;
  final sessionsByLabel = <String, String>{};

  Future<String> createSession(String label) async => _sessionId(
    await context.request(
      'session/new',
      params: {'cwd': '/interop/$label', 'mcpServers': []},
    ),
  );

  Future<dynamic> prompt(
    String sessionId,
    String label, {
    Future<void>? cancellation,
  }) => context.request(
    'session/prompt',
    params: {
      'sessionId': sessionId,
      'prompt': [
        {'type': 'text', 'text': label},
      ],
    },
    cancellation: cancellation,
  );

  Future<void> verifyCancellation(
    String label, {
    required bool cancelRequest,
  }) async {
    final sessionId = await createSession(label);
    final ready = Completer<void>();
    cancellationReady[sessionId] = ('$label:ready', ready);
    final signal = cancelRequest ? Completer<void>() : null;
    final pending = prompt(sessionId, label, cancellation: signal?.future);
    final waiting = await Future.any([
      ready.future.then((_) => true),
      pending.then((_) => false),
    ]);
    expect(
      waiting,
      isTrue,
      reason: '$label returned before the readiness update',
    );
    if (signal == null) {
      await context.notify('session/cancel', {'sessionId': sessionId});
    } else {
      signal.complete();
    }
    expect(_map(await pending)['stopReason'], 'cancelled');
  }

  try {
    final initialized = _map(
      await context.request(
        'initialize',
        params: {
          'protocolVersion': acpProtocolVersion,
          'clientCapabilities': {
            'fs': {'readTextFile': true, 'writeTextFile': false},
          },
        },
      ),
    );
    expect(initialized['protocolVersion'], acpProtocolVersion);
    if (full) {
      await _expectRequestError(
        context.request('interop/missing', params: {}),
        -32601,
      );
      await _expectRequestError(prompt('missing-session', 'invalid'), -32002);
    }

    final labels = full
        ? ['allow-permission', 'reject-permission', 'cancel-permission']
        : ['reconnect'];
    await Future.wait(
      labels.map((label) async {
        final sessionId = await createSession(label);
        expect(sessionsById, isNot(contains(sessionId)));
        sessionsById[sessionId] = label;
        sessionsByLabel[label] = sessionId;
      }),
    );
    await Future.wait(
      sessionsByLabel.entries.map((entry) async {
        final label = entry.key;
        final sessionId = entry.value;
        final (permission: permission, content: content) =
            _callbackScenarios[label]!;
        expect(_map(await prompt(sessionId, label))['stopReason'], 'end_turn');
        expect(updates[sessionId], [
          '$label:first',
          '$label:second:$permission:$content',
        ], reason: 'Updates for $label on session $sessionId');
        expect(
          permissions[sessionId],
          1,
          reason: 'Permission callback for $label',
        );
        expect(reads[sessionId], 1, reason: 'File read callback for $label');
      }),
    );

    if (full) {
      await verifyCancellation('cancel-with-session', cancelRequest: false);
      await verifyCancellation('cancel-with-request', cancelRequest: true);
    }
    expect(unexpectedEvents, isEmpty);
  } finally {
    context.close();
    await stream.writable.close();
  }
  await expectLater(
    context.request('initialize', params: {}),
    throwsStateError,
  );
  return sessionsByLabel;
}

void main() {
  for (final peer in typeScriptPeers) {
    _registerTransportTests(peer);
  }
  test(
    'Dart follows a child session announced by the TypeScript 2.12.0 HTTP server',
    () async {
      const timeout = Duration(seconds: 10);
      final server = await _startTool('tool/typescript_v15_http_server.ts', {
        ...publishedTypeScriptPeer.environment,
        'ACP_INTEROP_TRANSPORT': 'http',
      });
      addTearDown(server.stop);
      final listening = await server.lines.moveNext().timeout(timeout);
      if (!listening) fail('Peer did not start: ${await server.stderr}');
      final ready = _map(jsonDecode(server.lines.current));
      final endpoint = ready['url'] as String;
      final notifications = StreamController<SessionNotification>();
      final received = StreamIterator(notifications.stream);
      final firstUpdate = received.moveNext();
      addTearDown(() async {
        await received.cancel();
        await notifications.close();
      });
      final app = client().onNotificationParsed<SessionNotification>(
        method: 'session/update',
        parse: (params) => SessionNotification.fromJson(_map(params)),
        handler: (params, _) => notifications.add(params),
      );
      await app.connectWith(createHttpStream(endpoint), (context) async {
        await context
            .request(
              'initialize',
              params: InitializeRequest(
                protocolVersion: acpProtocolVersion,
                clientCapabilities: ClientCapabilities(
                  subagents: const SubagentCapabilities(),
                ),
              ),
            )
            .timeout(timeout);
        final session = await context.buildSession('/interop').start();
        try {
          expect(
            (await session.prompt('announce-subagent').timeout(timeout))
                .stopReason,
            StopReason.endTurn,
          );
          expect(await firstUpdate.timeout(timeout), isTrue);
          expect(received.current.sessionId, session.sessionId);
          final announced = received.current.update as SubagentUpdate;
          expect(announced.sessionId, '${session.sessionId}-child');
          expect(await received.moveNext().timeout(timeout), isTrue);
          expect(received.current.sessionId, announced.sessionId);
          final childUpdate =
              received.current.update as AgentMessageChunkSessionUpdate;
          expect(
            (childUpdate.content as TextContentBlock).text,
            'child-scoped update',
          );
        } finally {
          await session.dispose();
        }
      });
    },
    skip: publishedTypeScriptPeer.skipReason,
  );

  test(
    'Dart client interoperates with official TypeScript 2.12.0 stdio agent',
    () async {
      final process = await Process.start(
        'bun',
        ['run', 'tool/typescript_v15_http_server.ts'],
        environment: {
          ...Platform.environment,
          ...publishedTypeScriptPeer.environment,
          'ACP_INTEROP_TRANSPORT': 'stdio',
        },
      );
      final stderr = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        process.kill();
        await process.exitCode;
      });
      await _runDartClientRound(
        ndJsonStream(process.stdout, process.stdin),
        full: true,
      );
      expect(
        await process.exitCode.timeout(const Duration(seconds: 5)),
        0,
        reason: await stderr,
      );
    },
    skip: publishedTypeScriptPeer.skipReason,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}

void _registerTransportTests(TypeScriptPeer peer) {
  for (final transport in ['http', if (peer.isPublished) 'websocket']) {
    test(
      'Dart client interoperates with TypeScript ${peer.version} $transport server under stress',
      () async {
        final server = await _startTool('tool/typescript_v15_http_server.ts', {
          ...peer.environment,
          'ACP_INTEROP_TRANSPORT': transport,
        });
        addTearDown(server.stop);
        final hasEndpoint = await server.lines.moveNext().timeout(
          const Duration(seconds: 10),
        );
        if (!hasEndpoint) fail('Peer did not start: ${await server.stderr}');
        final ready = _map(jsonDecode(server.lines.current));
        final endpoint = ready['url'] as String;
        expect(await _malformedHttpProbe(endpoint), HttpStatus.badRequest);

        final cookies = MemoryAcpCookieStore();
        const headers = {'X-Interop-Token': 'dart-client'};
        AcpStream createStream() => transport == 'http'
            ? createHttpStream(
                endpoint,
                options: HttpStreamOptions(
                  headers: headers,
                  cookieStore: cookies,
                ),
              )
            : createWebSocketStream(
                ready['websocketUrl'] as String,
                options: const WebSocketStreamOptions(headers: headers),
              );
        final sessionIds = {
          ...await _runDartClientRound(createStream(), full: true),
          ...await _runDartClientRound(createStream(), full: false),
        };

        final metrics = await _httpJson(
          endpoint.replaceFirst('/acp', '/metrics'),
        );
        expect(metrics['initialize'], 2);
        expect(metrics['prompt'], 7);
        expect(metrics['permission'], 4);
        expect(metrics['fileRead'], 4);
        expect(metrics['sessionCancel'], 1);
        expect(metrics['requestCancel'], 1);
        expect(metrics['callbacks'], _expectedCallbacks(sessionIds));
        expect(metrics['authenticated'], greaterThan(0));
        if (transport == 'http') {
          expect(metrics['connectionHeader'], greaterThan(0));
          expect(metrics['sessionHeader'], greaterThan(0));
          expect(metrics['cookie'], greaterThan(0));
        }
      },
      skip: peer.skipReason,
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }

  for (final transport in ['http', 'websocket']) {
    test(
      'TypeScript ${peer.version} client interoperates with Dart $transport server under stress',
      () async {
        final state = _DartStressState();
        final server = await AcpHttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
          agentFactory: (connection) => _DartStressAgent(connection, state),
        );
        addTearDown(server.close);
        final scheme = transport == 'http' ? 'http' : 'ws';
        final endpoint =
            '$scheme://${server.address.address}:${server.port}/acp';
        final clientProcess =
            await _startTool('tool/typescript_v15_transport_client.ts', {
              ...peer.environment,
              'ACP_INTEROP_URL': endpoint,
              'ACP_INTEROP_TRANSPORT': transport,
            });
        addTearDown(clientProcess.stop);

        late final int exitCode;
        try {
          exitCode = await clientProcess.process.exitCode.timeout(
            const Duration(seconds: 45),
          );
        } on TimeoutException {
          clientProcess.process.kill(ProcessSignal.sigterm);
          rethrow;
        }
        final stderr = await clientProcess.stderr;
        expect(exitCode, 0, reason: stderr);
        expect(await clientProcess.lines.moveNext(), isTrue, reason: stderr);
        final summary = _map(jsonDecode(clientProcess.lines.current));
        expect(summary['rounds'], 2);
        expect(summary['prompts'], 4);
        expect(summary['updates'], 8);
        expect(summary['permissions'], 4);
        expect(summary['fileReads'], 4);
        expect(summary['methodNotFoundCode'], -32601);
        expect(summary['resourceNotFoundCode'], -32002);
        expect(summary['sessionCancelStopReason'], 'cancelled');
        expect(summary['requestCancelStopReason'], 'cancelled');
        if (transport == 'http') {
          expect(summary['malformedStatus'], HttpStatus.badRequest);
          expect(summary['observedConnectionHeaders'], greaterThan(0));
          expect(summary['observedSessionHeaders'], greaterThan(0));
          expect(summary['observedCustomHeaders'], greaterThan(0));
        } else {
          expect(summary['malformedWebSocketRecovered'], isTrue);
        }
        expect(state.connections, transport == 'http' ? 2 : 3);
        expect(state.initializes, transport == 'http' ? 2 : 3);
        expect(state.prompts, 7);
        expect(state.sessionCancels, 1);
        expect(state.requestCancels, 1);
        expect(
          state.callbacks,
          _expectedCallbacks(_map(summary['sessionIds'])),
        );
      },
      skip: peer.skipReason,
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }
}

Map<String, Map<String, dynamic>> _expectedCallbacks(
  Map<String, dynamic> sessionIds,
) => {
  for (final scenario in _callbackScenarios.entries)
    scenario.key: {
      'sessionId': sessionIds[scenario.key],
      'permission': scenario.value.permission,
      'content': scenario.value.content,
    },
};
