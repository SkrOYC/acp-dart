# TypeScript peer tests

The opt-in suite runs Dart against the published `@agentclientprotocol/sdk` v2.12.0 package. It uses the package's default stable ACP v1 entry point and its experimental transport adapters. [TypeScript SDK v2.12.0](https://github.com/agentclientprotocol/typescript-sdk/tree/v2.12.0)

## Run the stable peer suite

From the Dart repository root, install the pinned TypeScript dependencies with Bun and run the Dart test suite.

```sh
bun install --cwd tool/typescript_peer --frozen-lockfile
ACP_TYPESCRIPT_PEER=1 dart test
```

The peers communicate through subprocess pipes or loopback sockets.

| Transport | TypeScript client to Dart agent | Dart client to TypeScript agent |
| --- | --- | --- |
| Standard I/O (stdio) | Example agent and typed agent covering updates, cancellation, system prompts, and optional requests | Stable session lifecycle, capabilities, client callbacks, and concurrent prompts |
| Streamable HTTP with server-sent events (SSE) | Dart HTTP server with both app binding options and the legacy factory | Official TypeScript `AcpServer`, including child-session SSE |
| WebSocket | Dart WebSocket server with both app binding options and the legacy factory | Official TypeScript `AcpServer` |

The suite exercises every stable v1 method across the peer scenarios. It checks initialization, capability-gated system prompts, subagent and plan updates, session lifecycle, file and terminal callbacks, form and URL elicitation, and both cancellation methods. The transport scenarios also check app startup requests and notifications, malformed inputs, concurrent sessions, routing, closure, and reconnects.

Child-scoped updates to the TypeScript client are covered over WebSocket. Use WebSocket or stdio for unsolicited child updates to that client. On HTTP, TypeScript v2.12.0 opens session SSE streams from response session IDs. [TypeScript HTTP session subscription](https://github.com/agentclientprotocol/typescript-sdk/blob/v2.12.0/src/transports/http-stream.ts#L504-L516)

To type-check the TypeScript harnesses, run `bun run --cwd tool/typescript_peer --bun typecheck`. The shared harness checks its interface against the published declarations for both SDK versions.

## Run the v1.5.0 compatibility suite

Clone the official SDK at tag `v1.5.0` and install its dependencies with Bun. In these commands, `SDK_DIRECTORY` is the path to the local clone.

```sh
git clone --branch v1.5.0 https://github.com/agentclientprotocol/typescript-sdk.git SDK_DIRECTORY
bun install --cwd SDK_DIRECTORY --frozen-lockfile
```

From the Dart repository root, run the compatibility suite.

```sh
ACP_TYPESCRIPT_SDK_DIR=SDK_DIRECTORY dart test
```

The v1.5.0 suite covers TypeScript to Dart over stdio and WebSocket and both directions over HTTP with SSE. Set both environment variables to run the stable and compatibility suites together. [v1.5.0 transport stress report](typescript_v15_stress_report.md)
