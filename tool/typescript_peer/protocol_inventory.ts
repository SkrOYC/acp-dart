import {
  AGENT_METHODS,
  CLIENT_METHODS,
  PROTOCOL_METHODS,
  PROTOCOL_VERSION,
} from "@agentclientprotocol/sdk";

process.stdout.write(
  `${JSON.stringify({
    protocolVersion: PROTOCOL_VERSION,
    agent: Object.values(AGENT_METHODS),
    client: Object.values(CLIENT_METHODS),
    protocol: Object.values(PROTOCOL_METHODS),
  })}\n`,
);
