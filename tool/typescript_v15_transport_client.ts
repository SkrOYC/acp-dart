import assert from "node:assert/strict";

import {
  loadPeerSdk,
  type ParamsContext,
  type ReadTextFileRequest,
  type ReadTextFileResponse,
  type RequestPermissionRequest,
  type RequestPermissionResponse,
  type SessionNotification,
} from "./typescript_peer/sdk.ts";

interface StressSummary {
  transport: string;
  rounds: number;
  prompts: number;
  updates: number;
  permissions: number;
  fileReads: number;
  sessionIds: Partial<Record<ScenarioLabel, string>>;
  methodNotFoundCode?: number;
  resourceNotFoundCode?: number;
  sessionCancelStopReason?: string;
  requestCancelStopReason?: string;
  malformedStatus?: number;
  malformedWebSocketRecovered?: boolean;
  observedConnectionHeaders: number;
  observedSessionHeaders: number;
  observedCustomHeaders: number;
}

const scenarios = {
  "allow-permission": {
    permission: "allow-allow-permission",
    content: "alpha fixture",
  },
  "reject-permission": {
    permission: "reject-reject-permission",
    content: "bravo fixture",
  },
  "cancel-permission": { permission: "cancelled", content: "charlie fixture" },
  reconnect: { permission: "allow-reconnect", content: "delta fixture" },
};
type ScenarioLabel = keyof typeof scenarios;

interface SessionObservation {
  readonly label: ScenarioLabel;
  readonly updates: string[];
  permissions: number;
  reads: number;
}

const requestedEndpoint = process.env.ACP_INTEROP_URL;
const transportName = process.env.ACP_INTEROP_TRANSPORT;
if (!requestedEndpoint || !transportName) {
  throw new Error("Set ACP_INTEROP_URL and ACP_INTEROP_TRANSPORT");
}
const endpoint = requestedEndpoint;
if (transportName !== "http" && transportName !== "websocket") {
  throw new Error(`Unsupported transport ${transportName}`);
}

const { acp, http, ws } = await loadPeerSdk();

const summary: StressSummary = {
  transport: transportName,
  rounds: 0,
  prompts: 0,
  updates: 0,
  permissions: 0,
  fileReads: 0,
  sessionIds: {},
  observedConnectionHeaders: 0,
  observedSessionHeaders: 0,
  observedCustomHeaders: 0,
};
const sessions = new Map<string, SessionObservation>();
const unexpectedEvents: string[] = [];
const cancellationReady = new Map<
  string,
  {
    readonly text: string;
    readonly signal: PromiseWithResolvers<void>;
    delivered: boolean;
  }
>();

function expectSession(sessionId: string): SessionObservation {
  const session = sessions.get(sessionId);
  if (!session) {
    const message = `Unexpected callback for session ${sessionId}`;
    unexpectedEvents.push(message);
    throw new Error(message);
  }
  return session;
}

function requestErrorCode(error: unknown): number | undefined {
  if (
    typeof error === "object" &&
    error !== null &&
    "code" in error &&
    typeof error.code === "number"
  ) {
    return error.code;
  }
  return undefined;
}

function textUpdate(context: ParamsContext<SessionNotification>): void {
  const { sessionId, update } = context.params;
  if (
    update.sessionUpdate !== "agent_message_chunk" ||
    !isRecord(update.content) ||
    update.content.type !== "text" ||
    typeof update.content.text !== "string"
  ) {
    unexpectedEvents.push(
      `Unexpected update for ${sessionId}: ${JSON.stringify(update)}`,
    );
    return;
  }
  const readiness = cancellationReady.get(sessionId);
  if (readiness) {
    if (update.content.text !== readiness.text || readiness.delivered) {
      unexpectedEvents.push(
        `Unexpected readiness for ${sessionId}: ${update.content.text}`,
      );
    }
    readiness.delivered = true;
    readiness.signal.resolve();
    return;
  }
  const session = sessions.get(sessionId);
  if (!session) {
    unexpectedEvents.push(
      `Unknown session ${sessionId} received ${update.content.text}`,
    );
    return;
  }
  session.updates.push(update.content.text);
  if (session.updates.length > 2) {
    unexpectedEvents.push(
      `Extra update for ${sessionId}: ${update.content.text}`,
    );
  }
  summary.updates += 1;
}

function permissionResponse(
  context: ParamsContext<RequestPermissionRequest>,
): RequestPermissionResponse {
  summary.permissions += 1;
  const { sessionId, toolCall, options } = context.params;
  const session = expectSession(sessionId);
  session.permissions += 1;
  assert.equal(toolCall.toolCallId, `${session.label}-${sessionId}`);
  const wanted = scenarios[session.label].permission;
  if (wanted === "cancelled") {
    return { outcome: { outcome: "cancelled" } };
  }
  const option = options.find((candidate) => candidate.optionId === wanted);
  if (!option) throw new Error(`Missing ${wanted} permission option`);
  return { outcome: { outcome: "selected", optionId: option.optionId } };
}

