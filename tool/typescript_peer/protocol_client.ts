import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { Readable, Writable } from "node:stream";
import {
  client,
  methods,
  ndJsonStream,
  PROTOCOL_VERSION,
  type ListSessionsResponse,
  type LoadSessionResponse,
  type LogoutResponse,
  type ResumeSessionResponse,
  type SessionUpdate,
  type SystemPrompt,
} from "@agentclientprotocol/sdk";

const peer = spawn("dart", ["run", "test/typescript_peer_agent.dart"], {
  stdio: ["pipe", "pipe", "inherit"],
});

process.once("SIGTERM", () => {
  peer.kill();
  process.exit(143);
});

const updates: SessionUpdate[] = [];
const app = client().onNotification(
  methods.client.session.update,
  ({ params }) => {
    updates.push(params.update);
  },
);

const stream = ndJsonStream(
  Writable.toWeb(peer.stdin),
  Readable.toWeb(peer.stdout),
);
try {
  await app.connectWith(stream, async (agent) => {
    const initialized = await agent.request(methods.agent.initialize, {
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: { subagents: {} },
    });
    assert.ok(initialized.agentCapabilities?.sessionCapabilities?.systemPrompt);

    const systemPrompt: SystemPrompt = {
      mode: "append",
      content: [{ type: "text", text: "Use short answers." }],
    };
    const cwd = "/interop";
    // Send a null list to exercise stable v1's null-to-empty normalization.
    const { sessionId } = await agent.request<{ sessionId: string }>(
      methods.agent.session.new,
      { cwd, systemPrompt, mcpServers: null },
    );
    const session = { cwd, sessionId, systemPrompt, mcpServers: [] };
    assert.equal(
      (
        await agent.request<LoadSessionResponse>(
          methods.agent.session.load,
          session,
        )
      )._meta?.loaded,
      sessionId,
    );
    assert.equal(
      (
        await agent.request<ResumeSessionResponse>(
          methods.agent.session.resume,
          session,
        )
      )._meta?.resumed,
      sessionId,
    );
    const listed = await agent.request<ListSessionsResponse>(
      methods.agent.session.list,
    );
    assert.equal(listed.sessions[0]?.sessionId, sessionId);

    const prompted = await agent.request(methods.agent.session.prompt, {
      sessionId,
      prompt: [{ type: "text", text: "Run the protocol fixture." }],
    });
    assert.equal(prompted.stopReason, "end_turn");
    assert.equal(updates.length, 2);
    const child = updates[0];
    assert.equal(child?.sessionUpdate, "subagent_update");
    assert.equal(child.sessionId, "dart-child");
    assert.equal(child.state?.state, "running");
    const tool = updates[1];
    assert.equal(tool?.sessionUpdate, "tool_call");
    const reference = tool.content?.[0];
    assert.equal(reference?.type, "session");
    assert.equal(reference.sessionId, child.sessionId);

    await agent.request(methods.agent.session.close, { sessionId });
    await agent.request(methods.agent.session.delete, { sessionId });
    await agent.request(methods.agent.session.close, { sessionId });
    await agent.request(methods.agent.session.delete, { sessionId });
    const remaining = await agent.request<ListSessionsResponse>(
      methods.agent.session.list,
      null,
    );
    assert.deepEqual(remaining.sessions, []);
    const omittedLogout = await agent.request<LogoutResponse>(
      methods.agent.logout,
    );
    assert.equal(omittedLogout._meta?.loggedOut, true);
    const nullLogout = await agent.request<LogoutResponse>(
      methods.agent.logout,
      null,
    );
    assert.equal(nullLogout._meta?.loggedOut, true);
  });
} finally {
  peer.kill();
}
