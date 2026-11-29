import assert from "node:assert/strict";
import { Readable, Writable } from "node:stream";
import {
  agent,
  methods,
  ndJsonStream,
  PROTOCOL_VERSION,
  RequestError,
  type AgentContext,
  type ClientCapabilities,
  type SessionInfo,
  type SessionUpdate,
  type SystemPrompt,
} from "@agentclientprotocol/sdk";

const sessions = new Map<string, SessionInfo>();
let capabilities: ClientCapabilities | undefined;
let authenticated = false;

function expectSession(sessionId: string): void {
  if (!sessions.has(sessionId)) throw RequestError.sessionNotFound(sessionId);
}

function expectSystemPrompt(prompt: SystemPrompt | null | undefined): void {
  assert.equal(prompt?.mode, "append");
  assert.equal(prompt?.content.length, 1);
  const block = prompt.content[0];
  assert.equal(block?.type, "text");
  assert.equal(block.text, "Use short answers.");
}

const app = agent({ name: "stable-v1-protocol-peer" })
  .onRequest(methods.agent.initialize, ({ params }) => {
    capabilities = params.clientCapabilities;
    return {
      protocolVersion: PROTOCOL_VERSION,
      agentCapabilities: {
        loadSession: true,
        auth: { logout: {} },
        sessionCapabilities: {
          list: {},
          resume: {},
          close: {},
          delete: {},
          systemPrompt: {},
        },
      },
      authMethods: [{ id: "interop", name: "Interop fixture" }],
    };
  })
  .onRequest(methods.agent.authenticate, ({ params }) => {
    assert.equal(params.methodId, "interop");
    authenticated = true;
    return { _meta: { authenticated: true } };
  })
  .onRequest(methods.agent.logout, () => {
    authenticated = false;
    return { _meta: { authenticated: false } };
  })
  .onRequest(methods.agent.session.new, ({ params }) => {
    if (!authenticated) throw RequestError.authRequired();
    expectSystemPrompt(params.systemPrompt);
    assert.deepEqual(params.mcpServers, []);
    const sessionId = "interop-session";
    sessions.set(sessionId, { sessionId, cwd: params.cwd });
    return { sessionId };
  })
  .onRequest(methods.agent.session.list, () => ({
    sessions: Array.from(sessions.values()),
  }))
  .onRequest(methods.agent.session.load, ({ params }) => {
    expectSession(params.sessionId);
    expectSystemPrompt(params.systemPrompt);
    return { _meta: { loaded: params.sessionId } };
  })
  .onRequest(methods.agent.session.resume, ({ params }) => {
    expectSession(params.sessionId);
    expectSystemPrompt(params.systemPrompt);
    return { _meta: { resumed: params.sessionId } };
  })
  .onRequest(methods.agent.session.setMode, ({ params }) => {
    expectSession(params.sessionId);
    return { _meta: { mode: params.modeId } };
  })
  .onRequest(methods.agent.session.setConfigOption, ({ params }) => {
    expectSession(params.sessionId);
    assert.equal(typeof params.value, "boolean");
    return {
      configOptions: [
        {
          id: params.configId,
          name: "Feature enabled",
          type: "boolean",
          currentValue: params.value === true,
        },
      ],
    };
  })
  .onRequest(methods.agent.session.close, ({ params }) => {
    expectSession(params.sessionId);
    return { _meta: { closed: params.sessionId } };
  })
  .onRequest(methods.agent.session.delete, ({ params }) => {
    expectSession(params.sessionId);
    sessions.delete(params.sessionId);
    return { _meta: { deleted: params.sessionId } };
  })
  .onRequest(methods.agent.session.prompt, async ({ client, params }) => {
    const { sessionId } = params;
    expectSession(sessionId);
    await sendUpdates(client, sessionId);
    await exerciseCallbacks(client, sessionId);
    return { stopReason: "end_turn" };
  });

async function sendUpdates(
  client: AgentContext,
  sessionId: string,
): Promise<void> {
  const notify = async (update: SessionUpdate) => {
    await client.notify(methods.client.session.update, { sessionId, update });
  };
  if (capabilities?.subagents) {
    await notify({
      sessionUpdate: "subagent_update",
      sessionId: "child-session",
      state: { state: "running" },
      title: "Review",
      capabilities: { cancel: {} },
    });
    await notify({
      sessionUpdate: "tool_call",
      toolCallId: "child-tool",
      title: "Delegate review",
      content: [{ type: "session", sessionId: "child-session" }],
    });
    await notify({
      sessionUpdate: "session_message",
      messageId: "message-1",
      senderSessionId: "child-session",
      recipientSessionId: sessionId,
    });
    await notify({
      sessionUpdate: "session_message_chunk",
      messageId: "message-1",
      content: { type: "text", text: "Review is ready." },
    });
  }
  if (capabilities?.plan) {
    await notify({
      sessionUpdate: "plan_update",
      plan: {
        type: "markdown",
        planId: "plan-1",
        content: "Review changes",
        path: "/interop/plan.md",
      },
    });
    await notify({ sessionUpdate: "plan_removed", planId: "plan-1" });
  }
  if (capabilities?.session?.notices) {
    await notify({
      sessionUpdate: "notice",
      severity: "info",
      title: "TypeScript review notice",
      description: "The peer sent a notice.",
    });
  }
}

async function exerciseCallbacks(
  client: AgentContext,
  sessionId: string,
): Promise<void> {
  assert.equal(capabilities?.fs?.writeTextFile, true);
  await client.request(methods.client.fs.writeTextFile, {
    sessionId,
    path: "/interop/virtual.txt",
    content: "peer content",
  });

  assert.equal(capabilities?.terminal, true);
  const terminal = await client.createTerminal({
    sessionId,
    command: "fixture-only",
  });
  try {
    assert.equal((await terminal.currentOutput()).output, "terminal fixture");
    await terminal.kill();
    assert.equal((await terminal.waitForExit()).signal, "SIGTERM");
  } finally {
    await terminal.release();
  }

  assert.ok(capabilities?.elicitation?.form);
  const form = await client.request(methods.client.elicitation.create, {
    mode: "form",
    sessionId,
    message: "Enter a label",
    requestedSchema: {
      type: "object",
      properties: { label: { type: "string" } },
    },
  });
  assert.equal(form.action, "accept");
  assert.ok("content" in form);
  assert.deepEqual(form.content, { label: "interop" });

  assert.ok(capabilities?.elicitation?.url);
  const elicitationId = "url-fixture";
  const url = await client.request(methods.client.elicitation.create, {
    mode: "url",
    sessionId,
    elicitationId,
    url: "https://example.invalid/interop",
    message: "Confirm URL interaction",
  });
  assert.equal(url.action, "accept");
  await client.notify(methods.client.elicitation.complete, { elicitationId });
}

const output = Writable.toWeb(process.stdout);
const input = Readable.toWeb(process.stdin);
const connection = app.connect(ndJsonStream(output, input));
await connection.closed;
