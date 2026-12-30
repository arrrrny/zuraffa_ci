part of '../status.dart';

/// Reads a `--pid` liveness without signalling the process.
///
/// `ps -p` rather than `kill -0`: the same answer, but a mutated `-p` makes ps
/// fail visibly instead of turning into an operand `kill` reads as pid 0, i.e.
/// "signal the whole process group" — a mutant that kills the very sweep
/// grading it, so it can never be killed by a test.
bool _processAlive(int pid) {
  final result = Process.runSync('ps', <String>['-p', '$pid', '-o', 'pid=']);
  if (result.exitCode != 0) {
    return false;
  }
  return '${result.stdout}'.trim().isNotEmpty;
}

/// The wall time a live process has been running, from `ps -o etime=`.
Future<Duration?> _processElapsed(int pid) async {
  final result = await Process.run('ps', <String>[
    '-o',
    'etime=',
    '-p',
    '$pid',
  ]);
  if (result.exitCode != 0) {
    return null;
  }
  return parseElapsed('${result.stdout}'.trim());
}

/// `[[dd-]hh:]mm:ss` as a [Duration], or null when it does not parse.
Duration? parseElapsed(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  var rest = trimmed;
  var days = 0;
  final dash = rest.indexOf('-');
  if (dash > 0) {
    final parsedDays = int.tryParse(rest.substring(0, dash));
    if (parsedDays == null) {
      return null;
    }
    days = parsedDays;
    rest = rest.substring(dash + 1);
  }
  final parts = rest.split(':');
  if (parts.length < 2 || parts.length > 3) {
    return null;
  }
  final numbers = <int>[];
  for (final part in parts) {
    final value = int.tryParse(part);
    if (value == null) {
      return null;
    }
    numbers.add(value);
  }
  final hours = numbers.length == 3 ? numbers[0] : 0;
  final minutes = numbers[numbers.length - 2];
  final seconds = numbers[numbers.length - 1];
  return Duration(days: days, hours: hours, minutes: minutes, seconds: seconds);
}

/// `ps` CPU time (`[[dd-]hh:]mm:ss`, `mm:ss.ss`, `ss.ss`) as a [Duration].
Duration? parseCpuTime(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  var rest = trimmed;
  var days = 0;
  final dash = rest.indexOf('-');
  if (dash > 0) {
    final parsedDays = int.tryParse(rest.substring(0, dash));
    if (parsedDays == null) {
      return null;
    }
    days = parsedDays;
    rest = rest.substring(dash + 1);
  }
  final parts = rest.split(':');
  if (parts.length > 3) {
    return null;
  }
  var seconds = 0.0;
  for (final part in parts) {
    final parsed = double.tryParse(part);
    if (parsed == null) {
      return null;
    }
    seconds = seconds * 60 + parsed;
  }
  return Duration(days: days, milliseconds: (seconds * 1000).round());
}

/// One row of the process table: a process, its parent, its state and the CPU
/// time it has consumed.
class ProcessSample {
  const ProcessSample({
    required this.pid,
    required this.parentPid,
    required this.state,
    required this.cpu,
  });

  /// The process id.
  final int pid;

  /// The parent process id.
  final int parentPid;

  /// `ps` state flags, e.g. `Ss`, `R+`, `Z`.
  final String state;

  /// The CPU time `ps` reported, or null when it did not parse.
  final Duration? cpu;

  /// Whether this row is a zombie: exited and not yet reaped.
  bool get isZombie => state.startsWith('Z');
}

/// Parses `ps -A -o pid=,ppid=,stat=,time=` output.
List<ProcessSample> parseProcessTable(String output) {
  final samples = <ProcessSample>[];
  for (final line in output.split('\n')) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length < 4) {
      continue;
    }
    final pid = int.tryParse(fields[0]);
    final parent = int.tryParse(fields[1]);
    if (pid == null || parent == null) {
      continue;
    }
    samples.add(
      ProcessSample(
        pid: pid,
        parentPid: parent,
        state: fields[2],
        cpu: parseCpuTime(fields[3]),
      ),
    );
  }
  return samples;
}

/// The CPU time [pid] and every live descendant of it have consumed.
///
/// Descendants are walked through [ProcessSample.parentPid]; zombies carry no
/// work of their own and are skipped. Null means no evidence: [pid] is not in
/// the table (it is gone), or nothing in its tree had a readable time.
Duration? processTreeCpuTime(List<ProcessSample> table, int pid) {
  ProcessSample? root;
  final children = <int, List<ProcessSample>>{};
  for (final sample in table) {
    if (sample.pid == pid) {
      root = sample;
    }
    children.putIfAbsent(sample.parentPid, () => <ProcessSample>[]).add(sample);
  }
  if (root == null) {
    return null;
  }
  var total = Duration.zero;
  var readable = false;
  final seen = <int>{};
  final pending = <ProcessSample>[root];
  while (pending.isNotEmpty) {
    final sample = pending.removeLast();
    if (!seen.add(sample.pid)) {
      continue;
    }
    final cpu = sample.cpu;
    if (!sample.isZombie && cpu != null) {
      total += cpu;
      readable = true;
    }
    pending.addAll(children[sample.pid] ?? const <ProcessSample>[]);
  }
  return readable ? total : null;
}

/// Samples the process table and sums [pid] plus its descendants' CPU time.
///
/// A wrapper shell waiting on its child sits at zero CPU itself, so a
/// direct-pid sample calls a healthy compile or test run a hang; the tree is
/// the unit that actually burns it.
Future<Duration?> sampleProcessTreeCpu(int pid) async {
  final result = await Process.run('ps', <String>[
    '-A',
    '-o',
    'pid=,ppid=,stat=,time=',
  ]);
  if (result.exitCode != 0) {
    return null;
  }
  return processTreeCpuTime(parseProcessTable('${result.stdout}'), pid);
}
