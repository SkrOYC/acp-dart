import { execFileSync } from "node:child_process";

export type {
  AnyMessage,
  ClientNotificationContext,
  ClientRequestContext,
  ReadTextFileRequest,
  ReadTextFileResponse,
  RequestPermissionRequest,
  RequestPermissionResponse,
  SessionNotification,
} from "@agentclientprotocol/sdk";

export async function loadPeerSdk() {
  if (process.env.ACP_INTEROP_SDK === "2.12.0") {
    return {
      acp: await import("@agentclientprotocol/sdk"),
      http: await import("@agentclientprotocol/sdk/experimental/http-client"),
      ws: await import("@agentclientprotocol/sdk/experimental/ws-client"),
      server: await import("@agentclientprotocol/sdk/experimental/server"),
      node: await import("@agentclientprotocol/sdk/experimental/node"),
    };
  }

  const sdkRoot = process.env.ACP_TYPESCRIPT_SDK_DIR;
  if (!sdkRoot) {
    throw new Error("Set ACP_TYPESCRIPT_SDK_DIR to the v1.5.0 SDK checkout");
  }
  const sdkTag = execFileSync(
    "git",
    ["-C", sdkRoot, "describe", "--tags", "--exact-match", "HEAD"],
    { encoding: "utf8" },
  ).trim();
  if (sdkTag !== "v1.5.0") {
    throw new Error(`Expected TypeScript SDK tag v1.5.0, found ${sdkTag}`);
  }

  const acp: typeof import("@agentclientprotocol/sdk") = await import(
    `${sdkRoot}/src/acp.ts`
  );
  const http: typeof import("@agentclientprotocol/sdk/experimental/http-client") =
    await import(`${sdkRoot}/src/http-stream.ts`);
  const ws: typeof import("@agentclientprotocol/sdk/experimental/ws-client") =
    await import(`${sdkRoot}/src/ws-stream.ts`);
  const server: typeof import("@agentclientprotocol/sdk/experimental/server") =
    await import(`${sdkRoot}/src/server.ts`);
  const node: typeof import("@agentclientprotocol/sdk/experimental/node") =
    await import(`${sdkRoot}/src/node-adapter.ts`);
  return { acp, http, ws, server, node };
}
