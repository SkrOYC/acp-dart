import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:acp_dart/acp_dart.dart';
import 'package:test/test.dart';

import 'typescript_peer_configuration.dart';

const _timeout = Duration(seconds: 10);

class _LifecycleFixture {
  final connections = <AppContext>[];
  final holdEntered = Completer<void>();
  final holdCancelled = Completer<void>();
  int agentsCreated = 0;
  int greetings = 0;
  final bool sendSubagents;

  _LifecycleFixture({required this.sendSubagents});

  AgentApp createAgent() {
    agentsCreated++;
    return agent()
        .onConnect((context) async {
          connections.add(context);
          await context.notify('_interop/startup', {'phase': 'starting'});
          final reply = await context.request<Map<String, dynamic>>(
            '_interop/greet',
            params: {'message': 'hello from Dart'},
          );
          if (reply['message'] != 'hello from TypeScript') {
            throw StateError('Unexpected greeting response');
          }
          greetings++;
          await context.notify('_interop/ready', {'phase': 'ready'});
        })
        .onRequest('initialize', (params, _) {
          final request = InitializeRequest.fromJson(
            params as Map<String, dynamic>,
          );
          if (sendSubagents && request.clientCapabilities?.subagents == null) {
            throw StateError('Peer must advertise subagent support');
          }
          return InitializeResponse(protocolVersion: acpProtocolVersion);
        })
        .onRequest(
          'session/new',
          (_, _) => NewSessionResponse(sessionId: 'parent-session'),
        )
        .onRequest('session/prompt', (params, context) async {
          final request = PromptRequest.fromJson(
            params as Map<String, dynamic>,
          );
          if (sendSubagents) {
            await context.notify(
              'session/update',
              SessionNotification(
                sessionId: request.sessionId,
                update: SubagentUpdate(sessionId: 'child-session'),
              ),
            );
            await context.notify(
              'session/update',
              SessionNotification(
                sessionId: 'child-session',
                update: AgentMessageChunkSessionUpdate(
                  content: TextContentBlock(text: 'child-scoped update'),
                ),
              ),
            );
          }
          return PromptResponse(stopReason: StopReason.endTurn);
        })
        .onRequest('_interop/hold', (_, context) async {
          final cancelled = context.cancelled;
          if (cancelled == null) {
            throw StateError('Request did not expose a cancellation signal');
          }
          holdEntered.complete();
          await cancelled;
          holdCancelled.complete();
          return <String, dynamic>{};
        });
  }
}

Future<({Future<int> exitCode, Future<String> output})> _startPeer(
  Uri endpoint,
  String operation,
) async {
  final process = await Process.start('bun', [
    'run',
    'tool/typescript_peer/app_server_client.ts',
    endpoint.toString(),
    operation,
  ]);
  final output = Future.wait([
    process.stdout.transform(utf8.decoder).join(),
    process.stderr.transform(utf8.decoder).join(),
  ]).then((output) => output.join());
  addTearDown(() async {
    process.kill();
    await process.exitCode;
  });
  return (exitCode: process.exitCode, output: output);
}

void main() {
  for (final factory in [false, true]) {
    for (final websocket in [false, true]) {
      final transport = websocket ? 'WebSocket' : 'HTTP/SSE';
      final constructor = factory ? 'createAgent' : 'agent';
      test(
        'TypeScript 2.12.0 verifies startup traffic and closure for Dart '
        'bind($constructor:) over $transport',
        () async {
          final fixture = _LifecycleFixture(sendSubagents: websocket);
          final server = await AcpHttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
            agent: factory ? null : fixture.createAgent(),
            createAgent: factory ? fixture.createAgent : null,
          );
          addTearDown(server.close);
          final endpoint = Uri(
            scheme: websocket ? 'ws' : 'http',
            host: server.address.address,
            port: server.port,
            path: '/acp',
          );

          final first = await _startPeer(endpoint, 'close-peer');
          expect(
            await first.exitCode.timeout(_timeout),
            0,
            reason: await first.output,
          );
          expect(fixture.connections, hasLength(1));
          await fixture.connections.single.closed.timeout(_timeout);

          final second = await _startPeer(endpoint, 'wait-for-close');
          final holding = await Future.any([
            fixture.holdEntered.future.then((_) => true),
            second.exitCode.then((_) => false),
          ]).timeout(_timeout);
          if (!holding) {
            fail('Peer stopped before requesting hold: ${await second.output}');
          }
          expect(fixture.connections, hasLength(2));
          final context = fixture.connections.last;
          context.close();
          expect(
            await second.exitCode.timeout(_timeout),
            0,
            reason: await second.output,
          );
          await fixture.holdCancelled.future.timeout(_timeout);
          expect(fixture.greetings, 2);
          expect(fixture.agentsCreated, factory ? 2 : 1);
        },
        skip: publishedTypeScriptPeer.skipReason,
        timeout: const Timeout(Duration(seconds: 35)),
      );
    }
  }
}
