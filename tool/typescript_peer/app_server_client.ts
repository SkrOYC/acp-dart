import assert from "node:assert/strict";
import {
  client,
  methods,
  PROTOCOL_VERSION,
  type SessionNotification,
} from "@agentclientprotocol/sdk";
import { createHttpStream } from "@agentclientprotocol/sdk/experimental/http-client";
import { createWebSocketStream } from "@agentclientprotocol/sdk/experimental/ws-client";

const [endpoint, operation] = process.argv.slice(2);
if (
  !endpoint ||
  (operation !== "close-peer" && operation !== "wait-for-close")
) {
  throw new Error("Provide an ACP endpoint and a peer lifecycle operation");
}
const websocket = endpoint.startsWith("ws:");
const startup = Promise.withResolvers<void>();
const ready = Promise.withResolvers<void>();
const updates: SessionNotification[] = [];
let greeted = false;

const rawParams = (params: unknown) => params;
const app = client()
  .onNotification("_interop/startup", rawParams, ({ params }) => {
    assert.deepEqual(params, { phase: "starting" });
    startup.resolve();
  })
  .onRequest("_interop/greet", rawParams, ({ params }) => {
    assert.deepEqual(params, { message: "hello from Dart" });
    greeted = true;
    return { message: "hello from TypeScript" };
  })
  .onNotification("_interop/ready", rawParams, ({ params }) => {
    assert.deepEqual(params, { phase: "ready" });
    ready.resolve();
  })
  .onNotification(methods.client.session.update, ({ params }) => {
    updates.push(params);
  });

const connection = app.connect(
  websocket ? createWebSocketStream(endpoint) : createHttpStream(endpoint),
);
try {
  const initialized = await connection.agent.request(methods.agent.initialize, {
    protocolVersion: PROTOCOL_VERSION,
    clientCapabilities: websocket ? { subagents: {} } : {},
  });
  assert.equal(initialized.protocolVersion, PROTOCOL_VERSION);
  await Promise.all([startup.promise, ready.promise]);
  assert.equal(greeted, true);

  if (operation === "wait-for-close") {
    await assert.rejects(connection.agent.request("_interop/hold"));
    await connection.closed;
    assert.equal(connection.signal.aborted, true);
  } else {
    const { sessionId } = await connection.agent.request(
      methods.agent.session.new,
      {
        cwd: "/interop",
        mcpServers: [],
      },
    );
    const response = await connection.agent.request(
      methods.agent.session.prompt,
      {
        sessionId,
        prompt: [{ type: "text", text: "Run the app server fixture." }],
      },
    );
    assert.equal(response.stopReason, "end_turn");
    if (websocket) {
      assert.equal(updates.length, 2);
      const announced = updates[0];
      assert.equal(announced?.sessionId, sessionId);
      assert.equal(announced.update.sessionUpdate, "subagent_update");
      const child = updates[1];
      assert.equal(child?.sessionId, announced.update.sessionId);
      assert.equal(child.update.sessionUpdate, "agent_message_chunk");
      assert.equal(child.update.content.type, "text");
      assert.equal(child.update.content.text, "child-scoped update");
    }
  }
} finally {
  connection.close();
  await connection.closed;
}
