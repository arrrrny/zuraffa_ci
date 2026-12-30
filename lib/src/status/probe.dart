part of '../status.dart';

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
    if (pid <= 0) {
      stderr.writeln('status: --pid must be a positive process id, got $pid');
      return 2;
    }

    // Optional numeric counters: an absent/empty flag means "not given", but a
    // non-empty non-integer value is a usage error (exit 2), never a silent
    // null, so `--done abc` cannot masquerade as "no total".
    String? invalidFlag;
    int? numericFlag(String key) {
      final raw = args[key];
      if (raw == null) return null;
      final text = '$raw'.trim();
      if (text.isEmpty) return null;
      final parsed = int.tryParse(text);
      if (parsed == null) {
        invalidFlag = 'status: --$key must be an integer, got "$text"';
        return null;
      }
      return parsed;
    }

    final done = numericFlag('done');
    final total = numericFlag('total');
    final exitCode = numericFlag('exit-code');
    if (invalidFlag != null) {
      stderr.writeln(invalidFlag);
      stderr.writeln(parser.usage);
      return 2;
    }

    final status = await probe(
      pid: pid,
      phase: args['phase'] as String?,
      log: args['log'] as String?,
      done: done,
      total: total,
      exitCode: exitCode,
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
