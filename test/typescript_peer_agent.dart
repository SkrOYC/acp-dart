import 'dart:io';

import 'package:acp_dart/acp_dart.dart';

class _ProtocolAgent extends Agent with AgentV15Handler {
  _ProtocolAgent(this.client);

  final AgentSideConnection client;
  final sessions = <String, SessionInfo>{};
  ClientCapabilities? capabilities;
  bool authenticated = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<InitializeResponse> initialize(InitializeRequest params) async {
    capabilities = params.clientCapabilities;
    return InitializeResponse(
      protocolVersion: acpProtocolVersion,
      authMethods: [AuthMethod(id: 'dart-interop', name: 'Dart fixture')],
      agentCapabilities: AgentCapabilities(
        loadSession: true,
        auth: AgentAuthCapabilities(logout: LogoutCapabilities()),
        sessionCapabilities: SessionCapabilities(
          list: SessionListCapabilities(),
          close: SessionCloseCapabilities(),
          delete: SessionDeleteCapabilities(),
          resume: SessionResumeCapabilities(),
          systemPrompt: SessionSystemPromptCapabilities(),
        ),
      ),
    );
  }

  @override
  Future<AuthenticateResponse> authenticate(AuthenticateRequest params) async {
    if (params.methodId != 'dart-interop') {
      throw RequestError.invalidParams('Unexpected authentication method');
    }
    authenticated = true;
    return AuthenticateResponse(meta: {'authenticated': true});
  }

  void _expectSession(String sessionId) {
    if (!sessions.containsKey(sessionId)) {
      throw RequestError.sessionNotFound(sessionId);
    }
  }

  void _expectSystemPrompt(SystemPrompt? prompt) {
    final blocks = prompt?.content;
    if (prompt?.mode != 'append' ||
        blocks == null ||
        blocks.length != 1 ||
        blocks.single is! TextContentBlock ||
        (blocks.single as TextContentBlock).text != 'Use short answers.') {
      throw RequestError.invalidParams('Unexpected system prompt');
    }
  }

  @override
  Future<NewSessionResponse> newSession(NewSessionRequest params) async {
    if (!authenticated) throw RequestError.authRequired();
    _expectSystemPrompt(params.systemPrompt);
    if (params.mcpServers.isNotEmpty) {
      throw RequestError.invalidParams('Expected no MCP servers');
    }
    const sessionId = 'dart-peer-session';
    sessions[sessionId] = SessionInfo(sessionId: sessionId, cwd: params.cwd);
    return NewSessionResponse(sessionId: sessionId);
  }

  @override
  Future<LoadSessionResponse> loadSession(LoadSessionRequest params) async {
    _expectSystemPrompt(params.systemPrompt);
    return LoadSessionResponse(meta: {'loaded': params.sessionId});
  }

  @override
  Future<ResumeSessionResponse> resumeSession(
    ResumeSessionRequest params,
  ) async {
    _expectSystemPrompt(params.systemPrompt);
    return ResumeSessionResponse(meta: {'resumed': params.sessionId});
  }

  @override
  Future<ListSessionsResponse> listSessions(ListSessionsRequest params) async {
    return ListSessionsResponse(sessions: sessions.values.toList());
  }

  @override
  Future<CloseSessionResponse> closeSession(CloseSessionRequest params) async {
    _expectSession(params.sessionId);
    return CloseSessionResponse();
  }

  @override
  Future<DeleteSessionResponse> deleteSession(
    DeleteSessionRequest params,
  ) async {
    if (sessions.remove(params.sessionId) == null) {
      throw RequestError.sessionNotFound(params.sessionId);
    }
    return DeleteSessionResponse();
  }

  @override
  Future<LogoutResponse> logout(LogoutRequest params) async {
    authenticated = false;
    return const LogoutResponse(meta: {'loggedOut': true});
  }

  @override
  Future<SetSessionModeResponse> setSessionMode(
    SetSessionModeRequest params,
  ) async {
    _expectSession(params.sessionId);
    if (params.modeId != 'review') {
      throw RequestError.invalidParams('Unexpected session mode');
    }
    return SetSessionModeResponse(meta: {'mode': params.modeId});
  }

  @override
  Future<SetSessionConfigOptionResponse> setSessionConfigOption(
    SetSessionConfigOptionRequest params,
  ) async {
    _expectSession(params.sessionId);
    if (params.configId != 'feature' ||
        params.type != 'boolean' ||
        params.value != false) {
      throw RequestError.invalidParams('Unexpected config option');
    }
    return SetSessionConfigOptionResponse(
      configOptions: [
        SessionConfigOption(
          id: params.configId,
          name: 'Feature enabled',
          type: 'boolean',
          currentValue: params.value,
        ),
      ],
    );
  }

