/// The bounded process runner the train shares: the process-group argv
/// decision, the PATH-resolved step start, and the output-draining runner
/// that kills a step's whole group at its deadline.
part of '../train_runner.dart';

/// The `timeout` convention exit code: the deadline fired and the step died.
const int _timeoutExit = 124;

/// Whether this host has `setsid`, which starts a step in its own process
/// group so a deadline can take its whole tree down, not just the direct
/// child.
final bool _hasSetsid = () {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>['setsid']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();

/// Whether [name] resolves on this host's PATH.
String? _which(String name) {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>[name]).exitCode == 0 ? name : null;
  } on ProcessException {
    return null;
  }
}

/// Builds the argv that starts [executable] with [arguments] in its own
/// process group, so a deadline can take the whole tree down, and whether the
/// child leads a group (kill the group on timeout rather than the bare pid).
/// Pure: the host probes arrive as arguments so the decision is testable
/// without touching PATH or Platform. Null means the host has no mechanism and
/// the step runs ungrouped, so the timeout then kills only the direct child.
///
/// `setsid` covers the hosts that ship it. macOS alone ships neither `setsid`
/// nor a process-group API in dart:io, so a `python3` setpgid helper stands
/// in when present — but `os.setpgid` is Unix-only, so on Windows the helper
/// is never used and the step runs ungrouped (the pre-fix behavior).
({List<String> command, bool killGroup})? buildGroupCommand({
  required bool hasSetsid,
  required bool isWindows,
  required String? python3,
  required String executable,
  required List<String> arguments,
}) {
  if (hasSetsid) {
    return (
      command: <String>['setsid', executable, ...arguments],
      killGroup: true,
    );
  }
  // os.setpgid is Unix-only; never wrap a Windows step in the helper (it would
  // die with AttributeError before execvp) — Windows runs ungrouped.
  if (!isWindows && python3 != null) {
    const script =
        'import os,sys; os.setpgid(0,0); os.execvp(sys.argv[1], sys.argv[1:])';
    return (
      command: <String>[python3, '-c', script, executable, ...arguments],
      killGroup: true,
    );
  }
  return null;
}

({List<String> command, bool killGroup})? _groupCommand(
  String executable,
  List<String> arguments,
) {
  return buildGroupCommand(
    hasSetsid: _hasSetsid,
    isWindows: Platform.isWindows,
    python3: _which('python3'),
    executable: executable,
    arguments: arguments,
  );
}

/// Resolves the bare name [executable] against [path] (a PATH-style string)
/// so an injected child PATH wins over the parent's for the executable — the
/// process still inherits the full child environment, only the lookup moves
/// into it. Answers null when [executable] is not a bare name, when
/// [environment] carries no PATH, when the host is Windows, or when no
/// executable by that name is found, leaving the usual resolution in place.
String? _resolveInPath(String executable, String? path) {
  if (path == null ||
      Platform.isWindows ||
      executable.contains('/') ||
      executable.contains(':')) {
    return null;
  }
  for (final dir in path.split(Platform.pathSeparator)) {
    if (dir.isEmpty) continue;
    final candidate = p.join(dir, executable);
    if (!File(candidate).existsSync()) continue;
    final probe = Process.runSync('/bin/sh', <String>[
      '-c',
      'test -x "\$1"',
      'sh',
      candidate,
    ]);
    if (probe.exitCode == 0) return candidate;
  }
  return null;
}

/// Starts [executable] with [arguments] under the injected [environment],
/// resolving the executable through the child's own PATH and putting it in
/// its own process group where the host allows, so a deadline takes the whole
/// tree down. Answers the process and whether it leads a group.
Future<({Process process, bool killGroup})> _startStep(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  Map<String, String>? environment,
}) async {
  final resolved =
      _resolveInPath(executable, environment?['PATH']) ?? executable;
  final group = _groupCommand(resolved, arguments);
  final command = group?.command ?? <String>[resolved, ...arguments];
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
    environment: environment,
  );
  return (process: process, killGroup: group?.killGroup ?? false);
}

/// Runs [process] to its end, streaming its output into [sink], and kills it
/// at [timeout] — the whole group when [killGroup] is set.
///
/// Answers the process exit code, or 124 (the `timeout` convention) when the
/// deadline fired and the process was killed. The step leads a process group
/// where the host allows (see [_groupCommand]), so the kill takes its
/// descendants too. A pipe a survivor still holds open is an output-drain
/// failure, not a failed release: a process that already exited 0 answers 0.
Future<int> _boundedExit(
  Process process,
  IOSink sink,
  Duration timeout, {
  bool killGroup = false,
}) async {
  // `forEach` drains without closing the sink: `pipe` would close it, and the
  // sink is shared by both streams and the caller's finally.
  var draining = true;
  final output = Future.wait(<Future<void>>[
    process.stdout.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
    process.stderr.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
  ]);
  try {
    await output.timeout(timeout);
    return await process.exitCode;
  } on TimeoutException {
    // The direct child is the release script; `dart pub publish`, git and
    // their children are descendants, so signal the whole group.
    Process.killPid(
      killGroup ? -process.pid : process.pid,
      ProcessSignal.sigkill,
    );
    int? exit;
    try {
      exit = await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      exit = null;
    }
    // One bounded chance for the killed tree's output to reach the log.
    try {
      await output.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // A survivor outside the group still holds the pipe: the tail is lost.
    }
    return exit == null || exit < 0 ? _timeoutExit : exit;
  } finally {
    // A stream that outlives the deadline must not write into a sink the
    // caller is about to close.
    draining = false;
  }
}
