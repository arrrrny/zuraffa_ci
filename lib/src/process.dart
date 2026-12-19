/// The one way this package spawns a subprocess.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cleanup.dart';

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
///
/// [timeout] bounds the whole run: when it elapses the child is killed and the
/// result carries the signal exit code, so a caller reads a timeout like any
/// other failure. While the child runs it is registered with the shared
/// [CleanupRegistry], so an abort (`SIGINT`/`SIGTERM`) kills it too instead of
/// leaking it; the registration is removed when the run settles.
Future<ProcessResult> processRun(
  String executable,
  List<String> arguments,
  String workingDirectory, {
  void Function(String line)? onLine,
  Duration? timeout,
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

  void killChild() => process.kill(ProcessSignal.sigterm);

  final cleanup = CleanupRegistry.instance;
  cleanup.register(killChild);
  final Timer? timeoutTimer = timeout == null
      ? null
      : Timer(timeout, killChild);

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
      // Scan for the two terminator code units and slice the record out with
      // substring: the old per-rune `String.fromCharCode` loop allocated one
      // String per character of a verbose log.
      var start = 0;
      for (var index = 0; index < chunk.length; index += 1) {
        final unit = chunk.codeUnitAt(index);
        if (unit == 0x0A && lastWasCarriageReturn) {
          lastWasCarriageReturn = false;
          start = index + 1;
        } else if (unit == 0x0D || unit == 0x0A) {
          pending.write(chunk.substring(start, index));
          onLine(pending.toString());
          pending.clear();
          lastWasCarriageReturn = unit == 0x0D;
          start = index + 1;
        } else {
          lastWasCarriageReturn = false;
        }
      }
      pending.write(chunk.substring(start));
    }
    if (pending.isNotEmpty) onLine?.call(pending.toString());
  }

  try {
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
  } finally {
    timeoutTimer?.cancel();
    cleanup.unregister(killChild);
  }
}
