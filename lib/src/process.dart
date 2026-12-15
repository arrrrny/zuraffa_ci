/// The one way this package spawns a subprocess.
library;

import 'dart:io';

/// Runs [executable] with [arguments] in [workingDirectory] to completion.
///
/// The default `ProcessStep` of the coverage gate, the workspace command and
/// the publish check: each used to carry its own identical private copy.
Future<ProcessResult> processRun(
  String executable,
  List<String> arguments,
  String workingDirectory,
) =>
    Process.run(executable, arguments, workingDirectory: workingDirectory);
