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
  type SessionNotification,
  type SystemPrompt,
  type WriteTextFileRequest,
} from "@agentclientprotocol/sdk";

const peer = spawn("dart", ["run", "test/typescript_peer_agent.dart"], {
  stdio: ["pipe", "pipe", "inherit"],
});

process.once("SIGTERM", () => {
  peer.kill();
  process.exit(143);
});

const expectedSessionId = "dart-peer-session";
const terminalId = "typescript-terminal";
const terminalCalls: string[] = [];
const writes: WriteTextFileRequest[] = [];
const elicitations: string[] = [];
const completedElicitations: string[] = [];
const notifications: SessionNotification[] = [];

function recordTerminalCall(
  operation: string,
  params: { sessionId: string; terminalId: string },
): void {
  assert.equal(params.sessionId, expectedSessionId);
  assert.equal(params.terminalId, terminalId);
  terminalCalls.push(operation);
}

const app = client()
  .onRequest(methods.client.fs.writeTextFile, ({ params }) => {
    writes.push(params);
    return { _meta: { written: true } };
  })
  .onRequest(methods.client.terminal.create, ({ params }) => {
    assert.equal(params.sessionId, expectedSessionId);
    assert.equal(params.command, "reverse-fixture-only");
    assert.deepEqual(params.args, ["review"]);
    assert.equal(params.cwd, "/interop");
    assert.equal(params.outputByteLimit, 256);
    terminalCalls.push("create");
    return { terminalId };
  })
  .onRequest(methods.client.terminal.output, ({ params }) => {
    recordTerminalCall("output", params);
    return { output: "TypeScript terminal fixture", truncated: true };
  })
  .onRequest(methods.client.terminal.kill, ({ params }) => {
    recordTerminalCall("kill", params);
    return {};
  })
  .onRequest(methods.client.terminal.waitForExit, ({ params }) => {
    recordTerminalCall("wait", params);
    return { signal: "SIGKILL" };
  })
  .onRequest(methods.client.terminal.release, ({ params }) => {
    recordTerminalCall("release", params);
    return {};
  })
  .onRequest(methods.client.elicitation.create, ({ params }) => {
    assert.ok("sessionId" in params);
    assert.equal(params.sessionId, expectedSessionId);
    elicitations.push(params.mode);
    if (params.mode === "form") {
      assert.equal(params.message, "Enter a review label");
      assert.ok("requestedSchema" in params);
      assert.deepEqual(params.requestedSchema, {
        type: "object",
        properties: { label: { type: "string" } },
      });
      return { action: "accept", content: { label: "from-typescript" } };
    }
    assert.equal(params.mode, "url");
    assert.equal(params.message, "Confirm the review URL");
    assert.ok("elicitationId" in params);
    assert.ok("url" in params);
    assert.equal(params.elicitationId, "dart-url-fixture");
    assert.equal(params.url, "https://example.invalid/review");
    return { action: "accept" };
  })
  .onNotification(methods.client.elicitation.complete, ({ params }) => {
    completedElicitations.push(params.elicitationId);
  })
  .onNotification(methods.client.session.update, ({ params }) => {
    notifications.push(params);
  });

const stream = ndJsonStream(
  Writable.toWeb(peer.stdin),
  Readable.toWeb(peer.stdout),
);
try {
  await app.connectWith(stream, async (agent) => {
    const initialized = await agent.request(methods.agent.initialize, {
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: {
        fs: { writeTextFile: true },
        terminal: true,
        elicitation: { form: {}, url: {} },
        subagents: {},
        session: { notices: {} },
      },
    });
    assert.ok(initialized.agentCapabilities?.sessionCapabilities?.systemPrompt);
    assert.deepEqual(
      initialized.authMethods?.map(({ id }) => id),
      ["dart-interop"],
    );
    const authenticated = await agent.request(methods.agent.authenticate, {
      methodId: "dart-interop",
    });
    assert.equal(authenticated._meta?.authenticated, true);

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
    assert.equal(sessionId, expectedSessionId);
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
    const mode = await agent.request(methods.agent.session.setMode, {
      sessionId,
      modeId: "review",
    });
    assert.equal(mode._meta?.mode, "review");
    const config = await agent.request(methods.agent.session.setConfigOption, {
      sessionId,
      configId: "feature",
      type: "boolean",
      value: false,
    });
    assert.deepEqual(config.configOptions, [
      {
        id: "feature",
        name: "Feature enabled",
        type: "boolean",
        currentValue: false,
      },
    ]);

    const prompted = await agent.request(methods.agent.session.prompt, {
      sessionId,
      prompt: [{ type: "text", text: "Run the protocol fixture." }],
    });
    assert.equal(prompted.stopReason, "end_turn");
    assert.deepEqual(writes, [
      {
        sessionId,
        path: "/interop/dart-virtual.txt",
        content: "Dart peer content",
      },
    ]);
    assert.deepEqual(terminalCalls, [
      "create",
      "output",
      "kill",
      "wait",
      "release",
    ]);
    assert.deepEqual(elicitations, ["form", "url"]);
    assert.deepEqual(completedElicitations, ["dart-url-fixture"]);
    assert.deepEqual(notifications.map(({ sessionId }) => sessionId), [
      sessionId,
      sessionId,
      sessionId,
    ]);
    const [child, tool, notice] = notifications.map(({ update }) => update);
    assert.equal(child?.sessionUpdate, "subagent_update");
    assert.equal(child.sessionId, "dart-child");
    assert.equal(child.state?.state, "running");
    assert.equal(tool?.sessionUpdate, "tool_call");
    const reference = tool.content?.[0];
    assert.equal(reference?.type, "session");
    assert.equal(reference.sessionId, child.sessionId);
    assert.deepEqual(notice, {
      sessionUpdate: "notice",
      severity: "warning",
      title: "Dart review notice",
      description: "The review uses a fixture.",
    });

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
