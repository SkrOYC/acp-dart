import 'dart:io';
import 'dart:async';
import 'dart:math';

import 'package:acp_dart/acp_dart.dart';

/// Tracks the state of an agent session including any pending operations
class AgentSession {
  /// Controller for aborting pending operations
  Completer<void>? pendingPrompt;

  AgentSession({this.pendingPrompt});
}

/// Example agent implementation demonstrating ACP protocol usage
class ExampleAgent extends Agent {
  final AgentSideConnection _connection;
  final Map<String, AgentSession> _sessions = {};

  ExampleAgent(this._connection);

  @override
  Future<InitializeResponse> initialize(InitializeRequest params) async {
    return InitializeResponse(
      protocolVersion: acpProtocolVersion,
      agentCapabilities: AgentCapabilities(loadSession: false),
      authMethods: const [],
    );
  }

  @override
  Future<NewSessionResponse> newSession(NewSessionRequest params) async {
    final sessionId = _generateRandomSessionId();

    _sessions[sessionId] = AgentSession();

    return NewSessionResponse(
      sessionId: sessionId,
      modes: SessionModeState(
        availableModes: [SessionMode(id: 'default', name: 'Default')],
        currentModeId: 'default',
      ),
    );
  }

  /// Generates a random session ID
  String _generateRandomSessionId() {
    const chars =
        'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final random = Random();
    final buffer = StringBuffer();

    for (int i = 0; i < 16; i++) {
      buffer.write(chars[random.nextInt(chars.length)]);
    }

    return buffer.toString();
  }

  @override
  Future<LoadSessionResponse>? loadSession(LoadSessionRequest params) async {
    // Not implemented in this example
    throw RequestError.methodNotFound('session/load');
  }

  @override
  Future<SetSessionModeResponse?>? setSessionMode(
    SetSessionModeRequest params,
  ) async {
    // Not implemented in this example
    return SetSessionModeResponse();
  }

  @override
  Future<SetSessionConfigOptionResponse>? setSessionConfigOption(
    SetSessionConfigOptionRequest params,
  ) {
    // Not implemented in this example
    return null;
  }

  @override
  Future<AuthenticateResponse?>? authenticate(
    AuthenticateRequest params,
  ) async {
    // No authentication needed - return empty response
    return AuthenticateResponse();
  }

  @override
  Future<SetSessionModelResponse?>? setSessionModel(
    SetSessionModelRequest params,
  ) async {
    // Not implemented in this example
    return SetSessionModelResponse();
  }

  @override
  Future<PromptResponse> prompt(PromptRequest params) async {
    final session = _sessions[params.sessionId];

    if (session == null) {
      throw RequestError.sessionNotFound(params.sessionId);
    }

    // Cancel any existing pending prompt
    if (session.pendingPrompt != null && !session.pendingPrompt!.isCompleted) {
      session.pendingPrompt!.complete();
    }

    // Create a new completer for this prompt
    final completer = Completer<void>();
    session.pendingPrompt = completer;

    try {
      if (await _simulateTurn(params.sessionId, completer.future)) {
        return PromptResponse(stopReason: StopReason.cancelled);
      }
    } catch (err) {
      if (completer.isCompleted) {
        return PromptResponse(stopReason: StopReason.cancelled);
      }
      rethrow;
    } finally {
      if (identical(session.pendingPrompt, completer)) {
        session.pendingPrompt = null;
      }
    }

    return PromptResponse(stopReason: StopReason.endTurn);
  }

