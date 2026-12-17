/// The one way this package spawns a subprocess.
library;

import 'dart:convert';
import 'dart:io';

/// Runs [executable] with [arguments] in [workingDirectory] to completion.
///
/// The default `ProcessStep` of the coverage gate, the workspace command and
/// the publish check: each used to carry its own identical private copy.
///
/// With [onLine] every complete line of the child's stdout and stderr is
/// handed to it as it arrives, while the full output is still collected into
/// the returned [ProcessResult] for the callers that quote a failure tail.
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
    await for (final chunk in stream.transform(
      const Utf8Decoder(allowMalformed: true),
    )) {
      collected.write(chunk);
      pending.write(chunk);
      var text = pending.toString();
      var newline = text.indexOf('\n');
      while (newline != -1) {
        onLine?.call(text.substring(0, newline));
        text = text.substring(newline + 1);
        newline = text.indexOf('\n');
      }
      pending
        ..clear()
        ..write(text);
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
