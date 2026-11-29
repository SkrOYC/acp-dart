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

  test('initialization advertises notices under session capabilities', () {
    final request = InitializeRequest.fromJson({
      'protocolVersion': 1,
      'clientCapabilities': {
        'session': {'notices': <String, dynamic>{}, '_meta': false},
      },
    });
    expect(
      request.clientCapabilities?.session?.notices,
      isA<NoticeCapabilities>(),
    );
    expect(_wire(request.toJson())['clientCapabilities'], {
      'fs': {'readTextFile': false, 'writeTextFile': false},
      'terminal': false,
      'session': {'notices': <String, dynamic>{}},
      'auth': {'terminal': false},
    });

    final legacyWire = ClientCapabilities.fromJson({'notices': {}});
    expect(legacyWire.session, isNull);
    expect(legacyWire.toJson(), isNot(contains('notices')));
    for (final value in [null, true, 'bad', []]) {
      final capabilities = ClientSessionCapabilities.fromJson({
        'notices': value,
      });
      expect(capabilities.notices, isNull);
    }

    const marker = {'extension': 42, '_meta': 'opaque marker value'};
    final extended = ClientSessionCapabilities.fromJson({'notices': marker});
    expect(_wire(extended.toJson())['notices'], marker);
  });

  test(
    'initialize defaults malformed metadata without dropping client info',
    () {
      const clientInfo = {
        'name': 'test-client',
        'version': '1.0',
        'title': 'Test',
      };
      const metadata = {'_meta': 'opaque extension value'};
      final nested = InitializeRequest.fromJson({
        'protocolVersion': 1,
        'clientInfo': {...clientInfo, '_meta': []},
        '_meta': metadata,
      });
      expect(_wire(nested.toJson())['clientInfo'], clientInfo);
      expect(nested.meta, metadata);

      final outer = InitializeRequest.fromJson({
        'protocolVersion': 1,
        'clientInfo': {...clientInfo, '_meta': metadata},
        '_meta': false,
      });
      expect(outer.toJson(), isNot(contains('_meta')));
      expect(_wire(outer.toJson())['clientInfo'], {
        ...clientInfo,
        '_meta': metadata,
      });
    },
  );

  test('initialize ignores malformed optional implementation objects', () {
    const malformedObjects = <Map<String, dynamic>>[
      {},
      {'name': 'peer'},
      {'version': '1.0'},
      {'name': 'peer', 'version': 1},
      {'name': false, 'version': '1.0'},
    ];
    for (final value in [false, [], ...malformedObjects]) {
      final request = InitializeRequest.fromJson({
        'protocolVersion': 1,
        'clientInfo': value,
      });
      expect(request.protocolVersion, 1);
      expect(request.toJson(), isNot(contains('clientInfo')));

      final response = InitializeResponse.fromJson({
        'protocolVersion': 1,
        'agentInfo': value,
      });
      expect(response.protocolVersion, 1);
      expect(response.toJson(), isNot(contains('agentInfo')));
    }

    for (final value in malformedObjects) {
      expect(() => Implementation.fromJson(value), throwsA(isA<TypeError>()));
    }
  });

  test('initialize retains peer names and versions with malformed titles', () {
    const implementation = {'name': 'peer', 'version': '1.0'};
    const metadata = {'source': 'peer'};
    final request = InitializeRequest.fromJson({
      'protocolVersion': 1,
      'clientInfo': {...implementation, 'title': false, '_meta': metadata},
    });
    expect(_wire(request.toJson())['clientInfo'], {
      ...implementation,
      '_meta': metadata,
    });

    final response = InitializeResponse.fromJson({
      'protocolVersion': 1,
      'agentInfo': {...implementation, 'title': []},
      '_meta': false,
    });
    expect(_wire(response.toJson())['agentInfo'], implementation);
    expect(response.toJson(), isNot(contains('_meta')));

    final titledResponse = InitializeResponse.fromJson({
      'protocolVersion': 1,
      'agentInfo': {...implementation, 'title': 'Peer'},
      '_meta': metadata,
    });
    expect(_wire(titledResponse.toJson())['agentInfo'], {
      ...implementation,
      'title': 'Peer',
    });
    expect(titledResponse.meta, metadata);
  });

  test(
    'initialize defaults malformed auth lists and skips invalid entries',
    () {
      for (final value in [null, false, {}]) {
        final response = InitializeResponse.fromJson({
          'protocolVersion': 1,
          'authMethods': value,
        });
        expect(response.authMethods, isEmpty);
      }

      const password = {'id': 'password', 'name': 'Password'};
      const terminal = {
        'type': 'terminal',
        'id': 'terminal',
        'name': 'Sign in in terminal',
        'args': ['--login'],
      };
      const fallback = {'id': 'fallback', 'name': 'Sign in with the agent'};
      const agent = {
        'id': 'agent',
        'name': 'Agent',
        'description': 'Sign in with the agent',
        '_meta': {'source': 'peer'},
      };
      const custom = {
        'id': 'custom',
        'name': 'Custom',
        'type': 'oauth',
        'args': ['--login'],
      };
      final response = InitializeResponse.fromJson({
        'protocolVersion': 1,
        'authMethods': [
          {...password, 'description': false, '_meta': []},
          4,
          {'id': 'missing-name'},
          {'id': false, 'name': 'Invalid ID'},
          terminal,
          {...fallback, 'type': 'terminal', 'args': false},
          {'id': 'missing-name', 'type': 'terminal', 'args': false},
          {...agent, 'type': false, 'args': false},
          {'name': 'Missing ID', 'type': false, 'args': false},
          custom,
        ],
      });
      expect(_wire(response.toJson())['authMethods'], [
        password,
        terminal,
        fallback,
        agent,
        custom,
      ]);
    },
  );

  test(
    'the deprecated notice constructor argument writes the nested marker',
    () {
      final legacy = NoticeCapabilities(meta: {'source': 'legacy'});
      final nested = NoticeCapabilities(meta: {'source': 'nested'});
      final fromLegacy = ClientCapabilities(
        session: ClientSessionCapabilities(
          compaction: CompactionCapabilities(),
        ),
        // ignore: deprecated_member_use_from_same_package
        notices: legacy,
      );
      expect(fromLegacy.session?.notices, same(legacy));
      expect(_wire(fromLegacy.toJson())['session'], {
        'compaction': <String, dynamic>{},
        'notices': {
          '_meta': {'source': 'legacy'},
        },
      });
      expect(fromLegacy.toJson(), isNot(contains('notices')));

      final fromBoth = ClientCapabilities(
        session: ClientSessionCapabilities(notices: nested),
        // ignore: deprecated_member_use_from_same_package
        notices: legacy,
      );
      expect(fromBoth.session?.notices, same(nested));
      // ignore: deprecated_member_use_from_same_package
      expect(fromBoth.notices, same(nested));
    },
  );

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

  test(
    'inter-session message content normalizes optional fields before filtering',
    () {
      final notification = SessionNotification.fromJson({
        'sessionId': 'parent',
        'update': {
          'sessionUpdate': 'session_message',
          'messageId': 'message',
          'content': [
            {'type': 'text', 'text': false},
            {'type': 'future', 'text': 'unknown'},
            {
              'type': 'text',
              'text': 'visible',
              'annotations': {
                'audience': ['user', 'robot', 2],
                'lastModified': false,
                'priority': 'bad',
                '_meta': 'bad',
              },
              '_meta': [],
            },
            {'type': 'text', 'text': 'also visible', 'annotations': 'bad'},
            {
              'type': 'resource',
              'resource': {
                'text': false,
                'blob': 'aGVsbG8=',
                'uri': 'file:///workspace/hello',
                'mimeType': false,
                '_meta': 5,
              },
            },
          ],
        },
      });
      final blocks = (notification.update as SessionMessage).content!;
      expect(blocks, hasLength(3));
      final text = blocks[0] as TextContentBlock;
      expect(text.text, 'visible');
      expect(text.meta, isNull);
      expect(text.annotations?.audience, [Role.user]);
      expect(text.annotations?.lastModified, isNull);
      expect(text.annotations?.priority, isNull);
      expect(text.annotations?.meta, isNull);
      expect((blocks[1] as TextContentBlock).annotations, isNull);
      final resource = (blocks[2] as ResourceContentBlock).resource;
      expect(resource, isA<BlobResourceContents>());
      expect((resource as BlobResourceContents).mimeType, isNull);
      expect(resource.meta, isNull);
    },
  );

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

  test('tool calls and updates keep valid known content in mixed lists', () {
    final payload = {
      'toolCallId': 'tool',
      'title': 'Report progress',
      'kind': 'unknown',
      'status': 1,
      '_meta': true,
      'content': [
        false,
        {'type': 'unknown'},
        {'type': 'session', 'sessionId': 'child', '_meta': 'bad'},
        {'type': 'terminal', 'terminalId': 4},
        {
          'type': 'content',
          'content': {'type': 'text', 'text': 'Retained', 'annotations': false},
          '_meta': [],
        },
        {
          'type': 'diff',
          'path': '/workspace/file',
          'newText': 'new',
          'oldText': 5,
        },
      ],
      'locations': [
        {'path': false},
        {'path': '/workspace/file', 'line': -1, '_meta': true},
      ],
    };
    final call = ToolCall.fromJson(payload);
    final update = ToolCallUpdate.fromJson(payload);
    final notificationCall =
        SessionNotification.fromJson({
              'sessionId': 'parent',
              'update': {'sessionUpdate': 'tool_call', ...payload},
            }).update
            as ToolCallSessionUpdate;
    final notificationUpdate =
        SessionNotification.fromJson({
              'sessionId': 'parent',
              'update': {'sessionUpdate': 'tool_call_update', ...payload},
            }).update
            as ToolCallUpdateSessionUpdate;

    for (final content in [
      call.content,
      update.content,
      notificationCall.content,
      notificationUpdate.content,
    ]) {
      expect(content, hasLength(3));
      final reference = content![0] as SessionToolCallContent;
      expect(reference.toJson(), {'type': 'session', 'sessionId': 'child'});
      final result = content[1] as ContentToolCallContent;
      expect(result.meta, isNull);
      expect((result.content as TextContentBlock).text, 'Retained');
      expect((content[2] as DiffToolCallContent).oldText, isNull);
    }
    expect(call.kind, isNull);
    expect(update.status, isNull);
    expect(notificationCall.meta, isNull);
    expect(notificationUpdate.locations?.single.path, '/workspace/file');
    expect(notificationUpdate.locations?.single.line, isNull);
    expect(notificationUpdate.locations?.single.meta, isNull);
  });

  test('tool creation and patches use separate list defaults', () {
    const payload = {'toolCallId': 'tool', 'title': 'Report progress'};
    final missing = ToolCall.fromJson(payload);
    expect(missing.content, isNull);
    expect(missing.toJson(), isNot(contains('content')));
    expect(ToolCallUpdate.fromJson(payload).content, isNull);

    for (final malformed in [null, 'bad', {}]) {
      final json = {...payload, 'content': malformed, 'locations': malformed};
      expect(ToolCall.fromJson(json).content, isEmpty);
      expect(ToolCall.fromJson(json).locations, isEmpty);
      expect(ToolCallUpdate.fromJson(json).content, isNull);
      expect(ToolCallUpdate.fromJson(json).locations, isNull);
    }
    expect(
      ToolCallUpdate.fromJson({...payload, 'content': []}).content,
      isEmpty,
    );
    expect(
      () => ToolCall.fromJson({'toolCallId': 'tool'}),
      throwsA(isA<TypeError>()),
    );
    expect(
      () => ToolCallUpdate.fromJson({'title': 'Report'}),
      throwsA(isA<TypeError>()),
    );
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
    'plan updates retain valid entries and default malformed optional fields',
    () {
      const valid = {
        'content': 'Keep this',
        'priority': 'high',
        'status': 'pending',
      };
      const entries = [
        null,
        {'content': 'Unknown status', 'priority': 'high', 'status': 'future'},
        {...valid, '_meta': false},
        {'priority': 'low', 'status': 'completed'},
      ];
      final notification = SessionNotification.fromJson({
        'sessionId': 'parent',
        'update': {
          'sessionUpdate': 'plan_update',
          '_meta': 'bad',
          'plan': {
            'type': 'items',
            'planId': 'plan',
            'entries': entries,
            '_meta': 1,
          },
        },
        '_meta': false,
      });
      final update = notification.update as PlanUpdateSessionUpdateV15;
      final items = update.update.plan as V15PlanItems;
      expect(items.entries.single.toJson(), valid);
      expect(items.meta, isNull);
      expect(update.update.meta, isNull);
      expect(notification.meta, isNull);
      expect(notification.toJson(), {
        'sessionId': 'parent',
        'update': {
          'sessionUpdate': 'plan_update',
          'plan': {
            'type': 'items',
            'planId': 'plan',
            'entries': [valid],
          },
        },
      });

      final checklist = PlanSessionUpdate.fromJson({
        'entries': entries,
        '_meta': 1,
      });
      expect(checklist.meta, isNull);
      expect(checklist.entries.single.toJson(), valid);
      for (final malformed in [null, 'bad', {}]) {
        expect(Plan.fromJson({'entries': malformed}).entries, isEmpty);
        expect(
          V15PlanItems.fromJson({
            'planId': 'plan',
            'entries': malformed,
          }).entries,
          isEmpty,
        );
      }
      expect(() => Plan.fromJson({}), throwsFormatException);
      expect(
        () => V15PlanItems.fromJson({'planId': 'plan'}),
        throwsFormatException,
      );

      final malformedMarkdown = V15PlanMarkdown.fromJson({
        'type': 'markdown',
        'planId': 'plan',
        'content': '# Plan',
        'path': false,
        '_meta': [],
      });
      expect(malformedMarkdown.toJson(), {
        'type': 'markdown',
        'planId': 'plan',
        'content': '# Plan',
      });
      expect(V15PlanRemoved.fromJson({'planId': 'plan', '_meta': 2}).toJson(), {
        'planId': 'plan',
      });
      expect(
        () => V15PlanMarkdown.fromJson({'planId': 'plan'}),
        throwsA(isA<TypeError>()),
      );
    },
  );

  test('requests ignore malformed metadata and enforce required fields', () {
    final prompt = PromptRequest.fromJson({
      'sessionId': 'session',
      'prompt': [
        {'type': 'text', 'text': 'Hello'},
      ],
      '_meta': [],
    });
    expect(prompt.meta, isNull);
    expect(prompt.toJson(), isNot(contains('_meta')));
    expect(
      () => PromptRequest.fromJson({'prompt': [], '_meta': false}),
      throwsA(isA<TypeError>()),
    );
    final request = ResumeSessionRequest.fromJson({
      'sessionId': 'session',
      'cwd': '/workspace',
      '_meta': false,
      'systemPrompt': {'mode': 'append', 'content': [], '_meta': 1},
    });
    expect(request.meta, isNull);
    expect(request.systemPrompt?.meta, isNull);
    expect(
      WriteTextFileRequest.fromJson({
        'sessionId': 'session',
        'path': '/workspace/file',
        'content': 'Hello',
        '_meta': {'traceId': 1},
      }).meta,
      {'traceId': 1},
    );
  });

  for (final (method, decode) in [
    (
      'session/new',
      (Map<String, dynamic> json) => NewSessionRequest.fromJson(json).toJson(),
    ),
    (
      'session/load',
      (Map<String, dynamic> json) => LoadSessionRequest.fromJson(json).toJson(),
    ),
    (
      'session/resume',
      (Map<String, dynamic> json) =>
          ResumeSessionRequest.fromJson(json).toJson(),
    ),
  ]) {
    test(
      '$method keeps MCP servers and their entries with malformed metadata',
      () {
        const metadata = {'_meta': 'opaque extension value'};
        const header = {'name': 'Accept', 'value': 'application/json'};
        const tracedHeader = {
          'name': 'Trace',
          'value': 'test',
          '_meta': metadata,
        };
        const env = {'name': 'MODE', 'value': 'test'};
        const http = {
          'type': 'http',
          'name': 'http',
          'url': 'https://example.test/mcp',
        };
        const sse = {
          'type': 'sse',
          'name': 'sse',
          'url': 'https://example.test/events',
        };
        const stdio = {
          'name': 'stdio',
          'command': 'mcp-server',
          'args': <String>[],
        };
        final decoded = decode({
          'cwd': '/workspace',
          if (method != 'session/new') 'sessionId': 'session',
          'mcpServers': [
            {
              ...http,
              'headers': [
                {...header, '_meta': 1},
                tracedHeader,
              ],
              '_meta': false,
            },
            {
              ...sse,
              'headers': [
                {...header, '_meta': 'bad'},
              ],
              '_meta': [],
            },
            {
              ...stdio,
              'env': [
                {...env, '_meta': false},
              ],
              '_meta': 'bad',
            },
          ],
        });
        expect(_wire(decoded)['mcpServers'], [
          {
            ...http,
            'headers': [header, tracedHeader],
          },
          {
            ...sse,
            'headers': [header],
          },
          {
            ...stdio,
            'env': [env],
          },
        ]);
      },
    );
  }

  test('terminal/create keeps environment entries with malformed metadata', () {
    const env = {'name': 'MODE', 'value': 'test'};
    const tracedEnv = {
      'name': 'LANG',
      'value': 'C',
      '_meta': {'trace': 'env'},
    };
    final request = CreateTerminalRequest.fromJson({
      'sessionId': 'session',
      'command': 'mcp-server',
      'env': [
        {...env, '_meta': []},
        tracedEnv,
      ],
    });
    expect(_wire(request.toJson())['env'], [env, tracedEnv]);
  });

  test('session/request_permission keeps options with malformed metadata', () {
    const option = {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'};
    final request = RequestPermissionRequest.fromJson({
      'sessionId': 'session',
      'toolCall': {'toolCallId': 'tool'},
      'options': [
        {...option, '_meta': true},
      ],
    });
    expect(_wire(request.toJson())['options'], [option]);
  });

  test('elicitation/create URL mode only decodes URL and scope fields', () {
    const url = {
      'mode': 'url',
      'requestId': null,
      'elicitationId': 'elicitation-1',
      'url': 'https://example.test/auth',
      'message': 'Connect an account',
    };
    final request = CreateElicitationRequest.fromJson({
      ...url,
      'requestedSchema': {
        'type': 'service',
        'properties': {'custom': false},
      },
    });
    expect(request.requestedSchema, isNull);
    expect(_wire(request.toJson()), url);
  });

  test('elicitation/create form mode ignores URL fields', () {
    const form = {
      'mode': 'form',
      'sessionId': 'session',
      'message': 'Enter your name',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'name': {'type': 'string'},
        },
      },
    };
    final request = CreateElicitationRequest.fromJson({
      ...form,
      'elicitationId': [],
      'url': false,
    });
    expect(_wire(request.toJson()), form);
  });

  test('elicitation/create custom mode preserves opaque extension fields', () {
    const extensions = {
      'requestedSchema': {
        'type': 'service',
        'properties': {'custom': false},
      },
      'elicitationId': [],
      'url': false,
      'toolCallId': {'vendor': true},
    };
    const payload = {
      'mode': '_vendor_mode',
      'requestId': null,
      'message': 'Custom prompt',
      ...extensions,
    };
    final request = CreateElicitationRequest.fromJson(payload);
    expect(request.requestedSchema, isNull);
    expect(request.extensionFields, extensions);
    expect(_wire(request.toJson()), payload);
  });

  test(
    'elicitation/create keeps the form schema with malformed optional fields',
    () {
      const schema = {
        'properties': {
          'name': {'type': 'string'},
        },
        'required': ['name'],
      };
      const form = {
        'mode': 'form',
        'sessionId': 'session',
        'message': 'Enter your name',
      };
      final withoutProperties = CreateElicitationRequest.fromJson({
        ...form,
        'requestedSchema': <String, dynamic>{},
      });
      expect(withoutProperties.toJson()['requestedSchema'], {
        'type': 'object',
        'properties': <String, dynamic>{},
      });

      for (final type in [null, false, 'array']) {
        final request = CreateElicitationRequest.fromJson({
          ...form,
          'toolCallId': false,
          'requestedSchema': {
            ...schema,
            'type': type,
            'title': 1,
            'description': [],
            '_meta': [],
          },
        });
        expect(request.toJson(), isNot(contains('toolCallId')));
        expect(request.toJson()['requestedSchema'], {
          ...schema,
          'type': 'object',
        });
      }

      const properties = {
        'name': {'type': 'string'},
        'custom': {
          'type': 'custom',
          'extension': {
            'choices': [1, false],
          },
        },
      };
      final labeled = CreateElicitationRequest.fromJson({
        ...form,
        'toolCallId': 'tool-1',
        'requestedSchema': {
          ...schema,
          'properties': properties,
          'title': 'Contact details',
          'description': 'Enter your full name',
        },
      });
      expect(labeled.toolCallId, 'tool-1');
      expect(labeled.toJson()['requestedSchema'], {
        ...schema,
        'properties': properties,
        'type': 'object',
        'title': 'Contact details',
        'description': 'Enter your full name',
      });
      expect(
        () => CreateElicitationRequest.fromJson(form),
        throwsArgumentError,
      );
      expect(
        () => CreateElicitationRequest.fromJson({
          ...form,
          'requestedSchema': {'properties': null},
        }),
        throwsA(isA<TypeError>()),
      );
      for (final property in [
        false,
        <String, dynamic>{},
        {'type': false},
      ]) {
        expect(
          () => CreateElicitationRequest.fromJson({
            ...form,
            'requestedSchema': {
              'properties': {'name': property},
            },
          }),
          throwsFormatException,
        );
      }
      expect(
        () => CreateElicitationRequest.fromJson({
          ...form,
          'requestedSchema': {
            ...schema,
            'required': [false],
          },
        }),
        throwsA(isA<TypeError>()),
      );
    },
  );

  test('costs preserve valid extension metadata', () {
    const json = {
      'amount': 1.25,
      'currency': 'USD',
      '_meta': {'estimate': true},
    };
    final cost = Cost.fromJson(json);
    expect(cost.meta, {'estimate': true});
    expect(cost.toJson(), json);
    expect(Cost.fromJson({...json, '_meta': 'bad'}).toJson(), {
      'amount': 1.25,
      'currency': 'USD',
    });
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
