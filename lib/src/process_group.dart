/// One spawn/kill primitive for a whole process group.
///
/// The four termination sites in this package used to diverge: `step_process`
/// and the train runner signalled a group when the host had `setsid` and fell
/// back to a bare `python3` `setpgid` wrapper, `processRun` and `zci run`
/// killed the direct pid only, so a step's orphaned grandchildren survived a
/// timeout or an abort depending on which site spawned them. This is the one
/// primitive they all adopt: spawn into its own process group where the host
/// allows, and terminate/kill the whole group (Windows falls back to the
/// direct pid + `taskkill`-style direct kill).
library;

import 'dart:async';
import 'dart:io';

/// A spawned process and the process group it leads, when it leads one.
///
/// [pgid] is null when the host ran the child ungrouped (Windows, or a POSIX
/// host with neither `setsid` nor a `python3` setpgid fallback): then
/// [terminate]/[kill] act on the direct pid, the old behaviour, and the
/// grandchildren are not covered — the documented degradation, not an error.
final class ProcessGroupHandle {
  ProcessGroupHandle({required this.process, this.pgid});

  /// The spawned process. Under `setsid`/the `python3` wrapper this is the
  /// group leader (the wrapper `execvp`s, keeping the pid); ungrouped it is
  /// the direct child.
  final Process process;

  /// The process group id, or null when the child runs ungrouped.
  final int? pgid;

  /// Ask the whole group to stop with SIGTERM, escalating to SIGKILL after
  /// [grace] when it does not go.
  ///
  /// Ungrouped ([pgid] null) this is a direct SIGTERM to [process] and the
  /// same escalation on its pid. Safe to call on an already-dead group: the
  /// signal is a no-op then. Waits for the process to exit (or the grace to
  /// expire and the SIGKILL to land) before completing.
  Future<void> terminate({Duration grace = const Duration(seconds: 5)}) async {
    _signalSync('TERM');
    try {
      await process.exitCode.timeout(grace);
    } on TimeoutException {
      _signalSync('KILL');
      // The uncatchable kill lands; do not hang the caller on a process in
      // uninterruptible sleep that outlives it — bound the reap and return.
      await process.exitCode.timeout(grace);
    }
  }

  /// Stop the group without asking: SIGKILL when grouped, SIGKILL on the pid
  /// when ungrouped. Best-effort — an already-dead group is fine.
  Future<void> kill() async {
    _signalSync('KILL');
    await process.exitCode.timeout(const Duration(seconds: 5));
  }

  /// Send SIGTERM to the whole group (or the direct pid) now, synchronously.
  /// For callers whose interface is synchronous (the `RunHandle` wrapper): the
  /// signal is delivered at once, and the caller observes the exit separately.
  void signalTerminate() => _signalSync('TERM');

  /// Send SIGKILL to the whole group (or the direct pid) now, synchronously.
  void signalKill() => _signalSync('KILL');

  /// Send [name] (`TERM`/`KILL`) to the whole group, or to the direct pid when
  /// ungrouped. A missing group is a no-op, not an error.
  void _signalSync(String name) {
    final pgid = this.pgid;
    if (pgid == null) {
      process.kill(
        name == 'TERM' ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      return;
    }
    // The `kill` binary with a negative pgid addresses the whole group; `--`
    // ends options so a group id is never parsed as a flag.
    Process.runSync('kill', <String>['-$name', '--', '-$pgid']);
  }
}

/// Spawn [executable] with [args] in its own process group where the host
/// allows, and answer a [ProcessGroupHandle] to terminate/kill the whole
/// tree.
///
/// POSIX: `setsid <executable> <args>` when `setsid` is on `PATH` (the child
/// is not a group leader, so `setsid` execs and the spawned pid is the
/// session/group leader), else the `python3` `os.setpgid(0,0)` wrapper, else a
/// direct spawn with [ProcessGroupHandle.pgid] null (logged once). Windows:
/// a direct spawn, pgid null — there is no POSIX process group to address.
///
/// When [environment] is provided it is the child's environment: with
/// [includeParentEnvironment] true (the default, matching `Process.start`) the
/// parent's is inherited and the map overrides it, which is what a partial
/// override needs; set it false to pass the map as the child's COMPLETE
/// environment without the parent, which is what strips secrets. When
/// [environment] is null the child inherits the parent environment either way.
///
/// The public signatures of the four adopter sites are unchanged; they swap
/// their spawn+kill for this and keep every argument they already pass.
Future<ProcessGroupHandle> spawnProcessGroup(
  String executable,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
  ProcessStartMode mode = ProcessStartMode.normal,
}) async {
  final inheritParent = environment == null || includeParentEnvironment;
  if (Platform.isWindows) {
    final process = await Process.start(
      executable,
      args,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: inheritParent,
      mode: mode,
    );
    return ProcessGroupHandle(process: process);
  }
  final setsid = _which('setsid');
  if (setsid != null) {
    final process = await Process.start(
      setsid,
      <String>[executable, ...args],
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: inheritParent,
      mode: mode,
    );
    // setsid execs the child (not a group leader), so the pid is the leader
    // and the group id.
    return ProcessGroupHandle(process: process, pgid: process.pid);
  }
  final python3 = _which('python3');
  if (python3 != null) {
    const script =
        'import os,sys; os.setpgid(0,0); os.execvp(sys.argv[1], sys.argv[1:])';
    final process = await Process.start(
      python3,
      <String>['-c', script, executable, ...args],
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: inheritParent,
      mode: mode,
    );
    // The wrapper setpgid(0,0) then execvp'd, so its pid is the leader.
    return ProcessGroupHandle(process: process, pgid: process.pid);
  }
  // Neither mechanism exists: run ungrouped (pgid null). Degraded but
  // functional — the direct child is still killable, its grandchildren are
  // not signalled as a group.
  _warnUngroupedOnce();
  final process = await Process.start(
    executable,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: inheritParent,
    mode: mode,
  );
  return ProcessGroupHandle(process: process);
}

/// Whether [name] resolves on this host's PATH.
String? _which(String name) {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>[name]).exitCode == 0 ? name : null;
  } on ProcessException {
    return null;
  }
}

bool _warnedUngrouped = false;

void _warnUngroupedOnce() {
  if (_warnedUngrouped) return;
  _warnedUngrouped = true;
  stderr.writeln(
    'process_group: no setsid/python3 fallback; spawning ungrouped '
    '(grandchildren will not be signalled as a group)',
  );
}
