/// Live progress for one workflow run: jobs, steps, counters, heartbeats.
library;

import 'dart:io';

import 'progress.dart';

/// Coordinates a workflow run's progress events.
///
/// The reporter carries the human or JSON stream, and the snapshot sink keeps
/// `--progress-file` holding the latest event as one complete document: an
/// agent polls the run's state instead of tailing a buffered log.
class RunProgress {
  RunProgress({
    required void Function(ProgressEvent) emit,
    String? snapshotPath,
    Duration Function()? clock,
    Duration minInterval = const Duration(seconds: 5),
    this.heartbeatInterval = const Duration(seconds: 30),
    this.heartbeatSampleWindow = const Duration(seconds: 1),
  }) {
    var snapshot = snapshotPath == null ? null : SnapshotSink(snapshotPath);
    if (snapshotPath != null) {
      // The reader polls this path; SnapshotSink renames into it, so a missing
      // parent directory would swallow every write. A document that cannot be
      // written is a lost report, never a reason to crash the gate.
      try {
        File(snapshotPath).parent.createSync(recursive: true);
      } on FileSystemException {
        snapshot = null;
      }
    }
    _reporter = ProgressReporter(
      operation: 'local_ci',
      clock: clock ?? _stopwatchClock(),
      emit: (event) {
        emit(event);
        snapshot?.add(event);
      },
      minInterval: minInterval,
      heartbeatInterval: heartbeatInterval,
    );
  }

  static Duration Function() _stopwatchClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  late final ProgressReporter _reporter;

  /// How long a silent step may go before a CPU-backed heartbeat proves life.
  final Duration heartbeatInterval;

  /// How long the CPU is sampled for before deciding "advancing".
  final Duration heartbeatSampleWindow;

  int _jobsTotal = 0;
  int _jobsStarted = 0;
  int _jobsSettled = 0;
  int _stepsDone = 0;

  /// The job the phase line currently names. Jobs interleave under
  /// `--parallel`, so a step event is only counted into the phase when it
  /// belongs to this job.
  String? _phaseJob;

  /// Counters the `dart test` / `flutter test` reporters write, `\r`-ended.
  static final RegExp _testCounters = RegExp(r'\+(\d+)(?:\s+-(\d+))?');

  /// Begins the run, naming how many jobs it plans to run.
  void start({required int jobs}) {
    _jobsTotal = jobs;
    _reporter.start();
    _reporter.phase('plan', unit: 'jobs', total: jobs);
  }

  /// A job left the pending set and is active.
  void jobStarted(String label, {int steps = 0}) {
    _jobsStarted += 1;
    _stepsDone = 0;
    _phaseJob = label;
    _reporter.phase(
      'job $_jobsStarted/$_jobsTotal: $label',
      unit: 'steps',
      total: steps,
    );
  }

  /// One step of [job] began.
  void stepStarted(String job, String name) {
    if (job != _phaseJob) return;
    _reporter.update(_stepsDone, detail: 'step: $name', force: true);
  }

  /// One step of [job] settled, passing or not.
  void stepFinished(String job, String name, {required bool passed}) {
    if (job != _phaseJob) return;
    _stepsDone += 1;
    _reporter.update(
      _stepsDone,
      detail: 'step: $name (${passed ? 'pass' : 'fail'})',
      force: true,
    );
  }

  /// Reads a raw output record for counters a test runner wrote.
  void record(String record) {
    final counters = _testCounters.firstMatch(record);
    if (counters == null) return;
    final passed = int.parse(counters.group(1)!);
    final failed = int.tryParse(counters.group(2) ?? '') ?? 0;
    _reporter.update(
      _stepsDone,
      detail: 'tests +$passed${failed > 0 ? ' -$failed failed' : ''}',
    );
  }

  /// A silent step's CPU evidence: advancing is aliveQuiet, flat is the hang
  /// shape. An unreadable sample proves nothing, so it is never a hang.
  void heartbeat({
    required Duration silence,
    Duration? cpuBefore,
    Duration? cpuAfter,
  }) {
    final readable = cpuBefore != null && cpuAfter != null;
    final advancing = readable && cpuAfter > cpuBefore;
    final cpu = cpuAfter ?? cpuBefore;
    _reporter.tick(
      silence: silence,
      detail:
          '${readable && !advancing ? 'suspectedHang' : 'aliveQuiet'} '
          '(cpu ${cpu == null ? 'unknown' : '${cpu.inMilliseconds}ms'}'
          '${readable ? (advancing ? ', advancing' : ', flat') : ''})',
    );
  }

  /// A job settled (ran, failed or was skipped), moving the plan forward.
  void jobSettled({required String outcome}) {
    _jobsSettled += 1;
    _reporter.update(
      _stepsDone,
      detail: 'job $_jobsSettled/$_jobsTotal settled: $outcome',
      force: true,
    );
  }

  /// Ends the run with the exit code the gate returns.
  void end(int exitCode, {String? outcome}) {
    _reporter.end(exitCode: exitCode, outcome: outcome);
  }
}
