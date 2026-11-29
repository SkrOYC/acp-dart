# ACP parity verification checklist

Use this checklist before publishing a package release. The reference for the 0.6 series is stable ACP v1, schema v1.35.0. [TypeScript SDK v2.12.0](https://github.com/agentclientprotocol/typescript-sdk/tree/v2.12.0)

## Verify methods and payloads

- Compare the Dart method lists with the pinned SDK's stable v1 inventory. Verify dispatch, typed payloads, and a connected test for each stable method. [Upstream stable v1 method inventory](https://github.com/agentclientprotocol/typescript-sdk/blob/v2.12.0/schema/v1/meta.json)
- Exercise required and optional fields, metadata, discriminators, null handling, and JSON-RPC errors. Include configuration options, tool calls, permissions, elicitation, and session updates.
- Verify capability-gated system prompts, subagent state and tool references, plans, and notices in connected flows.
- Verify initialization, session lifecycle, prompt updates, client callbacks, both cancellation methods, and the effect of closing the connection.
- Regenerate `lib/src/schema.g.dart` after changes to serializable models.

## Verify transports and peers

- Run the connected byte-stream, subprocess, and HTTP and WebSocket loopback tests.
- Exercise message bounds, malformed inputs, connection and session routing, affinity cookies, request failures, session stream failure isolation, and reconnects.
- Run the published TypeScript SDK v2.12.0 peer suite and the v1.5.0 compatibility suite. Record the SDK versions and test results in the release review. [TypeScript peer test setup](tool/README.md)

## Verify release metadata

- Check that `pubspec.yaml`, the README installation command, and the top changelog entry use the same package version.
- Check that the README support matrix, examples, and transport limits match the code. Call out behavior changes, compatibility APIs, and experimental methods in the changelog.
- Run the following commands from the repository root. Start `devenv shell` to use the pinned development toolchain. Set the peer test environment variables to include both TypeScript SDK versions.

```sh
dart run build_runner build --delete-conflicting-outputs
dart format --output=none --set-exit-if-changed lib test example bin
dart analyze
dart test
dart pub publish --dry-run
```
