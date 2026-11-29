import { execFileSync } from "node:child_process";
import type { IncomingMessage, ServerResponse } from "node:http";
import { resolve } from "node:path";
import type { PreparedWebSocketUpgrade } from "@agentclientprotocol/sdk/experimental/server";
import type * as V15 from "acp-sdk-v15";

export type { AnyMessage } from "acp-sdk-v15";

type PeerStream = Pick<V15.Stream, "readable" | "writable">;

interface PeerCallContext {
  request<Response = unknown>(
    method: string,
    params: object,
    options?: { readonly cancellationSignal?: AbortSignal },
  ): Promise<Response>;
  notify(method: string, params: object): Promise<void>;
}

type SessionMessage =
  | { kind: "stop"; response: { stopReason: string } }
  | {
      kind: "session_update";
      notification: { update: { sessionUpdate: string } };
    };

interface PeerSession extends Pick<V15.ActiveSession, "sessionId" | "prompt"> {
  nextUpdate(): Promise<SessionMessage>;
}

interface PeerClientContext extends PeerCallContext {
  buildSession(cwd: string): {
    withSession<T>(operation: (session: PeerSession) => Promise<T>): Promise<T>;
  };
}

export type ParamsContext<Params> = Pick<
  V15.ClientRequestContext<Params>,
  "params"
>;

export type RequestPermissionRequest = Pick<
  V15.RequestPermissionRequest,
  "sessionId" | "options"
> & { readonly toolCall: Pick<V15.ToolCallUpdate, "toolCallId"> };

export type RequestPermissionResponse = Pick<
  V15.RequestPermissionResponse,
  "outcome"
>;

export type ReadTextFileRequest = Pick<
  V15.ReadTextFileRequest,
  "sessionId" | "path"
>;

export type ReadTextFileResponse = Pick<V15.ReadTextFileResponse, "content">;

export interface SessionNotification extends Pick<
  V15.SessionNotification,
  "sessionId"
> {
  readonly update: {
    readonly sessionUpdate: string;
    readonly content?: unknown;
  };
}

interface PeerClientApp {
  onRequest(
    method: "session/request_permission",
    handler: (
      context: ParamsContext<RequestPermissionRequest>,
    ) => RequestPermissionResponse,
  ): PeerClientApp;
  onRequest(
    method: "fs/read_text_file",
    handler: (
      context: ParamsContext<ReadTextFileRequest>,
    ) => ReadTextFileResponse,
  ): PeerClientApp;
  onNotification(
    method: "session/update",
    handler: (context: ParamsContext<SessionNotification>) => void,
  ): PeerClientApp;
  connectWith<T>(
    stream: PeerStream,
    operation: (context: PeerClientContext) => Promise<T>,
  ): Promise<T>;
}

export type PromptParams = Pick<V15.PromptRequest, "sessionId" | "prompt">;

interface PeerAgentApp {
  onRequest(
    method: "initialize",
    handler: (
      context: ParamsContext<{ readonly clientCapabilities?: unknown }>,
    ) => { protocolVersion: number },
  ): PeerAgentApp;
  onRequest(
    method: "session/new",
    handler: () => { sessionId: string },
  ): PeerAgentApp;
  onRequest(
    method: "session/prompt",
    handler: (context: {
      readonly params: PromptParams;
      readonly signal: AbortSignal;
      readonly client: PeerCallContext;
    }) => Promise<{ stopReason: "cancelled" | "end_turn" }>,
  ): PeerAgentApp;
  onNotification(
    method: "session/cancel",
    handler: (context: ParamsContext<{ readonly sessionId: string }>) => void,
  ): PeerAgentApp;
  connect(stream: PeerStream): { readonly closed: Promise<void> };
}

