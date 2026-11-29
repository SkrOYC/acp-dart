# ACP Dart

A Dart SDK for the [Agent Client Protocol (ACP)](https://agentclientprotocol.com/). It lets Dart agents and clients exchange JSON-RPC messages over newline-delimited JSON (NDJSON), HTTP with server-sent events (SSE), and WebSocket streams.

Version 0.6.0 targets stable ACP v1 and schema v1.35.0, as shipped by the default entry point of the official TypeScript SDK v2.12.0. Use `acpProtocolVersion` (`1`) when you initialize a connection. [TypeScript SDK v2.12.0](https://github.com/agentclientprotocol/typescript-sdk/tree/v2.12.0)

## Install and run an example

Add the package to a project that runs on the Dart VM with SDK `>=3.9.2 <4.0.0`.

```sh
dart pub add "acp_dart:^0.6.0"
```

To run the examples from a source checkout, install dependencies and start the client.

```sh
dart pub get
dart run example/client.dart
```

The client starts `example/agent.dart` as a subprocess. Enter a number when it requests permission. The example exchanges initialization, session, prompt, update, and permission messages. It simulates agent work, file operations, and terminal commands. [Example agent](example/agent.dart) · [Example client](example/client.dart)

## Choose an API

| API | Use it for |
| --- | --- |
| `agent()` and `client()` | Register request and notification handlers, then connect to an `AcpStream`. `connectWith` closes the connection after its callback completes. |
| `AgentSideConnection` and `ClientSideConnection` | Implement the v1 `Agent` or `Client` interface with typed method wrappers. |
| `Connection` | Exchange lower-level JSON-RPC requests and notifications. Use `RequestContext` to observe request-scoped cancellation. |
| `SessionBuilder` and `ActiveSession` | Create a session, send prompts, and consume updates or stop messages from a client app. |

Import `package:acp_dart/acp_dart.dart`. To connect to a child process, pass `ndJsonStream(process.stdout, process.stdin)` to `client().connectWith(...)` or `ClientSideConnection`. Use `onRequestParsed` and `onNotificationParsed` to register app handlers with typed payload decoders.

When an `AgentApp` registers an `initialize` handler, the handler must succeed on each connection before the app dispatches other requests. If a peer closes during `connectWith`, the pending call completes with the connection error.

## Protocol coverage

Stable methods have typed Dart payload models and connection dispatch. [Stable ACP v1 method inventory](https://github.com/agentclientprotocol/typescript-sdk/blob/v2.12.0/schema/v1/meta.json)

| Direction | Stable methods |
| --- | --- |
| Client to agent | `initialize`, `authenticate`, `logout`, `session/new`, `session/load`, `session/list`, `session/delete`, `session/resume`, `session/close`, `session/set_mode`, `session/set_config_option`, `session/prompt`, `session/cancel` |
| Agent to client | `session/request_permission`, `session/update`, `fs/read_text_file`, `fs/write_text_file`, `terminal/create`, `terminal/output`, `terminal/wait_for_exit`, `terminal/kill`, `terminal/release`, `elicitation/create`, `elicitation/complete` |
| Either direction | `$/cancel_request` |

Use the negotiated capabilities before sending capability-gated payloads.

- Check the agent's `sessionCapabilities.systemPrompt` before sending a `SystemPrompt` with text content in `session/new`, `session/load`, or `session/resume`. This capability enables `append`. Check `sessionCapabilities.systemPrompt.mode.override` before requesting `override`. For an app client, use `SessionBuilder.withSystemPrompt` when creating a session.
- Advertise `ClientCapabilities.subagents` to receive typed subagent state and session messages, plus tool-call content that references another session.
- Advertise `ClientCapabilities.plan` to receive `plan_update` and `plan_removed`. Use `V15PlanMarkdown.path` to attach an absolute file path to a Markdown plan.
- Advertise `ClientSessionCapabilities.notices` through `ClientCapabilities.session` to receive `notice` updates. Check that the client advertised this capability before sending a notice.

Unknown session-update variants retain their raw JSON. Dart also retains `session/set_model`, the `unstableListSessions` and `unstableResumeSession` aliases, and earlier experimental v1 bindings for compatibility. Use `listSessions` and `resumeSession` for stable session operations. [0.5.0 compatibility API](https://github.com/SkrOYC/acp-dart/tree/v0.5.0#protocol-coverage)

## Transports

`ndJsonStream` connects byte streams, including process stdin and stdout. It accepts a final line without a newline and sends JSON-RPC parse errors for malformed nonempty lines. ACP v1 exchanges individual JSON-RPC messages. The NDJSON and WebSocket adapters answer an incoming batch with one `-32600` error, then continue processing messages.

`createHttpStream` opens a Streamable HTTP client with connection and session SSE streams. `createWebSocketStream` opens a WebSocket client. `AcpHttpServer.bind` hosts both transports on the Dart VM. Pass an `AgentApp` as `agent`, a per-connection app factory as `createAgent`, or an `AcpAgentFactory` as `agentFactory`.

The HTTP client skips JSON-RPC batch events in SSE streams. It manages `Acp-Connection-Id` and `Acp-Session-Id` as it opens the connection and routes session messages.

On the server, `onConnect` handlers start after the initialize reply. If your `AgentApp.connect` override wraps the stream, pass `send: stream.send` to the wrapper to preserve awaited writes and the server startup gate.

Incoming NDJSON lines, HTTP client messages, and WebSocket client messages have a default size limit of 32 MiB. Set `maxMessageBytes` to change the limit. Dart checks WebSocket messages after reassembly. For NDJSON, set `maxLineBytes` to discard oversized lines and continue.

`AcpHttpServerLimits` configures the server's request sizes and per-connection buffering. The default HTTP `POST` body limit is 16 MiB. The default backpressure threshold for queued HTTP output is 64 MiB per connection. Await `notify` and other app sends to let the server pause the producer. Request-scoped HTTP `POST` failures, session SSE conflicts, and session SSE end-of-stream errors reject affected requests. Other sessions on the same connection can continue.

The Dart HTTP client opens a child session SSE stream when it receives a parent `subagent_update` announcement. TypeScript SDK v2.12.0 opens session SSE streams from response session IDs, so its HTTP client can miss child-scoped updates after an announcement. Use stdio or WebSocket to receive those updates with that TypeScript version. [TypeScript HTTP session subscription](https://github.com/agentclientprotocol/typescript-sdk/blob/v2.12.0/src/transports/http-stream.ts#L504-L516)

Use `AcpCookieStore` to share affinity cookies across client transports. `MemoryAcpCookieStore` stores cookies in memory. The Dart VM WebSocket adapter can send stored cookies. Only HTTP responses supply cookies to the store.

## Errors and cancellation

Failed JSON-RPC requests complete with `RequestError`, which exposes the protocol code, message, and optional data. In a request handler, throw `RequestError.sessionNotFound(sessionId)` for an unknown or inactive session. The client app and typed client wrappers treat this result as success for `session/close` and `session/delete`. Closing a connection rejects pending requests.

`sendRequestWithCancellation` sends `$/cancel_request` when its cancellation future completes. By default, the caller waits for the peer's reply. Set `stopWaitingOnCancel: true` to complete locally with `-32800` and discard the eventual reply. `AppContext.request` and `ActiveSession.prompt` offer the same option. Incoming handlers can observe cancellation through `RequestContext`. Use `session/cancel` to stop a session turn.

## Verify the package

Run analysis and the Dart test suite from the repository root. If you use Nix, load the repository's Dart and Bun toolchain with `devenv shell`. The environment requires devenv 2.4.0 or later.

```sh
dart analyze
dart test
```

If you edit serializable models, regenerate serializers before testing.

```sh
dart run build_runner build --delete-conflicting-outputs
dart test
```

The tests cover model serialization, connected byte streams, subprocesses, and loopback HTTP and WebSocket connections. The opt-in peer suite uses the published TypeScript SDK v2.12.0 and retains a v1.5.0 compatibility run. [TypeScript peer test setup](tool/README.md) · [Parity verification checklist](parity_verification_checklist.md)

## License

MIT. See [LICENSE](LICENSE).
