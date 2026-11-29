# TypeScript SDK v1.5.0 wire fixtures

These fixtures use `schema/schema.json` from TypeScript SDK tag `v1.5.0`, commit `f1ba3a935df42efb4455be9b62c76b06610aaf50`. The upstream tests `src/acp.test.ts`, `src/stream.test.ts`, and `src/schema-deserialize.test.ts` document the behavior. [TypeScript SDK source](https://github.com/agentclientprotocol/typescript-sdk/tree/f1ba3a935df42efb4455be9b62c76b06610aaf50)

The JSON files represent ACP v1 wire payloads. Files prefixed `experimental_` cover experimental Model Context Protocol (MCP) proxy methods. `schema_variants.json` includes stable payloads, custom and invalid inputs, and session updates marked unstable in the pinned schema, including plan updates, notices, and compaction updates. [Schema variant sources](schema_variants_source.md)
