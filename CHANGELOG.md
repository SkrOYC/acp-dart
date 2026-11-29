## 0.6.1

### Documentation

- Add a tutorial for running a first ACP session and prompt with the standard I/O example.
- Add editor-hover and API reference guidance for connection lifecycles, transport ownership, and stable protocol contracts, including elicitation, session configuration, and child-session updates.

### Changed

- Use null-aware collection entries for optional JSON-RPC fields and decoded audience roles.

### Fixed

- Report stdio demo failures with a nonzero exit status and display the JSON-RPC error code and message when available.

## 0.6.0

Targets stable ACP v1 and schema v1.35.0 from the official TypeScript SDK v2.12.0. [Reference SDK](https://github.com/agentclientprotocol/typescript-sdk/tree/v2.12.0)

### Added

- Add typed session system prompts for `session/new`, `session/load`, and `session/resume`. Use `SessionBuilder.withSystemPrompt` when the agent advertises support.
- Add typed subagent capabilities, state and session updates, and session references in tool-call content. Add a typed file path to Markdown plan updates.
- Serve `AgentApp` over HTTP with server-sent events (SSE) or WebSocket through `AcpHttpServer.bind`. Pass a shared `agent` or a per-connection `createAgent` factory.
- Add `RequestError.sessionNotFound` with `data.sessionId` and `stopWaitingOnCancel` for callers that want to stop waiting after sending `$/cancel_request`.
- Test both peer directions over stdio, HTTP with SSE, and WebSocket against the published TypeScript SDK v2.12.0. Keep the v1.5.0 compatibility suite. [TypeScript peer test setup](tool/README.md)

### Changed

- Accept omitted or `null` parameters for `logout` and `session/list`. Normalize explicit `null` lists in session and terminal requests.
- Reject `fs/read_text_file` requests when `line` or `limit` is outside the unsigned 32-bit integer range. When supplied, `terminal/create` `outputByteLimit` must be a nonnegative integer that fits in a Dart `int`. Invalid inputs return `-32602` when decoded by a request handler.
- Decode `session/set_config_option` requests with string values and missing or unrecognized type tags. The `boolean` tag requires a boolean value.
- Treat `-32002` from `session/close` or `session/delete` as success in the client app and typed client wrappers. The requested final state already holds.
- Require successful initialization before dispatching other requests when an `AgentApp` registers an initialize handler. `connectWith` ends when the peer closes while the operation is pending.
- Reject a JSON-RPC batch with one `-32600` response on NDJSON or WebSocket and continue processing messages. The HTTP server replies with `400 Bad Request` and a JSON-RPC error for a batch POST. The HTTP client skips batches in SSE events and continues reading the stream.
- Omit unset `args` and `env` in `terminal/create` requests. For an MCP stdio server, omit `type` or set it to `stdio`. Explicit `null` and unknown MCP server types are invalid.
- Manage `Acp-Connection-Id` and `Acp-Session-Id` inside the HTTP client. Values in `HttpStreamOptions.headers` for those two headers are ignored.
- Apply configurable incoming message and server buffering limits. Use `maxMessageBytes` and `AcpHttpServerLimits` to adapt the defaults to your deployment.
- Isolate request-scoped HTTP `POST` failures, session SSE conflicts, and session SSE end-of-stream errors so other sessions can continue.
- Subscribe to a child session's SSE stream when the HTTP client receives a `subagent_update` announcement.

### Fixed

- Advertise the `notices` capability under `session.notices` and decode it from that location. Use `ClientSessionCapabilities.notices` to configure it.
- Decode valid content and plan entries alongside malformed siblings. Treat invalid optional metadata and annotations according to the stable schema defaults.
- Retain valid initialization payloads, authentication methods, and elicitation forms when optional fields are malformed. Validate `requestedSchema` only in form mode and require its properties to be schema objects with a string `type`. Preserve opaque fields in custom elicitation modes.
- Run app-backed server connect handlers after the initialize reply, including with stream and context wrappers and delegated connections. Reject outbound agent messages that arrive ahead of the initialize reply. Close the network connection when the app closes its connection.
- Preserve the result or error from a `connectWith` operation that explicitly closes its own context.
- Include the method and error type or JSON-RPC code in notification failure diagnostics. These details are available without logging raw errors or message payloads.
- End active SSE responses cleanly during normal server teardown. Mark detached SSE sockets as nonpersistent so clients open a fresh connection for later HTTP requests.
- Reject awaited HTTP transport writes on fatal errors and after closure. Cancel in-flight writes and pending SSE opens before deleting the HTTP connection. Strip a UTF-8 byte order mark only at the start of an SSE stream.
- Pin compatible devenv modules and provide Bun in the development shell for the TypeScript peer suite.

### Compatibility

- The wire protocol version is `1`. Existing Dart connection classes, the `agentFactory` server option, and the earlier experimental v1 bindings remain available.
- If you implement or override `Connection.sendRequestWithCancellation`, `AppContext.request`, or `ActiveSession.prompt`, add the optional `stopWaitingOnCancel` named parameter with a default of `false`. If your implementation forwards the call, forward the parameter too.
- Use `ClientCapabilities(session: ClientSessionCapabilities(notices: ...))` in place of the deprecated top-level Dart `notices` argument.
- If you implement `AcpStream`, add `send` to support awaited writes. When wrapping both transport endpoints in an app-backed server, construct an `AcpStream` with `send: stream.send` to preserve awaited writes and startup ordering. The `AcpStream` constructor uses the writable sink by default.
- Use stdio or WebSocket for child-scoped updates to TypeScript SDK v2.12.0 clients. Its HTTP client opens child SSE streams from response session IDs.

## 0.5.0

### Breaking changes

- Remote JSON-RPC errors now complete request futures with `RequestError` instead of a raw JSON map. Catch `RequestError` and read its `code`, `message`, and `data` fields.
- `cancelPendingRequest` no longer rejects the pending request locally. It sends `$/cancel_request`, and the original request future stays pending until the peer replies or the connection closes. Use `sendRequestWithCancellation` when you have a cancellation future for a specific request.
- Configuration values now support both select strings and booleans. Check an option's `type` before reading `currentValue`; create boolean options with `type: 'boolean'`, a boolean value, and no select options. Tool-call `rawInput` and `rawOutput` can also contain any JSON value, so narrow them before treating them as maps.
- `ndJsonStream` now sends JSON-RPC parse or invalid-request errors for malformed nonempty input instead of silently dropping it.

### Added

- Track the ACP v1 method inventory from the official TypeScript SDK v1.5.0, including stable session lifecycle and elicitation methods and explicitly experimental provider, NES, document, MCP, plan, and compaction payloads.
- Provide app-style `agent()` and `client()` handler registration, connection contexts, session builders, session update queues, and request-scoped cancellation.
- Add HTTP with SSE and WebSocket client transports, an HTTP and WebSocket server adapter, and an in-memory affinity cookie store for Dart VM integrations.
- Add pinned upstream JSON fixtures, connected byte-stream tests, process and HTTP/WebSocket loopback tests, and an opt-in TypeScript-to-Dart interoperability test.
- Stress test real peers with Dart client to TypeScript server over HTTP/SSE and TypeScript client to Dart server over HTTP/SSE and WebSocket, including concurrent sessions, callbacks, errors, cancellation, and reconnects.

### Changed

- Reject pending requests when connections close and expose cooperative request-scoped cancellation to handlers.
- Decode boolean configuration options, resource content blocks, grouped options, terminal authentication fields, and every v1.5 session update discriminator through the public schema API.
- Keep `unstableListSessions` and `unstableResumeSession` as compatibility aliases while exposing stable `listSessions` and `resumeSession` methods.
- Replace README examples that used invalid Dart model fields with verified source examples and a v1.5 method matrix.

### Compatibility

- ACP v2 is outside this package's scope. The TypeScript SDK v1.5.0 marks provider, NES, document, MCP-over-ACP, plan, and compaction surfaces as experimental.
- `session/set_model` remains a Dart legacy extension and is absent from the TypeScript SDK v1.5.0 agent method inventory.
- HTTP, SSE, and WebSocket adapters in this release use `dart:io` and do not run in a browser.
- The WebSocket client can send stored affinity cookies, but it cannot store a cookie from an upgrade response because `dart:io` does not expose those headers.

## 0.4.0

### Added

- **Stable Method Support:** Added end-to-end support for `session/set_config_option` with typed request/response models and connection dispatch wiring.
- **Unstable Session Surface:** Added unstable support for `session/list`, `session/fork`, and `session/resume`, including typed schema models, capability models, and client/agent interface wiring.
- **Protocol Cancellation:** Added protocol-level `$/cancel_request` support with typed notifications and connection helpers to cancel pending outbound requests.
- **Schema/Model Coverage:** Expanded schema parity with session config option selector families, session capability objects, additional session update variants, and usage/cost payload models.
- **Typed Unions Expansion:** Extended request/response/notification union coverage to include newly supported session and protocol methods.
- **Maintainer Parity Process:** Added `parity_verification_checklist.md` for release-time parity verification.

### Changed

- **Extension Method Semantics:** `extMethod` and `extNotification` now preserve method names exactly as provided; callers must include protocol extension prefixes (for example, leading `_`) explicitly.
- **Request Error Mapping:** Validation-like failures now map to JSON-RPC `-32602` (`Invalid params`) and unexpected runtime failures map to sanitized `-32603` (`Internal error`) payloads.
- **NDJSON Stream Robustness:** `ndJsonStream` now skips malformed non-empty lines and continues processing valid messages, with optional `onParseError` diagnostics.
- **Documentation Accuracy:** README now uses an explicit stable/unstable/unsupported support matrix instead of broad completeness claims.
- **Release Notes Accuracy:** Corrected prior filesystem wording to avoid implying unsupported non-stable filesystem method families.

### Developer Experience

- **Reproducible Environment:** Added `devenv` configuration (`devenv.nix`, `devenv.yaml`, `devenv.lock`) for consistent local setup and CI-like workflows.
- **Regression Test Coverage:** Expanded ACP dispatch, schema round-trip, union mapping, extension, cancellation, and stream error-path test coverage.

### Compatibility Notes

- **Potentially Breaking:** Extension method name auto-prefixing behavior was removed; integrations relying on implicit `_` rewriting must update call sites.
- **Behavioral Change:** Malformed NDJSON lines no longer fail the stream by default; they are dropped unless handled through `onParseError`.
- **Behavioral Change:** Some failures previously surfaced as generic internal errors now return `Invalid params` when they are parameter/validation related.

## 0.3.0

- **Protocol Parity:** Rebuilt every data model to match the official ACP `schema.json`, including sessions, permissions, plans, content payloads, terminal updates, MCP server descriptors, and `_meta` envelopes; regenerated `schema.g.dart` to keep serialization in lock-step.
- **Client Operations Coverage:** Implemented ACP client request/response models for read/write text-file and terminal workflows, ensuring each request carries the appropriate `sessionId`, path fields, and limits, and aligned WaitForTerminalExit and related responses with nullable exit metadata.
- **Typed RPC Unions:** Introduced sealed Agent/Client request, response, and notification unions with exhaustive handling and constant tables; added comprehensive round-trip tests plus HTTP and SSE example flows that exercise the new types end-to-end.
- **Converters & Utilities:** Harmonized converters for session updates, MCP servers, permission requests, and tool-call content, removing non-spec variants while preserving forward-compatible `Unknown*` fallbacks.
- **Stability Fixes:** Corrected numerous spec mismatches (capability flags, optionality, naming, prompt payloads) and tightened serialization behaviors to prevent regressions.
- **Docs & Testing:** Updated research notes, tracked schema alignment in `schema_alignment_checklist.md`, refreshed examples, and broadened test coverage to guard the new behavior.

## 0.2.0

- **Fix:** Resolved critical bug in NDJSON stream handling (`lib/src/stream.dart`) that caused communication failures due to incorrect UTF-8 and line splitting logic.
- **Fix:** Corrected `InitializeRequest` and `InitializeResponse` to properly handle numeric `protocolVersion` and use `clientCapabilities` key, resolving initialization errors with ACP backends.
- **Feature:** Added unstable `Agent.setSessionModel` method for feature parity with the latest ACP TypeScript SDK.

## 0.1.0

- Initial release of the `acp_dart` package.
- Implements the core functionality of the Agent-Client Protocol (ACP).
