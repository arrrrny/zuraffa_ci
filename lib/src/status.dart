/// The `zci status` subcommand: is the step alive, how far along, how long.
///
/// An agent driving a long gate used to answer that by shelling out to `ps` and
/// counting bytes in a buffered log, once per turn:
///
///   "Log hasn't grown in 28s. Checking whether the test process is still making
///    progress (CPU/children), not hung."
///   "Gate still in the test-compile phase (2m20s in, CPU advancing, 0 failures)."
///
/// Those three questions — alive, how far, how long — have one honest answer
/// each, and the distinction that matters is not "silent" but *silent while
/// consuming CPU*: a compiling or long-running child writes nothing for minutes
/// and is perfectly healthy. Hence `alive-quiet` is a verdict of its own, and
/// only `suspected-hang` means "silent and no CPU".
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

/// What a probe concluded about one running step.
enum OperationVerdict {
  /// Alive and writing output within the heartbeat.
  aliveProgressing,

  /// Alive, silent for longer than the heartbeat, but consuming CPU.
  aliveQuiet,

  /// Alive, silent, and consuming no CPU: the shape of a hang.
  suspectedHang,

  /// The process is gone and reported success.
  done,

  /// The process is gone and reported a failure.
  failed,

  /// Not alive and nothing recorded its outcome.
  unknown,
}

/// One polled snapshot of a running (or finished) step.
class OperationStatus {
  OperationStatus({
    required this.pid,
    required this.alive,
    required this.verdict,
    this.phase,
    this.elapsed,
    this.cpu,
    this.lastOutputAge,
    this.done,
    this.total,
    this.etaSeconds,
    this.exitCode,
  });

  /// The process the snapshot describes.
  final int pid;

  /// Whether the process was alive when polled.
  final bool alive;

  /// The probe's conclusion.
  final OperationVerdict verdict;

  /// The step's phase name, when the caller knows it.
  final String? phase;

  /// How long the step has been running, when it can be read.
  final Duration? elapsed;

  /// CPU time the process has consumed.
  final Duration? cpu;

  /// How long since the step last wrote output.
  final Duration? lastOutputAge;

  /// Units of work finished, when the caller knows a total.
  final int? done;

  /// Units of work planned.
  final int? total;

  /// Best-effort remaining time, when a denominator exists.
  final int? etaSeconds;

  /// The step's exit code, when it has already finished.
  final int? exitCode;

  /// The wire form of the snapshot.
  Map<String, Object?> toJson() => <String, Object?>{
    'pid': pid,
    'alive': alive,
    'verdict': verdict.name,
    'phase': phase,
    'elapsedSeconds': elapsed?.inSeconds,
    'cpuSeconds': cpu?.inSeconds,
    'lastOutputAgeSeconds': lastOutputAge?.inSeconds,
    'done': done,
    'total': total,
    'etaSeconds': etaSeconds,
    'exitCode': exitCode,
  };

  /// The one-line human form.
  String render() {
    final age = lastOutputAge;
    final eta = etaSeconds;
    final spent = elapsed;
    final burned = cpu;
    final parts = <String>[
      alive ? 'alive' : 'not running',
      ?phase,
      if (done != null && total != null) '$done/$total',
      if (spent != null) 'elapsed ${renderSeconds(spent.inSeconds)}',
      if (burned != null) 'cpu ${renderSeconds(burned.inSeconds)}',
      if (age != null) 'last output ${renderSeconds(age.inSeconds)} ago',
      if (eta != null) 'eta ${renderSeconds(eta)}',
      verdict.name,
    ];
    return parts.join('  ');
  }
}

/// Renders a status document `zci run` wrote, in this command's own vocabulary.
///
/// One document, two producers (`zci run` while a command runs, `zci status
/// --pid` for a step zci does not own) and one reader: an agent that knows
/// these field names never needs a second parser.
String renderStatusDocument(Map<String, Object?> document) {
  final alive = document['alive'] == true;
  final operation = document['operation'];
  final elapsed = document['elapsedSeconds'];
  final cpu = document['cpuSeconds'];
  final age = document['lastOutputAgeSeconds'];
  final done = document['done'];
  final total = document['total'];
  final eta = document['etaSeconds'];
  final parts = <String>[
    alive ? 'alive' : 'not running',
    if (operation is String) operation,
    '${document['phase'] ?? (alive ? 'running' : 'finished')}',
    if (done != null) '$done/${total ?? '?'}',
    if (elapsed is int) 'elapsed ${renderSeconds(elapsed)}',
    if (cpu is int) 'cpu ${renderSeconds(cpu)}',
    if (age is int) 'last output ${renderSeconds(age)} ago',
    if (eta is int) 'eta ${renderSeconds(eta)}',
    '${document['verdict'] ?? 'unknown'}',
    if (document['timedOut'] == true) 'timed out',
  ];
  return parts.join('  ');
}