function readResponse(
  context: ParamsContext<ReadTextFileRequest>,
): ReadTextFileResponse {
  summary.fileReads += 1;
  const { sessionId, path } = context.params;
  const session = expectSession(sessionId);
  session.reads += 1;
  assert.equal(path, `/virtual/${session.label}.txt`);
  return { content: scenarios[session.label].content };
}

const observingFetch: typeof globalThis.fetch = Object.assign(
  async (...[input, init]: Parameters<typeof fetch>) => {
    const request =
      input instanceof Request
        ? new Request(input, init)
        : new Request(String(input), init);
    if (request.headers.get("Acp-Connection-Id")) {
      summary.observedConnectionHeaders += 1;
    }
    if (request.headers.get("Acp-Session-Id")) {
      summary.observedSessionHeaders += 1;
    }
    if (request.headers.get("X-Interop-Token") === "typescript-client") {
      summary.observedCustomHeaders += 1;
    }
    return await fetch(request);
  },
  { preconnect: fetch.preconnect },
);

function createStream() {
  if (transportName === "http") {
    return http.createHttpStream(endpoint, {
      fetch: observingFetch,
      headers: { "X-Interop-Token": "typescript-client" },
    });
  }
  return ws.createWebSocketStream(endpoint);
}

async function runRound(full: boolean): Promise<void> {
  const app = acp
    .client({ name: "typescript-v1.5-stress-client" })
    .onRequest(acp.methods.client.session.requestPermission, permissionResponse)
    .onRequest(acp.methods.client.fs.readTextFile, readResponse)
    .onNotification(acp.methods.client.session.update, textUpdate);

  await app.connectWith(createStream(), async (context) => {
    const initialized = await context.request<{ protocolVersion: number }>(
      acp.methods.agent.initialize,
      {
        protocolVersion: acp.PROTOCOL_VERSION,
        clientCapabilities: {
          fs: { readTextFile: true, writeTextFile: false },
        },
      },
    );
    if (initialized.protocolVersion !== acp.PROTOCOL_VERSION) {
      throw new Error(
        `Unexpected protocol version ${initialized.protocolVersion}`,
      );
    }

    const createSession = (label: string) =>
      context.request<{ sessionId: string }>(acp.methods.agent.session.new, {
        cwd: `/interop/${label}`,
        mcpServers: [],
      });
    const prompt = (
      sessionId: string,
      text: string,
      cancellationSignal?: AbortSignal,
    ) =>
      context.request<{ stopReason: string }>(
        acp.methods.agent.session.prompt,
        {
          sessionId,
          prompt: [{ type: "text", text }],
        },
        { cancellationSignal },
      );
    if (full) {
      try {
        await context.request("interop/missing", {});
      } catch (error: unknown) {
        summary.methodNotFoundCode = requestErrorCode(error);
      }
      assert.equal(summary.methodNotFoundCode, -32601);

      try {
        await prompt("missing-session", "invalid");
      } catch (error: unknown) {
        summary.resourceNotFoundCode = requestErrorCode(error);
      }
      assert.equal(summary.resourceNotFoundCode, -32002);
    }

    const labels: ScenarioLabel[] = full
      ? ["allow-permission", "reject-permission", "cancel-permission"]
      : ["reconnect"];
    const opened = await Promise.all(
      labels.map(async (label) => {
        const { sessionId } = await createSession(label);
        assert.ok(
          !sessions.has(sessionId),
          `Duplicate session ID ${sessionId}`,
        );
        const observed: SessionObservation = {
          label,
          updates: [],
          permissions: 0,
          reads: 0,
        };
        sessions.set(sessionId, observed);
        summary.sessionIds[label] = sessionId;
        return { sessionId, label, observed };
      }),
    );
    await Promise.all(
      opened.map(async ({ sessionId, label, observed }) => {
        assert.equal((await prompt(sessionId, label)).stopReason, "end_turn");
        const { permission, content } = scenarios[label];
        assert.deepEqual(
          observed.updates,
          [`${label}:first`, `${label}:second:${permission}:${content}`],
          `Updates for ${label} on session ${sessionId}`,
        );
        assert.equal(
          observed.permissions,
          1,
          `Permission callback for ${label}`,
        );
        assert.equal(observed.reads, 1, `File read callback for ${label}`);
      }),
    );
    summary.prompts += opened.length;

    async function verifyCancellation(
      label: string,
      cancelRequest: boolean,
    ): Promise<string> {
      const { sessionId } = await createSession(label);
      const signal = Promise.withResolvers<void>();
      cancellationReady.set(sessionId, {
        text: `${label}:ready`,
        signal,
        delivered: false,
      });
      const controller = cancelRequest ? new AbortController() : undefined;
      const pending = prompt(sessionId, label, controller?.signal);
      const waiting = await Promise.race([
        signal.promise.then(() => true),
        pending.then(() => false),
      ]);
      assert.equal(
        waiting,
        true,
        `${label} returned before the readiness update`,
      );
      if (controller) controller.abort();
      else
        await context.notify(acp.methods.agent.session.cancel, { sessionId });
      return (await pending).stopReason;
    }

    if (full) {
      summary.sessionCancelStopReason = await verifyCancellation(
        "cancel-with-session",
        false,
      );
      summary.requestCancelStopReason = await verifyCancellation(
        "cancel-with-request",
        true,
      );
    }
    summary.rounds += 1;
  });
}

