import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'typescript_peer_configuration.dart';

void main() {
  for (final peer in typeScriptPeers) {
    _registerPeerTests(peer);
  }
}

void _registerPeerTests(TypeScriptPeer peer) {
  test(
    'official TypeScript ${peer.version} client completes ACP over Dart stdio agent',
    () async {
      final root = Directory.current.absolute.path;
      final process = await Process.start(
        'bun',
        ['run', 'tool/typescript_v15_interop.ts'],
        environment: {
          ...Platform.environment,
          'ACP_DART_ROOT': root,
          ...peer.environment,
        },
      );
      final stdout = process.stdout.transform(utf8.decoder).join();
      final stderr = process.stderr.transform(utf8.decoder).join();
      late final int exitCode;
      try {
        exitCode = await process.exitCode.timeout(const Duration(seconds: 45));
      } on TimeoutException {
        process.kill(ProcessSignal.sigterm);
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
        }
        throw StateError(
          'TypeScript ${peer.version} interop process timed out',
        );
      }

      expect(exitCode, 0, reason: await stderr);
      final output = await stdout;
      expect(output, contains('"protocolVersion":1'));
      final result = jsonDecode(output) as Map<String, dynamic>;
      expect(result['permissionRequests'], greaterThanOrEqualTo(1));
      expect(result['stopReason'], 'end_turn');
      expect(result['sessionCancelStopReason'], 'cancelled');
      expect(result['cancellationNotifications'], 1);
      expect(result['cancellationStopReason'], anyOf('cancelled', 'end_turn'));
      final stderrLines = (await stderr)
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList();
      expect(
        stderrLines,
        anyOf(isEmpty, equals(['Got response to unknown request null'])),
      );
    },
    skip: peer.skipReason,
    timeout: const Timeout(Duration(seconds: 55)),
  );
}
