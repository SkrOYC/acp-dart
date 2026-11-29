import 'dart:convert';
import 'dart:io';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

import 'typescript_peer_configuration.dart';

class _ProtocolClient extends Client with ClientV15Handler {
  final List<SessionUpdate> updates = [];
  final List<String> terminalCalls = [];
  final List<String> elicitations = [];
  final List<String> completedElicitations = [];
  final Map<String, String> writes = {};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<void> sessionUpdate(SessionNotification params) async {
    expect(params.sessionId, 'interop-session');
    updates.add(params.update);
  }

  @override
  Future<WriteTextFileResponse> writeTextFile(
    WriteTextFileRequest params,
  ) async {
    writes[params.path] = params.content;
    return WriteTextFileResponse();
  }

  @override
  Future<CreateTerminalResponse> createTerminal(
    CreateTerminalRequest params,
  ) async {
    expect(params.command, 'fixture-only');
    terminalCalls.add('create');
    return CreateTerminalResponse(terminalId: 'terminal-1');
  }

  @override
  Future<TerminalOutputResponse> terminalOutput(
    TerminalOutputRequest params,
  ) async {
    expect(params.terminalId, 'terminal-1');
    terminalCalls.add('output');
    return TerminalOutputResponse(output: 'terminal fixture', truncated: false);
  }

  @override
  Future<KillTerminalCommandResponse> killTerminal(
    KillTerminalCommandRequest params,
  ) async {
    expect(params.terminalId, 'terminal-1');
    terminalCalls.add('kill');
    return KillTerminalCommandResponse();
  }

  @override
  Future<WaitForTerminalExitResponse> waitForTerminalExit(
    WaitForTerminalExitRequest params,
  ) async {
    expect(params.terminalId, 'terminal-1');
    terminalCalls.add('wait');
    return WaitForTerminalExitResponse(signal: 'SIGTERM');
  }

  @override
  Future<ReleaseTerminalResponse> releaseTerminal(
    ReleaseTerminalRequest params,
  ) async {
    expect(params.terminalId, 'terminal-1');
    terminalCalls.add('release');
    return ReleaseTerminalResponse();
  }

  @override
  Future<CreateElicitationResponse> createElicitation(
    CreateElicitationRequest params,
  ) async {
    expect(params.sessionId, 'interop-session');
    elicitations.add(params.mode);
    if (params.mode == 'form') {
      expect(params.requestedSchema?.properties['label'], {'type': 'string'});
      return CreateElicitationResponse.accept(content: {'label': 'interop'});
    }
    expect(params.elicitationId, 'url-fixture');
    expect(params.url, 'https://example.invalid/interop');
    return CreateElicitationResponse.accept();
  }

  @override
  Future<void> completeElicitation(
    CompleteElicitationNotification params,
  ) async {
    completedElicitations.add(params.elicitationId);
  }
}

