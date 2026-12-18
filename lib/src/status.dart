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
       _cpuTime = cpuTime ?? _processCpuTime,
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

    final before = cpu ?? Duration.zero;
    await _sleep(sampleWindow);
    final after = await _cpuTime(pid) ?? before;
    final advancing = after > before;

    return OperationStatus(
      pid: pid,
      alive: true,
      verdict: advancing
          ? OperationVerdict.aliveQuiet
          : OperationVerdict.suspectedHang,
      phase: phase,
      elapsed: elapsed,
      cpu: after,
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
bool _processAlive(int pid) {
  final result = Process.runSync('kill', <String>['-0', '$pid']);
  return result.exitCode == 0;
}

/// The CPU time a live process has consumed, from `ps`.
Future<Duration?> _processCpuTime(int pid) async {
  final result = await Process.run('ps', <String>['-o', 'time=', '-p', '$pid']);
  if (result.exitCode != 0) {
    return null;
  }
  return parseCpuTime('${result.stdout}'.trim());
}

/// The wall time a live process has been running, from `ps -o etime=`.
Future<Duration?> _processElapsed(int pid) async {
  final result = await Process.run('ps', <String>['-o', 'etime=', '-p', '$pid']);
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
  return Duration(
    days: days,
    hours: hours,
    minutes: minutes,
    seconds: seconds,
  );
}

/// `ps` CPU time (`hh:mm:ss`, `mm:ss.ss`, `ss.ss`) as a [Duration].
Duration? parseCpuTime(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final parts = trimmed.split(':');
  if (parts.length > 3) {
    return null;
  }
  var seconds = 0.0;
  for (final part in parts) {
    final value = double.tryParse(part);
    if (value == null) {
      return null;
    }
    seconds = seconds * 60 + value;
  }
  return Duration(milliseconds: (seconds * 1000).round());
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

/// `90`, `2m`, `1h30m` as seconds, or null when it does not parse.
int? parseSeconds(String value) {
  final trimmed = value.trim();
  final plain = int.tryParse(trimmed);
  if (plain != null) {
    return plain;
  }
  final match = RegExp(
    r'^(?:(\d+)h)?(?:\s*(\d+)m)?(?:\s*(\d+)s)?$',
  ).firstMatch(trimmed);
  if (match == null) {
    return null;
  }
  final hours = int.tryParse(match.group(1) ?? '');
  final minutes = int.tryParse(match.group(2) ?? '');
  final seconds = int.tryParse(match.group(3) ?? '');
  if (hours == null && minutes == null && seconds == null) {
    return null;
  }
  return (hours ?? 0) * 3600 + (minutes ?? 0) * 60 + (seconds ?? 0);
}
