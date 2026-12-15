/// Machine-derived defaults for how many jobs to run at once.
library;

import 'dart:io';

/// Chooses a parallelism for this machine.
///
/// Two ceilings, and the smaller one wins:
///
/// * **cores** - one job is one `dart test` process per mutant, so jobs are
///   CPU-bound. One core is left free for whatever the machine's owner is doing
///   and for the runner itself, so a 12-core machine takes 11.
/// * **memory** - [perJobBytes] per concurrent job, because each job also holds
///   a compiled test snapshot and a worktree. The figure is a stated assumption,
///   not a measurement of this package's own peak: it is generous enough for one
///   sweep and small enough that a 16 GB machine does not swap.
///
/// Never returns less than 1: a run that cannot be parallel must still run.
int optimalParallelism({
  int? cores,
  int? memoryBytes,
  int perJobBytes = 2 * 1024 * 1024 * 1024,
  int testConcurrency = 1,
}) {
  final available = cores ?? Platform.numberOfProcessors;
  // Each job may fan its own test suite out to [testConcurrency] processes,
  // so the core budget is divided, not merely counted once (forklift#176:
  // an un-capped fan starved the shared host).
  final budget = testConcurrency < 1 ? 1 : testConcurrency;
  final byCore = (available - 1) ~/ budget;
  final memory = memoryBytes ?? totalMemoryBytes();
  final byMemory = memory == null ? null : memory ~/ perJobBytes;

  var chosen = byCore;
  if (byMemory != null && byMemory < chosen) chosen = byMemory;
  if (chosen < 1) chosen = 1;
  return chosen;
}

/// Total physical memory, or null where it cannot be read cheaply.
///
/// `Platform` exposes cores but not memory, so this asks the OS: `sysctl` on
/// macOS and `MemTotal` from `/proc/meminfo` on Linux.
int? totalMemoryBytes() {
  try {
    if (Platform.isMacOS) {
      final result = Process.runSync('sysctl', <String>['-n', 'hw.memsize']);
      if (result.exitCode != 0) return null;
      return int.tryParse(result.stdout.toString().trim());
    }
    final meminfo = File('/proc/meminfo');
    if (meminfo.existsSync()) {
      final match = RegExp(
        r'^MemTotal:\s+(\d+)\s+kB',
        multiLine: true,
      ).firstMatch(meminfo.readAsStringSync());
      final kb = match == null ? null : int.tryParse(match.group(1)!);
      if (kb != null) return kb * 1024;
    }
  } on ProcessException {
    return null;
  } on FileSystemException {
    return null;
  }
  return null;
}

/// Free space in megabytes on the volume holding [path], or null when `df`
/// cannot answer.
///
/// `df -Pm` is the POSIX shape (`-P` one line per filesystem, `-m` megabytes),
/// so the available column is the fourth field on Linux and macOS alike.
int? freeDiskMb(String path) {
  try {
    final result = Process.runSync('df', <String>['-Pm', path]);
    if (result.exitCode != 0) return null;
    final lines = result.stdout
        .toString()
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.length < 2) return null;
    final fields = lines.last.split(RegExp(r'\s+'));
    if (fields.length < 4) return null;
    return int.tryParse(fields[3]);
  } on ProcessException {
    return null;
  }
}

/// Parses a duration such as `90`, `90s`, `15m` or `2h` into seconds.
///
/// A bare number is seconds, matching the existing `--timeout`. Returns null
/// for anything else, so the CLI can report a usage error instead of guessing.
int? parseDurationSeconds(String value) {
  final match = RegExp(r'^(\d+)\s*([smh]?)$').firstMatch(value.trim());
  if (match == null) return null;
  final amount = int.parse(match.group(1)!);
  switch (match.group(2)) {
    case 'm':
      return amount * 60;
    case 'h':
      return amount * 60 * 60;
    default:
      return amount;
  }
}