/// Whether [document] is a `ProgressEvent` snapshot written by a
/// `--progress-file`, rather than a `zci run` status document.
bool isProgressEventDocument(Map<String, Object?> document) {
  final event = document['event'];
  return event is String &&
      const <String>{'start', 'progress', 'end'}.contains(event) &&
      document.containsKey('elapsedMs');
}

/// [document] in the status vocabulary: a `ProgressEvent` is rewritten into
/// it, a status document passes through untouched.
Map<String, Object?> normalizeStatusDocument(Map<String, Object?> document) =>
    isProgressEventDocument(document)
    ? _progressEventAsStatus(document)
    : document;

int? _intField(Object? value) => value is num ? value.toInt() : null;

String _endedVerdict(int? exitCode, String? outcome) {
  if (exitCode != null) {
    return exitCode == 0 ? 'done' : 'failed';
  }
  if (outcome == 'pass') {
    return 'done';
  }
  return outcome == null ? 'unknown' : 'failed';
}

/// A `ProgressEvent` in the field names `zci run` and `zci status --pid` use:
/// milliseconds become seconds, and the event's kind decides alive/verdict.
Map<String, Object?> _progressEventAsStatus(Map<String, Object?> event) {
  final kind = event['event'] as String;
  final ended = kind == 'end';
  final exitCode = _intField(event['exitCode']);
  final outcome = event['outcome'];
  final silence = _intField(event['silenceMs']);
  final status = <String, Object?>{
    'event': kind,
    if (event['operation'] is String) 'operation': event['operation'],
    if (event['phase'] is String) 'phase': event['phase'],
    'alive': !ended,
    // Without a CPU sample a hang can never be proven, so a live snapshot is
    // at worst quiet; a silent heartbeat is exactly that.
    'verdict': ended
        ? _endedVerdict(exitCode, outcome is String ? outcome : null)
        : (silence == null ? 'aliveProgressing' : 'aliveQuiet'),
  };
  const seconds = <String, String>{
    'elapsedMs': 'elapsedSeconds',
    'phaseElapsedMs': 'phaseElapsedSeconds',
    'silenceMs': 'lastOutputAgeSeconds',
    'etaMs': 'etaSeconds',
  };
  seconds.forEach((from, to) {
    final milliseconds = _intField(event[from]);
    if (milliseconds != null) {
      status[to] = milliseconds ~/ 1000;
    }
  });
  final completed = _intField(event['completed']);
  final total = _intField(event['total']);
  if (completed != null) status['done'] = completed;
  if (total != null) status['total'] = total;
  if (exitCode != null) status['exitCode'] = exitCode;
  for (final field in <String>['unit', 'outcome', 'detail']) {
    if (event[field] != null) status[field] = event[field];
  }
  return status;
}

/// Probes a running step and answers the three questions.
class StatusProbe {
  StatusProbe({
    DateTime Function()? now,
    bool Function(int pid)? isAlive,
    Future<Duration?> Function(int pid)? cpuTime,
    Future<Duration?> Function(int pid)? elapsedTime,
    Future<void> Function(Duration)? sleep,
    this.heartbeat = const Duration(minutes: 2),
    this.sampleWindow = const Duration(seconds: 1),
  }) : now = now ?? DateTime.now,
       _isAlive = isAlive ?? _processAlive,
       _cpuTime = cpuTime ?? sampleProcessTreeCpu,
       _elapsedTime = elapsedTime ?? _processElapsed,
       _sleep = sleep ?? Future<void>.delayed;

  /// The clock the age arithmetic reads.
  final DateTime Function() now;

  /// How long silence is allowed before a step is called quiet.
  final Duration heartbeat;

  /// How long the CPU is sampled for before deciding "advancing".
  final Duration sampleWindow;

  final bool Function(int pid) _isAlive;
  final Future<Duration?> Function(int pid) _cpuTime;
  final Future<Duration?> Function(int pid) _elapsedTime;
  final Future<void> Function(Duration) _sleep;