interface PeerAcp {
  readonly PROTOCOL_VERSION: number;
  readonly methods: {
    readonly agent: Pick<typeof V15.methods.agent, "initialize"> & {
      readonly session: Pick<
        typeof V15.methods.agent.session,
        "new" | "prompt" | "cancel"
      >;
    };
    readonly client: {
      readonly fs: Pick<typeof V15.methods.client.fs, "readTextFile">;
      readonly session: Pick<
        typeof V15.methods.client.session,
        "requestPermission" | "update"
      >;
    };
  };
  readonly RequestError: { resourceNotFound(uri?: string): Error };
  client(options: { name: string }): PeerClientApp;
  agent(options: { name: string }): PeerAgentApp;
  ndJsonStream(
    output: WritableStream<Uint8Array>,
    input: ReadableStream<Uint8Array>,
  ): PeerStream;
}

export interface PeerServer {
  prepareWebSocketUpgrade(): PreparedWebSocketUpgrade;
  close(): Promise<void>;
}

interface PeerSdk {
  readonly published: boolean;
  readonly acp: PeerAcp;
  readonly http: {
    createHttpStream(
      url: string,
      options: { fetch: typeof fetch; headers: Record<string, string> },
    ): PeerStream;
  };
  readonly ws: { createWebSocketStream(url: string): PeerStream };
  createServer(createAgent: () => PeerAgentApp): {
    readonly server: PeerServer;
    handleHttp(request: IncomingMessage, response: ServerResponse): void;
  };
}

export async function loadPeerSdk(): Promise<PeerSdk> {
  if (process.env.ACP_INTEROP_SDK === "2.12.0") {
    const acp = await import("@agentclientprotocol/sdk");
    const http =
      await import("@agentclientprotocol/sdk/experimental/http-client");
    const ws = await import("@agentclientprotocol/sdk/experimental/ws-client");
    const { AcpServer } =
      await import("@agentclientprotocol/sdk/experimental/server");
    const { createNodeHttpHandler } =
      await import("@agentclientprotocol/sdk/experimental/node");
    return {
      published: true,
      acp,
      http,
      ws,
      createServer(createAgent) {
        const server = new AcpServer({ createAgent });
        return { server, handleHttp: createNodeHttpHandler(server) };
      },
    };
  }

  const sdkDirectory = process.env.ACP_TYPESCRIPT_SDK_DIR;
  if (!sdkDirectory) {
    throw new Error("Set ACP_TYPESCRIPT_SDK_DIR to the v1.5.0 SDK checkout");
  }
  const sdkRoot = resolve(sdkDirectory);
  const sdkTag = execFileSync(
    "git",
    ["-C", sdkRoot, "describe", "--tags", "--exact-match", "HEAD"],
    { encoding: "utf8" },
  ).trim();
  if (sdkTag !== "v1.5.0") {
    throw new Error(`Expected TypeScript SDK tag v1.5.0, found ${sdkTag}`);
  }

  // The test-only npm alias supplies declarations from the same official tag
  // as these runtime imports from the compatibility checkout.
  const acp: Pick<typeof import("acp-sdk-v15"), keyof PeerAcp> = await import(
    `${sdkRoot}/src/acp.ts`
  );
  const http: Pick<
    typeof import("acp-sdk-v15/experimental/http-client"),
    "createHttpStream"
  > = await import(`${sdkRoot}/src/http-stream.ts`);
  const ws: Pick<
    typeof import("acp-sdk-v15/experimental/ws-client"),
    "createWebSocketStream"
  > = await import(`${sdkRoot}/src/ws-stream.ts`);
  const {
    AcpServer,
  }: Pick<typeof import("acp-sdk-v15/experimental/server"), "AcpServer"> =
    await import(`${sdkRoot}/src/server.ts`);
  const {
    createNodeHttpHandler,
  }: Pick<
    typeof import("acp-sdk-v15/experimental/node"),
    "createNodeHttpHandler"
  > = await import(`${sdkRoot}/src/node-adapter.ts`);
  return {
    published: false,
    acp,
    http,
    ws,
    createServer(createAgent) {
      const server = new AcpServer({ createAgent });
      return { server, handleHttp: createNodeHttpHandler(server) };
    },
  };
}
