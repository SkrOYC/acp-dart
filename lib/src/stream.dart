import 'dart:async';
import 'dart:convert';

import 'stream_limits.dart';

/// A bidirectional stream of ACP messages.
class AcpStream {
  // External implementations do not inherit private instance fields.
  static final _sendCallbacks =
      Expando<Future<void> Function(Map<String, dynamic>)>();

  final Stream<Map<String, dynamic>> readable;
  final StreamSink<Map<String, dynamic>> writable;

  AcpStream({
    required this.readable,
    required this.writable,
    Future<void> Function(Map<String, dynamic>)? send,
  }) {
    if (send != null) _sendCallbacks[this] = send;
  }

  /// Writes a message, waiting for transport capacity when supported.
  Future<void> send(Map<String, dynamic> message) async {
    final send = _sendCallbacks[this];
    if (send == null) {
      writable.add(message);
    } else {
      await send(message);
    }
  }
}

// Tear-offs from the same receiver and method compare equal.
bool forwardsAcpSend(AcpStream stream, AcpStream transport) =>
    AcpStream._sendCallbacks[stream] == transport.send;

/// Creates an ACP stream over newline-delimited JSON byte streams.
///
/// [maxMessageBytes] bounds an incoming line and fails the stream when exceeded.
/// Set [maxLineBytes] to discard oversized lines and continue, with an optional
/// [onParseError] callback. Omit [maxLineBytes] to use the default message limit.
AcpStream ndJsonStream(
  Stream<List<int>> input,
  StreamSink<List<int>> output, {
  void Function(String line, Object error)? onParseError,
  int? maxLineBytes,
  int maxMessageBytes = acpDefaultMaxMessageBytes,
}) {
  validateMessageLimit(maxMessageBytes);
  if (maxLineBytes != null) validateMessageLimit(maxLineBytes, 'maxLineBytes');

  void protocolError(int code, String message, [Object? data]) {
    output.add(
      utf8.encode(
        '${jsonEncode({
          'jsonrpc': '2.0',
          'id': null,
          'error': {'code': code, 'message': message, if (data != null) 'data': data},
        })}\n',
      ),
    );
  }

  Stream<Map<String, dynamic>> read() async* {
    final lines = readBoundedAcpLines(
      input,
      maxLineBytes ?? maxMessageBytes,
      onOverlongLine: maxLineBytes == null
          ? null
          : () => onParseError?.call(
              '',
              const FormatException('NDJSON line exceeds maxLineBytes'),
            ),
    );
    await for (final bytes in lines) {
      var line = '';
      try {
        line = utf8.decode(bytes).trim();
        if (line.isEmpty) continue;
        final decoded = jsonDecode(line);
        if (decoded is Map<String, dynamic>) {
          yield decoded;
        } else if (decoded is List) {
          protocolError(
            -32600,
            'Invalid request: JSON-RPC batches are not supported',
          );
        } else {
          onParseError?.call(
            line,
            const FormatException('Expected JSON object'),
          );
          protocolError(-32600, 'Invalid request', decoded);
        }
      } on FormatException catch (error) {
        onParseError?.call(line, error);
        protocolError(-32700, 'Parse error');
      }
    }
  }

  final writableController = StreamController<Map<String, dynamic>>();
  writableController.stream.listen(
    (message) => output.add(utf8.encode('${jsonEncode(message)}\n')),
    onError: (Object error, StackTrace stackTrace) =>
        output.addError(error, stackTrace),
    onDone: output.close,
  );

  return AcpStream(readable: read(), writable: writableController.sink);
}