  /// Simulates an agent turn with text chunks and tool calls
  Future<bool> _simulateTurn(String sessionId, Future<void> abortFuture) async {
    // Send initial text chunk
    await _connection.sessionUpdate(
      SessionNotification(
        sessionId: sessionId,
        update: AgentMessageChunkSessionUpdate(
          content: TextContentBlock(
            text:
                "I'll help you with that. Let me start by reading some files to understand the current situation.",
          ),
        ),
      ),
    );

    await _simulateModelInteraction(abortFuture);

    // Send a tool call that doesn't need permission
    await _connection.sessionUpdate(
      SessionNotification(
        sessionId: sessionId,
        update: ToolCallSessionUpdate(
          toolCallId: "call_1",
          title: "Reading project files",
          kind: ToolKind.read,
          status: ToolCallStatus.pending,
          locations: [ToolCallLocation(path: "/project/README.md")],
          rawInput: {"path": "/project/README.md"},
        ),
      ),
    );

    await _simulateModelInteraction(abortFuture);

    // Update tool call to completed
    await _connection.sessionUpdate(
      SessionNotification(
        sessionId: sessionId,
        update: ToolCallUpdateSessionUpdate(
          toolCallId: "call_1",
          status: ToolCallStatus.completed,
          content: [
            ContentToolCallContent(
              content: TextContentBlock(
                text: "# My Project\nThis is a sample project...",
              ),
            ),
          ],
          rawOutput: {"content": "# My Project\n\nThis is a sample project..."},
        ),
      ),
    );

    await _simulateModelInteraction(abortFuture);

    // Send more text
    await _connection.sessionUpdate(
      SessionNotification(
        sessionId: sessionId,
        update: AgentMessageChunkSessionUpdate(
          content: TextContentBlock(
            text:
                " Now I understand the project structure. I need to make some changes to improve it.",
          ),
        ),
      ),
    );

    await _simulateModelInteraction(abortFuture);

    // Send a tool call that DOES need permission
    await _connection.sessionUpdate(
      SessionNotification(
        sessionId: sessionId,
        update: ToolCallSessionUpdate(
          toolCallId: "call_2",
          title: "Modifying critical configuration file",
          kind: ToolKind.edit,
          status: ToolCallStatus.pending,
          locations: [ToolCallLocation(path: "/project/config.json")],
          rawInput: {
            "path": "/project/config.json",
            "content": '{"database": {"host": "new-host"}}',
          },
        ),
      ),
    );

    // Request permission for the sensitive operation
    final permissionResponse = await _connection.requestPermission(
      RequestPermissionRequest(
        sessionId: sessionId,
        options: [
          PermissionOption(
            optionId: "allow",
            name: "Allow this change",
            kind: PermissionOptionKind.allowOnce,
          ),
          PermissionOption(
            optionId: "reject",
            name: "Skip this change",
            kind: PermissionOptionKind.rejectOnce,
          ),
        ],
        toolCall: ToolCallUpdate(
          toolCallId: "call_2",
          title: "Modifying critical configuration file",
          kind: ToolKind.edit,
          status: ToolCallStatus.pending,
          locations: [ToolCallLocation(path: "/home/user/project/config.json")],
          rawInput: {
            "path": "/home/user/project/config.json",
            "content": '{"database": {"host": "new-host"}}',
          },
        ),
      ),
    );

    final outcome = permissionResponse.outcome;

    switch (outcome) {
      case SelectedOutcome(optionId: final optionId) when optionId == "allow":
        await _connection.sessionUpdate(
          SessionNotification(
            sessionId: sessionId,
            update: ToolCallUpdateSessionUpdate(
              toolCallId: "call_2",
              status: ToolCallStatus.completed,
              rawOutput: {"success": true, "message": "Configuration updated"},
            ),
          ),
        );

        await _simulateModelInteraction(abortFuture);

        await _connection.sessionUpdate(
          SessionNotification(
            sessionId: sessionId,
            update: AgentMessageChunkSessionUpdate(
              content: TextContentBlock(
                text:
                    " Perfect! I've successfully updated the configuration. The changes have been applied.",
              ),
            ),
          ),
        );
        break;
      case SelectedOutcome(optionId: final optionId) when optionId == "reject":
        await _simulateModelInteraction(abortFuture);

        await _connection.sessionUpdate(
          SessionNotification(
            sessionId: sessionId,
            update: AgentMessageChunkSessionUpdate(
              content: TextContentBlock(
                text:
                    " I understand you prefer not to make that change. I'll skip the configuration update.",
              ),
            ),
          ),
        );
        break;
      case CancelledOutcome():
        await _connection.sessionUpdate(
          SessionNotification(
            sessionId: sessionId,
            update: AgentMessageChunkSessionUpdate(
              content: TextContentBlock(
                text:
                    "The permission request was cancelled, so I will leave the configuration unchanged.",
              ),
            ),
          ),
        );
        return true;
      default:
        throw Exception('Unexpected permission outcome $outcome');
    }
    return false;
  }

  /// Simulates model interaction with a delay
  Future<void> _simulateModelInteraction(Future<void> abortFuture) async {
    final cancelled = await Future.any<bool>([
      abortFuture.then((_) => true),
      Future.delayed(const Duration(seconds: 1), () => false),
    ]);
    if (cancelled) {
      throw RequestError.requestCancelled();
    }
  }

  @override
  Future<void> cancel(CancelNotification params) async {
    final session = _sessions[params.sessionId];
    if (session != null &&
        session.pendingPrompt != null &&
        !session.pendingPrompt!.isCompleted) {
      session.pendingPrompt!.complete();
    }
  }

  @override
  Future<Map<String, dynamic>>? extMethod(
    String method,
    Map<String, dynamic> params,
  ) async {
    // Not implemented in this example
    throw RequestError.methodNotFound(method);
  }

  @override
  Future<void>? extNotification(
    String method,
    Map<String, dynamic> params,
  ) async {
    // Not implemented in this example
  }
}

void main() {
  // Create the ACP stream using stdin/stdout
  final stream = ndJsonStream(stdin, stdout);

  // Create the agent connection
  final connection = AgentSideConnection((conn) => ExampleAgent(conn), stream);

  // Keep the program running
  connection;
}
