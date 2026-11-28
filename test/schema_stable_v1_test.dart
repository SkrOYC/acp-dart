import 'dart:convert';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

Map<String, dynamic> _wire(Map<String, dynamic> json) =>
    jsonDecode(jsonEncode(json)) as Map<String, dynamic>;

void main() {
  // Wire shapes from the stable v1 schema in TypeScript SDK v2.12.0.
  test('initialization preserves system prompt and subagent capabilities', () {
    final override = {
      '_meta': {'fixture': 'system-prompt'},
    };
    final agentJson = {
      'sessionCapabilities': {
        'systemPrompt': {
          'mode': {'override': override},
        },
      },
    };
    final agent = AgentCapabilities.fromJson(agentJson);
    expect(
      agent.sessionCapabilities?.systemPrompt?.mode?.override?.meta,
      override['_meta'],
    );
    expect(
      _wire(agent.toJson())['sessionCapabilities'],
      agentJson['sessionCapabilities'],
    );
    expect(
      AgentCapabilities.fromJson({
        'sessionCapabilities': {'systemPrompt': true},
      }).sessionCapabilities?.systemPrompt,
      isNull,
    );

    final clientJson = {
      'subagents': {
        '_meta': {'fixture': 'subagents'},
      },
    };
    final client = ClientCapabilities.fromJson(clientJson);
    expect(client.subagents?.meta, {'fixture': 'subagents'});
    expect(_wire(client.toJson())['subagents'], clientJson['subagents']);
    expect(ClientCapabilities.fromJson({'subagents': false}).subagents, isNull);
  });

  const systemPromptWire = {
    'mode': 'future-mode',
    'content': [
      {
        'type': 'text',
        'text': 'Stay on the assigned task',
        'annotations': null,
      },
    ],
    '_meta': {'fixture': 'system-prompt'},
  };
  for (final (method, fixture, decode, encode) in [
    (
      'session/new',
      {'cwd': '/workspace', 'mcpServers': [], 'systemPrompt': systemPromptWire},
      (Map<String, dynamic> json) =>
          NewSessionRequest.fromJson(json).systemPrompt,
      (SystemPrompt prompt) => NewSessionRequest(
        cwd: '/workspace',
        mcpServers: [],
        systemPrompt: prompt,
      ).toJson(),
    ),
    (
      'session/load',
      {
        'cwd': '/workspace',
        'mcpServers': [],
        'sessionId': 'stored',
        'systemPrompt': systemPromptWire,
      },
      (Map<String, dynamic> json) =>
          LoadSessionRequest.fromJson(json).systemPrompt,
      (SystemPrompt prompt) => LoadSessionRequest(
        cwd: '/workspace',
        mcpServers: [],
        sessionId: 'stored',
        systemPrompt: prompt,
      ).toJson(),
    ),
    (
      'session/resume',
      {
        'cwd': '/workspace',
        'sessionId': 'stored',
        'systemPrompt': systemPromptWire,
      },
      (Map<String, dynamic> json) =>
          ResumeSessionRequest.fromJson(json).systemPrompt,
      (SystemPrompt prompt) => ResumeSessionRequest(
        cwd: '/workspace',
        sessionId: 'stored',
        systemPrompt: prompt,
      ).toJson(),
    ),
  ]) {
    test('$method decodes and encodes client system prompt wire data', () {
      final decoded = decode(fixture);
      expect(decoded?.mode, 'future-mode');
      expect(decoded?.meta, {'fixture': 'system-prompt'});
      expect(
        decoded?.content.single,
        isA<TextContentBlock>().having(
          (block) => block.text,
          'text',
          'Stay on the assigned task',
        ),
      );

      final prompt = SystemPrompt(
        mode: 'future-mode',
        content: [TextContentBlock(text: 'Stay on the assigned task')],
        meta: {'fixture': 'system-prompt'},
      );
      expect(_wire(encode(prompt)), fixture);
    });
  }

  test('child association updates distinguish clears from omitted fields', () {
    final update = {
      'sessionUpdate': 'subagent_update',
      'sessionId': 'child',
      'title': null,
      'capabilities': {'cancel': <String, dynamic>{}},
      'cwd': '/workspace/child',
      'additionalDirectories': <String>[],
      'state': {
        'state': 'idle',
        'stopReason': 'error',
        'error': {
          'code': -32603,
          'message': 'Child work failed',
          'data': {'retry': true},
        },
      },
    };
    final json = {'sessionId': 'parent', 'update': update};
    final notification = SessionNotification.fromJson(json);
    final child = notification.update as SubagentUpdate;

    expect(notification.sessionId, 'parent');
    expect(child.sessionId, 'child');
    expect(child.clearedFields, {'title'});
    expect(child.capabilities?.cancel, isA<SessionCancelCapabilities>());
    final state = child.state as IdleStateUpdate;
    expect(state.error?.code, -32603);
    expect(state.error?.data, {'retry': true});
    expect(notification.toJson(), json);
    expect(
      SubagentUpdate(
        sessionId: 'child',
        clearedFields: {'capabilities', '_meta'},
      ).toJson(),
      {'sessionId': 'child', 'capabilities': null, '_meta': null},
    );
  });

  test('child work states preserve custom states and stop reasons', () {
    expect(
      StateUpdate.fromJson({'state': 'running'}),
      isA<RunningStateUpdate>(),
    );
    expect(
      StateUpdate.fromJson({'state': 'requires_action'}),
      isA<RequiresActionStateUpdate>(),
    );
    expect(
      StateUpdate.fromJson({'state': 'unknown'}),
      isA<UnknownStateUpdate>(),
    );

    final future = {
      'state': 'future-state',
      'stateDetails': {'value': 1},
    };
    final custom = StateUpdate.fromJson(future);
    expect(custom, isA<CustomStateUpdate>());
    expect(custom.toJson(), future);

    final idle = {
      'state': 'idle',
      'stopReason': 'future-reason',
      'details': ['a', 'b'],
    };
    expect(StateUpdate.fromJson(idle).toJson(), idle);
  });

  test('inter-session message upserts and chunks round-trip', () {
    final text = {
      'type': 'text',
      'text': 'I finished the task',
      'annotations': null,
    };
    final message = {
      'sessionId': 'parent',
      'update': {
        'sessionUpdate': 'session_message',
        'messageId': 'message',
        'senderSessionId': 'child',
        'recipientSessionId': 'parent',
        'senderMessageId': null,
        'recipientMessageId': 'reply',
        'content': [text],
      },
    };
    final messageNotification = SessionNotification.fromJson(message);
    final upsert = messageNotification.update as SessionMessage;
    expect(upsert.content?.single, isA<TextContentBlock>());
    expect(upsert.clearedFields, {'senderMessageId'});
    expect(messageNotification.toJson(), message);

    final chunk = {
      'sessionId': 'parent',
      'update': {
        'sessionUpdate': 'session_message_chunk',
        'messageId': 'message',
        'content': text,
      },
    };
    final chunkNotification = SessionNotification.fromJson(chunk);
    final decodedChunk = chunkNotification.update as SessionMessageChunk;
    expect(decodedChunk.messageId, 'message');
    expect(decodedChunk.content, isA<TextContentBlock>());
    expect(chunkNotification.toJson(), chunk);

    final lenient = SessionMessage.fromJson({
      'messageId': 'message',
      'content': [
        {'type': 'text'},
        {'type': 'invalid'},
        text,
      ],
    });
    expect(lenient.content?.single, isA<TextContentBlock>());
  });

  test('tool-call content carries a typed session reference', () {
    final content = {
      'type': 'session',
      'sessionId': 'child',
      '_meta': {'fixture': 'session-reference'},
    };
    final notification = SessionNotification.fromJson({
      'sessionId': 'parent',
      'update': {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'tool',
        'title': 'Report progress',
        'content': [content],
      },
    });
    final tool = notification.update as ToolCallSessionUpdate;
    final reference = tool.content?.single as SessionToolCallContent;
    expect(reference.sessionId, 'child');
    expect(reference.toJson(), content);
    expect((notification.toJson()['update'] as Map)['content'], [content]);
  });

  test('Markdown plan updates carry the stable optional path', () {
    final json = {
      'sessionId': 'parent',
      'update': {
        'sessionUpdate': 'plan_update',
        'plan': {
          'type': 'markdown',
          'planId': 'plan',
          'content': '# Task plan',
          'path': '/workspace/plan.md',
        },
      },
    };
    final notification = SessionNotification.fromJson(json);
    final update = notification.update as PlanUpdateSessionUpdateV15;
    final plan = update.update.plan as V15PlanMarkdown;
    expect(plan.path, '/workspace/plan.md');
    expect(notification.toJson(), json);
  });

  test(
    'session request lists normalize explicit null and preserve omission',
    () {
      final mandatory = {'cwd': '/workspace', 'mcpServers': null};
      final optional = {
        ...mandatory,
        'sessionId': 'existing',
        'additionalDirectories': null,
      };
      expect(NewSessionRequest.fromJson(mandatory).mcpServers, isEmpty);
      expect(LoadSessionRequest.fromJson(optional).mcpServers, isEmpty);
      expect(ResumeSessionRequest.fromJson(optional).mcpServers, isEmpty);
      expect(
        ResumeSessionRequest.fromJson(optional).additionalDirectories,
        isEmpty,
      );
      final omitted = ResumeSessionRequest.fromJson({
        'cwd': '/workspace',
        'sessionId': 'existing',
      });
      expect(omitted.additionalDirectories, isNull);
      expect(omitted.toJson(), isNot(contains('mcpServers')));
      expect(
        () => NewSessionRequest.fromJson({'cwd': '/workspace'}),
        throwsFormatException,
      );
    },
  );

  test('terminal and MCP arguments normalize explicit null', () {
    final terminal = CreateTerminalRequest.fromJson({
      'sessionId': 'session',
      'command': 'example',
      'args': null,
      'env': null,
    });
    expect(terminal.args, isEmpty);
    expect(terminal.env, isEmpty);
    expect(
      () => CreateTerminalRequest.fromJson({
        'sessionId': 'session',
        'command': 'example',
        'outputByteLimit': 1.5,
      }),
      throwsArgumentError,
    );

    final auth = AuthMethod.fromJson({
      'id': 'login',
      'name': 'Log in',
      'type': 'terminal',
      'args': null,
      'env': null,
    });
    expect(auth.args, isEmpty);
    expect(auth.env, isEmpty);

    final http =
        McpServerBase.fromJson({
              'type': 'http',
              'name': 'example',
              'url': 'https://example.test/mcp',
              'headers': null,
            })
            as HttpMcpServer;
    final stdio =
        McpServerBase.fromJson({
              'type': 'stdio',
              'name': 'example',
              'command': 'example',
              'args': null,
              'env': null,
            })
            as StdioMcpServer;
    expect(http.headers, isEmpty);
    expect(stdio.args, isEmpty);
    expect(stdio.env, isEmpty);
    expect(
      () => McpServerBase.fromJson({
        ...stdio.toJson(),
        'type': 'future-transport',
      }),
      throwsArgumentError,
    );
  });

  test('unrecognized string config tags use the select value shape', () {
    final option = SetSessionConfigOptionRequest.fromJson({
      'sessionId': 'session',
      'configId': 'model',
      'type': 'future-type',
      'value': 'selected-model',
    });
    expect(option.value, 'selected-model');
    expect(option.toJson(), isNot(contains('type')));
  });
}
