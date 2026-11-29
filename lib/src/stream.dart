import 'dart:async';
import 'dart:convert';

import 'stream_limits.dart';

/// A bidirectional stream of ACP messages.
class AcpStream {
  // External implementations do not inherit private instance fields.
  static final _sendCallbacks =
      Expando<Future<void> Function(Map<String, dynamic>)>();

  /// Incoming decoded JSON-RPC objects. A [Connection] subscribes to this stream and closes on an error or end of stream.
  final Stream<Map<String, dynamic>> readable;

  /// Sink for outgoing JSON-RPC objects. Streamable HTTP and WebSocket adapters dispose their connection when this sink closes.
  final StreamSink<Map<String, dynamic>> writable;

  /// Pairs incoming and outgoing message endpoints. A supplied [send] callback handles awaited writes. Without it, [AcpStream.send] enqueues messages directly in [writable].
  AcpStream({
    required this.readable,
    required this.writable,
    Future<void> Function(Map<String, dynamic>)? send,
  }) {
    if (send != null) _sendCallbacks[this] = send;
  }

  /// Sends a JSON-RPC object through the configured sender. Without a custom sender, the future completes after adding the message to [writable].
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
/// With [maxLineBytes], oversized lines are discarded and the optional [onParseError] receives an empty line. Otherwise, exceeding [maxMessageBytes] fails the read stream. Both limits count bytes.
///
/// Malformed JSON returns a JSON-RPC parse error. Closing the writable sink closes [output].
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
          'error': {'code': code, 'message': message, 'data': ?data},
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
