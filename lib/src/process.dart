/// The one way this package spawns a subprocess.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cleanup.dart';
import 'runner/step_process.dart' show abortGracePeriod;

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
/// [timeout] bounds the whole run: when it elapses the child is asked to stop
/// with `SIGTERM`, and `SIGKILL` follows after [abortGracePeriod], so a child
/// that traps or ignores the first signal cannot outlive the bound. A
/// grandchild that inherited the output pipes does not unbind the run either:
/// once the escalation is spent the run settles with the child's exit code and
/// the output collected so far. The result carries the signal exit code, so a
/// caller reads a timeout like any other failure. While the child runs it is
/// registered with the shared [CleanupRegistry], so an abort
/// (`SIGINT`/`SIGTERM`) kills it too instead of leaking it; the registration
/// is removed when the run settles.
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

  // The child is gone once its exit code is in. The kill path reads this flag
  // so it never escalates on a pid that already exited (and could be reused).
  var exited = false;
  final exit = process.exitCode.then((code) {
    exited = true;
    return code;
  });

  // SIGTERM is a request: a child with a cleanup handler needs a moment to
  // honour it, and one that traps or ignores it must still not outlive the
  // bound. The grace window is the abort path's, and the escalation ends in
  // the uncatchable signal.
  final escalated = Completer<void>();
  Timer? escalateTimer;
  void terminate() {
    process.kill(ProcessSignal.sigterm);
    escalateTimer ??= Timer(abortGracePeriod, () {
      if (!exited) process.kill(ProcessSignal.sigkill);
      if (!escalated.isCompleted) escalated.complete();
    });
  }

  final cleanup = CleanupRegistry.instance;
  cleanup.register(terminate);
  final Timer? timeoutTimer = timeout == null
      ? null
      : Timer(timeout, terminate);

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

  final pumps = Future.wait(<Future<void>>[
    pump(process.stdout, stdoutBuffer),
    pump(process.stderr, stderrBuffer),
  ]);
  // The race below can leave this future without a listener; a stream error
  // after the run was unbound must not surface as an unhandled async error.
  unawaited(pumps.then((_) {}, onError: (Object _) {}));

  try {
    // A grandchild can inherit the output pipes and keep them open after the
    // child itself is dead: the escalation, not EOF, ends the wait.
    await Future.any(<Future<void>>[pumps, escalated.future]);
    final exitCode = await exit;
    return ProcessResult(
      process.pid,
      exitCode,
      stdoutBuffer.toString(),
      stderrBuffer.toString(),
    );
  } finally {
    timeoutTimer?.cancel();
    escalateTimer?.cancel();
    cleanup.unregister(terminate);
  }
}
