import 'dart:io';

import 'package:acp_dart/acp_dart.dart';

class _ProtocolAgent extends Agent with AgentV15Handler {
  _ProtocolAgent(this.client);

  final AgentSideConnection client;
  final sessions = <String, SessionInfo>{};
  bool sendSubagents = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<InitializeResponse> initialize(InitializeRequest params) async {
    sendSubagents = params.clientCapabilities?.subagents != null;
    return InitializeResponse(
      protocolVersion: acpProtocolVersion,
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
    if (!sessions.containsKey(params.sessionId)) {
      throw RequestError.sessionNotFound(params.sessionId);
    }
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
    return const LogoutResponse(meta: {'loggedOut': true});
  }

  @override
  Future<PromptResponse> prompt(PromptRequest params) async {
    if (sendSubagents) {
      await client.sessionUpdate(
        SessionNotification(
          sessionId: params.sessionId,
          update: SubagentUpdate(
            sessionId: 'dart-child',
            state: const RunningStateUpdate(),
          ),
        ),
      );
      await client.sessionUpdate(
        SessionNotification(
          sessionId: params.sessionId,
          update: ToolCallSessionUpdate(
            toolCallId: 'dart-child-tool',
            title: 'Child review',
            content: [SessionToolCallContent(sessionId: 'dart-child')],
          ),
        ),
      );
    }
    return PromptResponse(stopReason: StopReason.endTurn);
  }
}

void main() {
  AgentSideConnection(_ProtocolAgent.new, ndJsonStream(stdin, stdout));
}
