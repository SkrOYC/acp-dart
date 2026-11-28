import { createServer } from "node:http";
import { Readable, Writable } from "node:stream";

import { listenForPeerWebSocket } from "./typescript_peer/listen.ts";
import { loadPeerSdk, type PromptParams } from "./typescript_peer/sdk.ts";

interface Deferred {
  readonly promise: Promise<void>;
  resolve(): void;
}

const { acp, published, createServer: bindAcpServer } = await loadPeerSdk();

const callbacks = new Map<
  string,
  {
    readonly sessionId: string;
    readonly permission: string;
    readonly content: string;
  }
>();
const requestCounts = {
  cookie: 0,
  authenticated: 0,
  connectionHeader: 0,
  sessionHeader: 0,
  initialize: 0,
  prompt: 0,
  permission: 0,
  fileRead: 0,
  sessionCancel: 0,
  requestCancel: 0,
};

let nextSession = 0;

function deferred(): Deferred {
  let resolvePromise: (() => void) | undefined;
  const promise = new Promise<void>((resolve) => {
    resolvePromise = resolve;
  });
  return {
    promise,
    resolve() {
      resolvePromise?.();
    },
  };
}

function promptText(params: PromptParams): string {
  return params.prompt
    .filter((block) => block.type === "text")
    .map((block) => (typeof block.text === "string" ? block.text : ""))
    .join("");
}

function abortPromise(signal: AbortSignal): Promise<void> {
  if (signal.aborted) {
    requestCounts.requestCancel += 1;
    return Promise.resolve();
  }
  return new Promise((resolve) => {
    signal.addEventListener(
      "abort",
      () => {
        requestCounts.requestCancel += 1;
        resolve();
      },
      { once: true },
    );
  });
}

function createAgent() {
  const sessions = new Set<string>();
  const sessionCancels = new Map<string, Deferred>();
  let supportsSubagents = false;
  return acp
    .agent({ name: "typescript-v1.5-stress-agent" })
    .onRequest(acp.methods.agent.initialize, ({ params }) => {
      requestCounts.initialize += 1;
      const capabilities = params.clientCapabilities;
      supportsSubagents =
        published &&
        typeof capabilities === "object" &&
        capabilities !== null &&
        "subagents" in capabilities &&
        typeof capabilities.subagents === "object" &&
        capabilities.subagents !== null;
      return {
        protocolVersion: acp.PROTOCOL_VERSION,
        agentCapabilities: { loadSession: false },
        authMethods: [],
      };
    })
    .onRequest(acp.methods.agent.session.new, () => {
      nextSession += 1;
      const sessionId = `ts-session-${nextSession}`;
      sessions.add(sessionId);
      return { sessionId };
    })
    .onRequest(acp.methods.agent.session.prompt, async (context) => {
      requestCounts.prompt += 1;
      const { sessionId } = context.params;
      if (!sessions.has(sessionId)) {
        throw acp.RequestError.resourceNotFound(sessionId);
      }

      const text = promptText(context.params);
      const sendText = (message: string) =>
        context.client.notify(acp.methods.client.session.update, {
          sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: message },
          },
        });
      if (text === "cancel-with-session") {
        const cancellation = deferred();
        sessionCancels.set(sessionId, cancellation);
        await sendText(`${text}:ready`);
        await cancellation.promise;
        sessionCancels.delete(sessionId);
        return { stopReason: "cancelled" };
      }
      if (text === "cancel-with-request") {
        const cancelled = abortPromise(context.signal);
        await sendText(`${text}:ready`);
        await cancelled;
        return { stopReason: "cancelled" };
      }
      if (text === "announce-subagent" && supportsSubagents) {
        const childSessionId = `${sessionId}-child`;
        await context.client.notify(acp.methods.client.session.update, {
          sessionId,
          update: {
            sessionUpdate: "subagent_update",
            sessionId: childSessionId,
          },
        });
        await context.client.notify(acp.methods.client.session.update, {
          sessionId: childSessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: "child-scoped update" },
          },
        });
        return { stopReason: "end_turn" };
      }

      await sendText(`${text}:first`);
      const permission = await context.client.request<{
        outcome: { outcome: string; optionId?: string };
      }>(acp.methods.client.session.requestPermission, {
        sessionId,
        toolCall: { toolCallId: `${text}-${sessionId}`, title: "Read file" },
        options: [
          { kind: "allow_once", name: "Allow once", optionId: `allow-${text}` },
          {
            kind: "reject_once",
            name: "Reject once",
            optionId: `reject-${text}`,
          },
        ],
      });
      requestCounts.permission += 1;
      const outcome =
        permission.outcome.outcome === "selected"
          ? (permission.outcome.optionId ?? "missing")
          : permission.outcome.outcome;
      const file = await context.client.request<{ content: string }>(
        acp.methods.client.fs.readTextFile,
        { sessionId, path: `/virtual/${text}.txt`, line: 1, limit: 20 },
      );
      requestCounts.fileRead += 1;
      callbacks.set(text, {
        sessionId,
        permission: outcome,
        content: file.content,
      });
      await sendText(`${text}:second:${outcome}:${file.content}`);
      return { stopReason: "end_turn" };
    })
    .onNotification(acp.methods.agent.session.cancel, (context) => {
      requestCounts.sessionCancel += 1;
      sessionCancels.get(context.params.sessionId)?.resolve();
    });
}

