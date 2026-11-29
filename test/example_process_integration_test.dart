import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test(
    'example agent and client complete a prompt in separate Dart processes',
    () async {
      final result = await _runExampleClient(permissionChoice: '1');

      expect(result.exitCode, 0);
      expect(result.stderr, isNot(contains('[Client] Error:')));
      expect(result.stdout, contains('Agent completed with stop reason'));
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'example client reports a JSON-RPC error when permission input closes',
    () async {
      final result = await _runExampleClient();

      expect(result.stdout, contains('Choose an option'));
      expect(result.stderr, contains('[Client] Error: -32603 Internal error'));
      expect(result.exitCode, 1);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );
}

Future<({int exitCode, String stdout, String stderr})> _runExampleClient({
  String? permissionChoice,
}) async {
  final process = await Process.start(Platform.resolvedExecutable, [
    'run',
    'example/client.dart',
  ]);
  final stdout = process.stdout.transform(utf8.decoder).join();
  final stderr = process.stderr.transform(utf8.decoder).join();

  if (permissionChoice != null) {
    process.stdin.writeln(permissionChoice);
    await process.stdin.flush();
  }
  await process.stdin.close();

  final exitCode = await process.exitCode.timeout(
    const Duration(seconds: 30),
    onTimeout: () {
      process.kill();
      throw StateError('Example process did not finish');
    },
  );
  return (exitCode: exitCode, stdout: await stdout, stderr: await stderr);
}