  @override
  Future<PromptResponse> prompt(PromptRequest params) async {
    final sessionId = params.sessionId;
    _expectSession(sessionId);
    if (capabilities?.subagents != null) {
      await client.sessionUpdate(
        SessionNotification(
          sessionId: sessionId,
          update: SubagentUpdate(
            sessionId: 'dart-child',
            state: const RunningStateUpdate(),
          ),
        ),
      );
      await client.sessionUpdate(
        SessionNotification(
          sessionId: sessionId,
          update: ToolCallSessionUpdate(
            toolCallId: 'dart-child-tool',
            title: 'Child review',
            content: [SessionToolCallContent(sessionId: 'dart-child')],
          ),
        ),
      );
    }
    if (capabilities?.session?.notices != null) {
      await client.sessionUpdate(
        SessionNotification(
          sessionId: sessionId,
          update: NoticeSessionUpdateV15(
            severity: 'warning',
            title: 'Dart review notice',
            description: 'The review uses a fixture.',
          ),
        ),
      );
    }
    await _exerciseCallbacks(sessionId);
    return PromptResponse(stopReason: StopReason.endTurn);
  }

  Future<void> _exerciseCallbacks(String sessionId) async {
    if (capabilities?.fs?.writeTextFile != true ||
        capabilities?.terminal != true ||
        capabilities?.elicitation?.form == null ||
        capabilities?.elicitation?.url == null) {
      throw RequestError.internalError('Missing client callback capabilities');
    }
    final written = await client.writeTextFile(
      WriteTextFileRequest(
        sessionId: sessionId,
        path: '/interop/dart-virtual.txt',
        content: 'Dart peer content',
      ),
    );
    if (written.meta?['written'] != true) {
      throw RequestError.internalError('Missing file write acknowledgement');
    }

    final terminal = await client.createTerminal(
      CreateTerminalRequest(
        sessionId: sessionId,
        command: 'reverse-fixture-only',
        args: ['review'],
        cwd: '/interop',
        outputByteLimit: 256,
      ),
    );
    if (terminal == null || terminal.terminalId != 'typescript-terminal') {
      throw RequestError.internalError('Unexpected client terminal ID');
    }
    final terminalId = terminal.terminalId;
    try {
      final output = await client.terminalOutput(
        TerminalOutputRequest(sessionId: sessionId, terminalId: terminalId),
      );
      if (output?.output != 'TypeScript terminal fixture' ||
          output?.truncated != true) {
        throw RequestError.internalError('Unexpected client terminal output');
      }
      await client.killTerminal(
        KillTerminalCommandRequest(
          sessionId: sessionId,
          terminalId: terminalId,
        ),
      );
      final exit = await client.waitForTerminalExit(
        WaitForTerminalExitRequest(
          sessionId: sessionId,
          terminalId: terminalId,
        ),
      );
      if (exit?.signal != 'SIGKILL') {
        throw RequestError.internalError('Unexpected terminal exit signal');
      }
    } finally {
      await client.releaseTerminal(
        ReleaseTerminalRequest(sessionId: sessionId, terminalId: terminalId),
      );
    }

    final form = await client.createElicitation(
      CreateElicitationRequest(
        mode: 'form',
        sessionId: sessionId,
        message: 'Enter a review label',
        requestedSchema: ElicitationSchema(
          type: 'object',
          properties: {
            'label': {'type': 'string'},
          },
        ),
      ),
    );
    if (form.action != 'accept' ||
        form.content?['label'] != 'from-typescript') {
      throw RequestError.internalError('Unexpected form elicitation response');
    }

    const elicitationId = 'dart-url-fixture';
    final url = await client.createElicitation(
      CreateElicitationRequest(
        mode: 'url',
        sessionId: sessionId,
        elicitationId: elicitationId,
        url: 'https://example.invalid/review',
        message: 'Confirm the review URL',
      ),
    );
    if (url.action != 'accept') {
      throw RequestError.internalError('Unexpected URL elicitation response');
    }
    await client.completeElicitation(
      const CompleteElicitationNotification(elicitationId: elicitationId),
    );
  }
}

void main() {
  AgentSideConnection(_ProtocolAgent.new, ndJsonStream(stdin, stdout));
}
