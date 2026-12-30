/// The process-group half of a step: the abort grace window, the bounded
/// wait, the group-id resolver, the watchdog expiry edges, and CPU time.
/// `runner.dart` still resolves groups and picks signal targets with the two
/// helpers below; the step itself spawns and signals through
/// `lib/src/process_group.dart`'s `ProcessGroupHandle`. `waitUntilGone` and
/// `stepGroupPid` are retained utilities the existing suite exercises
/// directly.
///
/// The group-signal and liveness helpers used to live here; the adoption in
/// `step_process.dart` routes every spawn and every TERM/KILL through
/// `ProcessGroupHandle`, which owns the group and the escalation, so this part
/// keeps only what is still called: the abort grace constant, the bounded
/// wait, the group-id resolver, the two watchdog expiry edges, the `ps` CPU
/// reader, and the two group lookups `runner.dart` uses.
part of '../step_process.dart';

/// How long an abort lets a step's process group run its SIGTERM handlers
/// before escalating to SIGKILL.
///
/// SIGTERM is a request: a child with a cleanup handler (a mutation gate
/// restoring mutated sources) needs a moment to honour it. The window is short
/// on purpose - an abort must not wait on a child that ignores it.
const Duration abortGracePeriod = Duration(milliseconds: 500);

/// True when the idle window is enabled and [elapsed] has reached it.
///
/// The boundary is inclusive: exactly [seconds] of silence is already idle,
/// and `0` disables the window. Split out of the watchdog so both edges are
/// pinned without racing a real stopwatch.
bool idleWindowExpired(Duration elapsed, int seconds) =>
    seconds > 0 && elapsed >= Duration(seconds: seconds);

/// True when [elapsed] has reached the hard ceiling.
///
/// The boundary is inclusive, like [idleWindowExpired]: exactly [seconds] is
/// already past the ceiling.
bool hardCeilingExpired(Duration elapsed, int seconds) =>
    elapsed >= Duration(seconds: seconds);

/// Waits up to [grace] for [alive] to report false, polling every [poll].
///
/// Returns true when the target exited inside the window. This is the abort
/// path's whole compromise: let a SIGTERM handler run, but never hold the
/// abort open on a process that ignores it. The wait is asynchronous: an abort
/// runs while other steps, timers and heartbeats share the isolate, and a
/// synchronous sleep would freeze all of them. Retained as a utility the
/// reliability suite exercises directly (the step's own abort now goes through
/// `ProcessGroupHandle.terminate`, which waits the same grace).
Future<bool> waitUntilGone(
  bool Function() alive, {
  required Duration grace,
  Duration poll = const Duration(milliseconds: 25),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < grace) {
    if (!alive()) return true;
    await Future<void>.delayed(poll);
  }
  return !alive();
}

/// The process group of [processId], or null when `ps` cannot say.
///
/// Still used by `runner.dart`, which resolves a group it did not spawn; the
/// step itself takes its group from the `ProcessGroupHandle`.
int? processGroupOf(int processId) {
  try {
    final result = Process.runSync('ps', <String>[
      '-o',
      'pgid=',
      '-p',
      '$processId',
    ]);
    if (result.exitCode != 0) return null;
    return int.tryParse(result.stdout.toString().trim());
  } on ProcessException {
    return null;
  }
}

/// [candidate] when it is safe to signal as a group, else null.
///
/// A group id is only signalled when it is known and is not the runner's
/// own: `kill -- -$pgid` on zci's group would kill zci and the shell that
/// launched it. An unverifiable group (no `ps`) is refused for the same
/// reason - the caller then signals the single child process instead.
/// Still used by `runner.dart`.
int? safeSignalTarget(int candidate, int? ownGroup) {
  if (candidate <= 0) return null;
  if (ownGroup == null || candidate == ownGroup) return null;
  return candidate;
}

/// The process group a step's CPU is sampled from.
///
/// Under `setsid` the spawned process is its own group leader; else the group
/// leader is recorded in [pidFile], and a missing or unreadable file falls
/// back to [leader]. Retained as a utility the process-group CPU tests exercise
/// directly (the step itself takes its group from the `ProcessGroupHandle`).
int stepGroupPid({required int leader, required File pidFile}) {
  if (pidFile.existsSync()) {
    final recorded = int.tryParse(pidFile.readAsStringSync().trim());
    if (recorded != null) return recorded;
  }
  return leader;
}

/// Sums the CPU time of every `ps -o pgid=,time=` row belonging to [groupId].
///
/// Null when no row matched: an absent group proves nothing, and the caller
/// must not read it as "no CPU burned". A row whose time column does not parse
/// is skipped, never summed as zero.
Duration? parseGroupCpuTime(String table, int groupId) {
  Duration? total;
  for (final line in table.split('\n')) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length < 2) continue;
    if (int.tryParse(fields.first) != groupId) continue;
    final cpu = parseCpuTime(fields.skip(1).join(' '));
    if (cpu == null) continue;
    total = (total ?? Duration.zero) + cpu;
  }
  return total;
}

/// The live CPU time of [groupId]'s processes, read from `ps`.
///
/// [run] is injectable so a test can decide what `ps` answers; the default is
/// the real process table.
Future<Duration?> processGroupCpuTime(
  int groupId, {
  Future<ProcessResult> Function(List<String> arguments)? run,
}) async {
  final result = await (run ?? (arguments) => Process.run('ps', arguments))(
    <String>['-eo', 'pgid=,time='],
  );
  if (result.exitCode != 0) return null;
  return parseGroupCpuTime('${result.stdout}', groupId);
}
