/// The one way this package spawns a subprocess.
library;

import 'dart:convert';
import 'dart:io';

/// Runs [executable] with [arguments] in [workingDirectory] to completion.
///
/// The default `ProcessStep` of the coverage gate, the workspace command and
/// the publish check: each used to carry its own identical private copy.
///
/// With [onLine] every complete record of the child's stdout and stderr is
/// handed to it as it arrives, while the full output is still collected into
/// the returned [ProcessResult] for the callers that quote a failure tail.
///
/// A record ends at `\r` or `\n`: the test runner rewrites its counters in
/// place with `\r`, so a parser that waits for `\n` sees nothing until the
/// suite finishes. A `\r\n` pair is one terminator, and a multi-byte UTF-8
/// character split across two reads is decoded whole, never as two marks.
Future<ProcessResult> processRun(
  String executable,
  List<String> arguments,
  String workingDirectory, {
  void Function(String line)? onLine,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
  );
  // `Process.run` hands the child EOF on stdin; `Process.start` leaves the
  // pipe open, so a child that reads stdin would block forever. Nothing here
  // feeds it, so close it before pumping the output.
  await process.stdin.close();
  final stdoutBuffer = StringBuffer();
  final stderrBuffer = StringBuffer();

  Future<void> pump(Stream<List<int>> stream, StringBuffer collected) async {
    final pending = StringBuffer();
    // The previous character was a `\r`: the `\n` of a `\r\n` pair is the
    // same terminator, not a second empty record (even across two reads).
    var lastWasCarriageReturn = false;
    await for (final chunk in stream.transform(
      const Utf8Decoder(allowMalformed: true),
    )) {
      collected.write(chunk);
      if (onLine == null) continue;
      for (final rune in chunk.runes) {
        final character = String.fromCharCode(rune);
        if (character == '\n' && lastWasCarriageReturn) {
          lastWasCarriageReturn = false;
          continue;
        }
        if (character == '\r' || character == '\n') {
          onLine(pending.toString());
          pending.clear();
          lastWasCarriageReturn = character == '\r';
          continue;
        }
        lastWasCarriageReturn = false;
        pending.write(character);
      }
    }
    if (pending.isNotEmpty) onLine?.call(pending.toString());
  }

  await Future.wait(<Future<void>>[
    pump(process.stdout, stdoutBuffer),
    pump(process.stderr, stderrBuffer),
  ]);
  final exitCode = await process.exitCode;
  return ProcessResult(
    process.pid,
    exitCode,
    stdoutBuffer.toString(),
    stderrBuffer.toString(),
  );
}