void main() {
  test(
    'Dart exposes all published TypeScript 2.12.0 stable v1 method names',
    () async {
      final result = await Process.run('bun', [
        'run',
        'tool/typescript_peer/protocol_inventory.ts',
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final inventory =
          jsonDecode(result.stdout as String) as Map<String, Object?>;
      expect(
        inventory['protocolVersion'],
        allOf(isA<int>(), equals(acpProtocolVersion)),
      );
      _expectMethods(inventory, 'agent', agentMethods.values, 13);
      _expectMethods(inventory, 'client', clientMethods.values, 11);
      _expectMethods(inventory, 'protocol', protocolMethods.values, 1);
    },
    skip: publishedTypeScriptPeer.skipReason,
  );

  test(
    'TypeScript 2.12.0 drives a Dart agent and verifies its callbacks',
    () async {
      final process = await Process.start('bun', [
        'run',
        'tool/typescript_peer/protocol_client.ts',
      ]);
      final stdout = process.stdout.transform(utf8.decoder).join();
      final stderr = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        process.kill();
        await process.exitCode;
      });
      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 25),
      );
      expect(exitCode, 0, reason: '${await stderr}${await stdout}');
    },
    skip: publishedTypeScriptPeer.skipReason,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'Dart and TypeScript 2.12.0 exchange stable lifecycle and capability payloads',
    () async {
      final process = await Process.start('bun', [
        'run',
        'tool/typescript_peer/protocol_agent.ts',
      ]);
      final stderr = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        process.kill();
        await process.exitCode;
      });
      final stream = ndJsonStream(process.stdout, process.stdin);
      final client = _ProtocolClient();
      final agent = ClientSideConnection((_) => client, stream);
      final initialized = await agent.initialize(
        InitializeRequest(
          protocolVersion: acpProtocolVersion,
          clientCapabilities: ClientCapabilities(
            fs: FileSystemCapability(writeTextFile: true),
            terminal: true,
            elicitation: ElicitationCapabilities(
              form: ElicitationFormCapabilities(),
              url: ElicitationUrlCapabilities(),
            ),
            subagents: const SubagentCapabilities(),
            plan: PlanCapabilities(),
            session: ClientSessionCapabilities(notices: NoticeCapabilities()),
          ),
        ),
      );
      expect(initialized.authMethods.single.id, 'interop');
      expect(
        initialized.agentCapabilities?.sessionCapabilities?.systemPrompt,
        isNotNull,
      );
      expect(
        (await agent.authenticate(
          AuthenticateRequest(methodId: 'interop'),
        ))?.meta,
        {'authenticated': true},
      );

      final systemPrompt = SystemPrompt(
        mode: 'append',
        content: [TextContentBlock(text: 'Use short answers.')],
      );
      final started = await agent.newSession(
        NewSessionRequest(
          cwd: '/interop',
          mcpServers: [],
          systemPrompt: systemPrompt,
        ),
      );
      final sessionId = started.sessionId;
      expect(sessionId, 'interop-session');
      final listing = await agent.listSessions(ListSessionsRequest());
      expect(listing.sessions.single.sessionId, sessionId);
      expect(listing.sessions.single.cwd, '/interop');

      final loaded = await agent.loadSession(
        LoadSessionRequest(
          cwd: '/interop',
          mcpServers: [],
          sessionId: sessionId,
          systemPrompt: systemPrompt,
        ),
      );
      expect(loaded?.meta, {'loaded': sessionId});
      final resumed = await agent.resumeSession(
        ResumeSessionRequest(
          cwd: '/interop',
          mcpServers: [],
          sessionId: sessionId,
          systemPrompt: systemPrompt,
        ),
      );
      expect(resumed.meta, {'resumed': sessionId});
      final mode = await agent.setSessionMode(
        SetSessionModeRequest(sessionId: sessionId, modeId: 'review'),
      );
      expect(mode?.meta, {'mode': 'review'});
      final config = await agent.setSessionConfigOption(
        SetSessionConfigOptionRequest(
          sessionId: sessionId,
          configId: 'feature',
          type: 'boolean',
          value: true,
        ),
      );
      expect(config.configOptions.single.currentValue, isTrue);

      final result = await agent.prompt(
        PromptRequest(
          sessionId: sessionId,
          prompt: [TextContentBlock(text: 'Run the protocol fixture.')],
        ),
      );
      expect(result.stopReason, StopReason.endTurn);
      expect(client.writes, {'/interop/virtual.txt': 'peer content'});
      expect(client.terminalCalls, [
        'create',
        'output',
        'kill',
        'wait',
        'release',
      ]);
      expect(client.elicitations, ['form', 'url']);
      expect(client.completedElicitations, ['url-fixture']);
      expect(client.updates, [
        isA<SubagentUpdate>()
            .having(
              (update) => update.sessionId,
              'child session',
              'child-session',
            )
            .having(
              (update) => update.state,
              'child state',
              isA<RunningStateUpdate>(),
            ),
        isA<ToolCallSessionUpdate>().having(
          (update) => update.content?.single,
          'tool content',
          isA<SessionToolCallContent>().having(
            (content) => content.sessionId,
            'referenced session',
            'child-session',
          ),
        ),
        isA<SessionMessage>().having(
          (update) => update.messageId,
          'message ID',
          'message-1',
        ),
        isA<SessionMessageChunk>().having(
          (update) => update.messageId,
          'message ID',
          'message-1',
        ),
        isA<PlanUpdateSessionUpdateV15>().having(
          (update) => update.update.plan,
          'markdown plan',
          isA<V15PlanMarkdown>().having(
            (plan) => plan.path,
            'file path',
            '/interop/plan.md',
          ),
        ),
        isA<PlanRemovedSessionUpdateV15>(),
        isA<NoticeSessionUpdateV15>()
            .having((update) => update.severity, 'severity', 'info')
            .having(
              (update) => update.title,
              'title',
              'TypeScript review notice',
            )
            .having(
              (update) => update.description,
              'description',
              'The peer sent a notice.',
            ),
      ]);

      final closed = await agent.closeSession(
        CloseSessionRequest(sessionId: sessionId),
      );
      expect(closed.meta, {'closed': sessionId});
      final deleted = await agent.deleteSession(
        DeleteSessionRequest(sessionId: sessionId),
      );
      expect(deleted.meta, {'deleted': sessionId});
      expect(
        (await agent.listSessions(ListSessionsRequest())).sessions,
        isEmpty,
      );
      final logout = await agent.logout(const LogoutRequest());
      expect(logout.meta, {'authenticated': false});

      await stream.writable.close();
      expect(
        await process.exitCode.timeout(const Duration(seconds: 5)),
        0,
        reason: await stderr,
      );
    },
    skip: publishedTypeScriptPeer.skipReason,
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

void _expectMethods(
  Map<String, Object?> inventory,
  String group,
  Iterable<String> dartMethods,
  int count,
) {
  final published = inventory[group];
  final reason = 'TypeScript 2.12.0 stable v1 $group methods';
  expect(published, isA<List<Object?>>(), reason: reason);
  final methods = published as List<Object?>;
  expect(methods, everyElement(isA<String>()), reason: reason);
  expect(methods, hasLength(count), reason: reason);
  expect(methods.toSet(), hasLength(count), reason: reason);
  expect(dartMethods, containsAll(methods), reason: reason);
}
