import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// Default size limit for a received ACP message, in bytes.
const acpDefaultMaxMessageBytes = 32 * 1024 * 1024;

/// A received ACP message exceeded the configured byte limit.
class AcpMessageTooLargeException implements Exception {
  /// The configured limit in bytes, which can be smaller than the actual message size.
  final int maxMessageBytes;

  const AcpMessageTooLargeException(this.maxMessageBytes);

  @override
  String toString() =>
      'Incoming ACP data exceeds the configured $maxMessageBytes byte limit';
}

void validateMessageLimit(int value, [String name = 'maxMessageBytes']) {
  if (value < 1) throw ArgumentError.value(value, name, 'Must be positive');
}

int acpUtf8ByteLength(String text) {
  var size = 0;
  for (final rune in text.runes) {
    size += switch (rune) {
      < 0x80 => 1,
      < 0x800 => 2,
      < 0x10000 => 3,
      _ => 4,
    };
  }
  return size;
}

Future<String> readBoundedAcpText(
  Stream<List<int>> input,
  int limit, {
  bool truncate = false,
}) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in input) {
    final remaining = limit - bytes.length;
    if (chunk.length > remaining) {
      if (!truncate) throw AcpMessageTooLargeException(limit);
      bytes.add(chunk.sublist(0, remaining));
      break;
    }
    bytes.add(chunk);
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: truncate);
}

/// Splits LF or CRLF lines, and optionally accepts bare CR line endings.
Stream<Uint8List> readBoundedAcpLines(
  Stream<List<int>> input,
  int limit, {
  bool splitOnCarriageReturn = false,
  void Function()? onOverlongLine,
}) async* {
  const lf = 10;
  const cr = 13;
  final pending = BytesBuilder(copy: false);
  var lastByte = -1;
  var afterCr = false;
  var dropping = false;

  void append(List<int> chunk, int start, int end) {
    if (dropping || start == end) return;
    lastByte = chunk[end - 1];
    final size = pending.length + end - start - (lastByte == cr ? 1 : 0);
    if (size > limit) {
      if (onOverlongLine == null) throw AcpMessageTooLargeException(limit);
      dropping = true;
      pending.clear();
      return;
    }
    pending.add(chunk.sublist(start, end));
  }

  Uint8List takeLine() {
    final bytes = pending.takeBytes();
    final trim = lastByte == cr && bytes.isNotEmpty;
    lastByte = -1;
    return trim ? Uint8List.sublistView(bytes, 0, bytes.length - 1) : bytes;
  }

  await for (final chunk in input) {
    var start = 0;
    for (var index = 0; index < chunk.length; index++) {
      final byte = chunk[index];
      if (afterCr) {
        afterCr = false;
        if (byte == lf) {
          start = index + 1;
          continue;
        }
      }
      if (byte != lf && !(splitOnCarriageReturn && byte == cr)) continue;
      append(chunk, start, index);
      if (dropping) {
        onOverlongLine?.call();
        dropping = false;
      } else {
        yield takeLine();
      }
      afterCr = byte == cr;
      start = index + 1;
    }
    append(chunk, start, chunk.length);
  }
  if (dropping) {
    onOverlongLine?.call();
  } else if (pending.isNotEmpty) {
    yield takeLine();
  }
}