if (process.env.ACP_INTEROP_TRANSPORT === "stdio") {
  const stream = acp.ndJsonStream(
    Writable.toWeb(process.stdout),
    Readable.toWeb(process.stdin),
  );
  const connection = createAgent().connect(stream);
  await connection.closed;
} else {
  const { server: acpServer, handleHttp } = bindAcpServer(createAgent);
  const httpServer = createServer((request, response) => {
    const path = new URL(request.url ?? "/", "http://127.0.0.1").pathname;
    if (path === "/metrics") {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(
        JSON.stringify({
          ...requestCounts,
          callbacks: Object.fromEntries(callbacks),
        }),
      );
      return;
    }
    if (path !== "/acp") {
      response.writeHead(404).end();
      return;
    }
    if (request.headers["x-interop-token"] === "dart-client") {
      requestCounts.authenticated += 1;
    }
    if (request.headers.cookie?.includes("affinity=ts-peer")) {
      requestCounts.cookie += 1;
    }
    if (request.headers["acp-connection-id"]) {
      requestCounts.connectionHeader += 1;
    }
    if (request.headers["acp-session-id"]) {
      requestCounts.sessionHeader += 1;
    }
    response.setHeader("Set-Cookie", "affinity=ts-peer; Path=/; SameSite=Lax");
    handleHttp(request, response);
  });

  const webSocketServer =
    process.env.ACP_INTEROP_TRANSPORT === "websocket"
      ? listenForPeerWebSocket(acpServer, (headers) => {
          if (headers.get("x-interop-token") === "dart-client") {
            requestCounts.authenticated += 1;
          }
        })
      : undefined;

  httpServer.listen(0, "127.0.0.1", () => {
    const address = httpServer.address();
    if (address === null || typeof address === "string") {
      throw new Error("TypeScript stress server did not bind a TCP port");
    }
    const url = `http://127.0.0.1:${address.port}/acp`;
    const websocketUrl = webSocketServer
      ? `ws://127.0.0.1:${webSocketServer.port}/acp`
      : undefined;
    process.stdout.write(`${JSON.stringify({ url, websocketUrl })}\n`);
  });

  const close = async () => {
    await acpServer.close();
    await webSocketServer?.stop(true);
    await new Promise<void>((resolve, reject) => {
      httpServer.close((error) => {
        if (error) reject(error);
        else resolve();
      });
    });
  };
  process.once("SIGTERM", () => {
    void close().finally(() => process.exit(0));
  });
  process.once("SIGINT", () => {
    void close().finally(() => process.exit(0));
  });
}