async function malformedHttpProbe(): Promise<void> {
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{malformed-json",
  });
  summary.malformedStatus = response.status;
  await response.text();
  if (response.status !== 400) {
    throw new Error(`Malformed HTTP request returned ${response.status}`);
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

async function nextWebSocketMessage(socket: WebSocket): Promise<unknown> {
  return await new Promise((resolve, reject) => {
    const onMessage = (event: MessageEvent): void => {
      cleanup();
      try {
        resolve(JSON.parse(String(event.data)) as unknown);
      } catch (error: unknown) {
        reject(error instanceof Error ? error : new Error(String(error)));
      }
    };
    const onError = (): void => {
      cleanup();
      reject(new Error("WebSocket probe failed"));
    };
    const cleanup = (): void => {
      socket.removeEventListener("message", onMessage);
      socket.removeEventListener("error", onError);
    };
    socket.addEventListener("message", onMessage, { once: true });
    socket.addEventListener("error", onError, { once: true });
  });
}

async function malformedWebSocketProbe(): Promise<void> {
  const socket = new WebSocket(endpoint);
  await new Promise<void>((resolve, reject) => {
    socket.addEventListener("open", () => resolve(), { once: true });
    socket.addEventListener(
      "error",
      () => reject(new Error("WebSocket probe could not connect")),
      { once: true },
    );
  });
  const initialized = nextWebSocketMessage(socket);
  socket.send(
    JSON.stringify({
      jsonrpc: "2.0",
      id: "init",
      method: "initialize",
      params: { protocolVersion: 1, clientCapabilities: {} },
    }),
  );
  await initialized;
  const parseErrorMessage = nextWebSocketMessage(socket);
  socket.send("{malformed-json");
  const parseError = await parseErrorMessage;
  if (
    !isRecord(parseError) ||
    !isRecord(parseError.error) ||
    parseError.error.code !== -32700
  ) {
    throw new Error("WebSocket malformed frame did not return -32700");
  }
  const recoveredMessage = nextWebSocketMessage(socket);
  socket.send(
    JSON.stringify({
      jsonrpc: "2.0",
      id: "new",
      method: "session/new",
      params: { cwd: "/interop/malformed-recovery", mcpServers: [] },
    }),
  );
  const recovered = await recoveredMessage;
  if (!isRecord(recovered) || !isRecord(recovered.result)) {
    throw new Error("WebSocket did not recover after malformed frame");
  }
  summary.malformedWebSocketRecovered = true;
  socket.close();
}

if (transportName === "http") {
  await malformedHttpProbe();
} else {
  await malformedWebSocketProbe();
}
await runRound(true);
await runRound(false);
assert.deepEqual(unexpectedEvents, [], "Unexpected routed events");

if (summary.sessionCancelStopReason !== "cancelled") {
  throw new Error(
    `Unexpected session cancellation ${summary.sessionCancelStopReason}`,
  );
}
if (summary.requestCancelStopReason !== "cancelled") {
  throw new Error(
    `Unexpected request cancellation ${summary.requestCancelStopReason}`,
  );
}
if (summary.permissions !== 4 || summary.fileReads !== 4) {
  throw new Error(
    `Expected four client callbacks, got ${summary.permissions}/${summary.fileReads}`,
  );
}
if (
  transportName === "http" &&
  (summary.observedConnectionHeaders === 0 ||
    summary.observedSessionHeaders === 0 ||
    summary.observedCustomHeaders === 0)
) {
  throw new Error("HTTP routing or custom headers were not observed");
}

process.stdout.write(`${JSON.stringify(summary)}\n`);
