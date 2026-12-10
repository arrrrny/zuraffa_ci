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
}) {
  final available = cores ?? Platform.numberOfProcessors;
  final byCore = available - 1;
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
      final match = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true)
          .firstMatch(meminfo.readAsStringSync());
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
