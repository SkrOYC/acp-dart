/// Dart APIs for ACP v1 agents, clients, schemas, and transports.
///
/// [agent] and [client] register handlers on an app. [AgentSideConnection] and [ClientSideConnection] connect typed [Agent] and [Client] implementations. [Connection] exchanges raw JSON-RPC requests and notifications.
///
/// Supply an [AcpStream] from [ndJsonStream], [createHttpStream], or [createWebSocketStream]. Initialization exchanges the capabilities used to enable optional requests and updates.

library;

export 'src/acp.dart';

export 'src/schema.dart';
export 'src/schema_v15_client.dart';
export 'src/schema_v15_experimental.dart';
export 'src/rpc_unions.dart';
export 'src/protocol_version.dart';
export 'src/app.dart' hide agentTransportListened, connectAgentTransport;
export 'src/cookie_store.dart';
export 'src/http_stream.dart' show HttpStreamOptions, createHttpStream;
export 'src/websocket_stream.dart'
    show WebSocketStreamOptions, createWebSocketStream;
export 'src/http_server.dart'
    show AcpAgentFactory, AcpHttpServer, AcpHttpServerLimits;

export 'src/stream.dart' show AcpStream, ndJsonStream;
export 'src/stream_limits.dart'
    show AcpMessageTooLargeException, acpDefaultMaxMessageBytes;
