import { EventEmitter } from "node:events";
import type { PreparedWebSocketUpgrade } from "@agentclientprotocol/sdk/experimental/server";
import type { PeerServer } from "./sdk.ts";

interface UpgradeData {
  readonly upgrade: PreparedWebSocketUpgrade;
  readonly events: EventEmitter;
}

export function listenForPeerWebSocket(
  acpServer: Pick<PeerServer, "prepareWebSocketUpgrade">,
  observe: (headers: Headers) => void,
): Bun.Server<UpgradeData> {
  return Bun.serve<UpgradeData>({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(request, server) {
      const { pathname } = new URL(request.url);
      if (
        pathname !== "/acp" ||
        request.headers.get("upgrade")?.toLowerCase() !== "websocket"
      ) {
        return new Response(null, { status: 404 });
      }

      observe(request.headers);
      const upgrade = acpServer.prepareWebSocketUpgrade();
      const headers = new Headers({
        "Acp-Connection-Id": upgrade.connectionId,
        "Set-Cookie": "affinity=ts-peer; Path=/; SameSite=Lax",
      });
      if (
        server.upgrade(request, {
          data: { upgrade, events: new EventEmitter() },
          headers,
        })
      ) {
        return;
      }
      upgrade.reject();
      return new Response("WebSocket upgrade failed", { status: 400 });
    },
    websocket: {
      open(socket) {
        const { events, upgrade } = socket.data;
        upgrade.accept({
          get readyState() {
            return socket.readyState;
          },
          get bufferedAmount() {
            return socket.getBufferedAmount();
          },
          send(data) {
            socket.send(data);
          },
          close(code, reason) {
            socket.close(code, reason);
          },
          on: (type, listener) => events.on(type, listener),
          off: (type, listener) => events.off(type, listener),
        });
      },
      message(socket, data) {
        socket.data.events.emit("message", data, typeof data !== "string");
      },
      close(socket) {
        socket.data.events.emit("close");
      },
    },
  });
}