  /// Polls [pid].
  Future<OperationStatus> probe({
    required int pid,
    String? phase,
    String? log,
    int? done,
    int? total,
    int? exitCode,
    int? etaSeconds,
  }) async {
    final alive = _isAlive(pid);
    final age = _logAge(log);
    final cpu = alive ? await _cpuTime(pid) : null;
    final elapsed = alive ? await _elapsedTime(pid) : null;
    final eta = etaSeconds ?? _eta(done, total, elapsed);

    if (!alive) {
      final verdict = exitCode == null
          ? OperationVerdict.unknown
          : (exitCode == 0 ? OperationVerdict.done : OperationVerdict.failed);
      return OperationStatus(
        pid: pid,
        alive: false,
        verdict: verdict,
        phase: phase,
        elapsed: elapsed,
        cpu: cpu,
        lastOutputAge: age,
        done: done,
        total: total,
        exitCode: exitCode,
        etaSeconds: eta,
      );
    }

    // A missing log is not evidence of progress: without an age the only
    // honest signal left is whether the process is still burning CPU.
    final exhausted = age != null && age <= heartbeat;
    if (exhausted) {
      return OperationStatus(
        pid: pid,
        alive: true,
        verdict: OperationVerdict.aliveProgressing,
        phase: phase,
        elapsed: elapsed,
        cpu: cpu,
        lastOutputAge: age,
        done: done,
        total: total,
        etaSeconds: eta,
      );
    }

    final before = cpu;
    await _sleep(sampleWindow);
    final after = await _cpuTime(pid);
    // A sample that could not be read proves nothing, and a tree sum that
    // shrank is inconclusive too: a descendant exited and was reaped between
    // the samples, taking its CPU out of the sum while the root kept working.
    // Only a readable, unchanged CPU time is the shape of a hang.
    final verdict = before != null && after != null && after == before
        ? OperationVerdict.suspectedHang
        : OperationVerdict.aliveQuiet;

    return OperationStatus(
      pid: pid,
      alive: true,
      verdict: verdict,
      phase: phase,
      elapsed: elapsed,
      cpu: after ?? before,
      lastOutputAge: age,
      done: done,
      total: total,
      etaSeconds: eta,
    );
  }

  /// Parses and runs `status`.
  Future<int> run(List<String> arguments, {void Function(String)? emit}) async {
    final out = emit ?? stdout.writeln;
    final parser = ArgParser()
      ..addOption('pid', help: 'The step process to probe.')
      ..addOption('phase', help: 'The phase name to echo back.')
      ..addOption('log', help: 'The step log; its mtime is the last output.')
      ..addOption('done', help: 'Units of work finished.')
      ..addOption('total', help: 'Units of work planned.')
      ..addOption('exit-code', help: 'The exit code, once the step has ended.')
      ..addOption(
        'status-file',
        help:
            'Print a status document `zci run` wrote, or a normalized '
            'ProgressEvent snapshot, instead of probing.',
      )
      ..addFlag('json', negatable: false, help: 'Print the snapshot as JSON.')
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      stderr.writeln('status: ${error.message}');
      stderr.writeln(parser.usage);
      return 2;
    }
    if (args['help'] as bool) {
      out(parser.usage);
      return 0;
    }

    final statusFile = args['status-file'] as String?;
    if (statusFile != null) {
      final file = File(statusFile);
      if (!file.existsSync()) {
        stderr.writeln('status: no such document: $statusFile');
        return 2;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(file.readAsStringSync());
      } on FormatException catch (error) {
        stderr.writeln(
          'status: $statusFile is not a document: ${error.message}',
        );
        return 2;
      }
      if (decoded is! Map<String, Object?>) {
        stderr.writeln('status: $statusFile is not a status document');
        return 2;
      }
      final document = normalizeStatusDocument(decoded);
      out(
        args['json'] as bool
            ? jsonEncode(document)
            : renderStatusDocument(document),
      );
      return 0;
    }

    final pid = int.tryParse('${args['pid'] ?? ''}');
    if (pid == null) {
      stderr.writeln('status: --pid is required');
      stderr.writeln(parser.usage);
      return 2;
    }

    final status = await probe(
      pid: pid,
      phase: args['phase'] as String?,
      log: args['log'] as String?,
      done: int.tryParse('${args['done'] ?? ''}'),
      total: int.tryParse('${args['total'] ?? ''}'),
      exitCode: int.tryParse('${args['exit-code'] ?? ''}'),
    );

    if (args['json'] as bool) {
      out(jsonEncode(status.toJson()));
    } else {
      out(status.render());
    }
    return 0;
  }

  /// How long ago [log] was written, or null when it is absent.
  Duration? _logAge(String? log) {
    if (log == null) {
      return null;
    }
    final file = File(log);
    if (!file.existsSync()) {
      return null;
    }
    return now().difference(file.lastModifiedSync());
  }

  /// A best-effort ETA from the step's own throughput, or null when there is no
  /// honest denominator (no total, no finished units, or no elapsed time yet).
  int? _eta(int? done, int? total, Duration? elapsed) {
    if (done == null || total == null || elapsed == null) {
      return null;
    }
    if (done <= 0 || total <= done || elapsed.inSeconds <= 0) {
      return null;
    }
    final perUnit = elapsed.inMilliseconds / done;
    return ((total - done) * perUnit / 1000).round();
  }
}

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
    days = int.tryParse(rest.substring(0, dash)) ?? 0;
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

/// Renders seconds as `1h 2m 3s` / `4m 5s` / `6s`.
String renderSeconds(int seconds) {
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  if (hours > 0) {
    return '${hours}h ${minutes}m ${rest}s';
  }
  if (minutes > 0) {
    return '${minutes}m ${rest}s';
  }
  return '${rest}s';
}
