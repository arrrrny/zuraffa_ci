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

  /// Completed steps per job. Jobs interleave under `--parallel`, so the
  /// counter is per job: a step that belongs to another job is tracked and
  /// emitted instead of being dropped into whichever job owns the phase line.
  final Map<String, int> _stepsDoneByJob = <String, int>{};

  /// The job the phase line currently names. It labels progress when a step
  /// belongs to a different job, but never gates it.
  String? _phaseJob;

  /// Counters the `dart test` / `flutter test` reporters write, `\r`-ended.
  static final RegExp _testCounters = RegExp(r'\+(\d+)(?:\s+-(\d+))?');

  /// Begins the run, naming how many jobs it plans to run.
  void start({required int jobs}) {
    _jobsTotal = jobs;
    _reporter.start();
    _reporter.phase('plan', unit: 'jobs', total: jobs);
  }

  /// A job left the pending set and is active. It starts its own counter at
  /// zero; every other job's counter is left intact, so starting a job neither
  /// resets nor loses the work already done by a concurrent one.
  void jobStarted(String label, {int steps = 0}) {
    _jobsStarted += 1;
    _stepsDoneByJob[label] = 0;
    _phaseJob = label;
    _reporter.phase(
      'job $_jobsStarted/$_jobsTotal: $label',
      unit: 'steps',
      total: steps,
    );
  }

  /// One step of [job] began. Emitted even when [job] is not the phase job:
  /// the count is that job's own and the detail names it, so a concurrent
  /// job's step is never dropped into the phase job's place.
  void stepStarted(String job, String name) {
    _reporter.update(
      _stepsDoneByJob[job] ?? 0,
      detail: _labelJob(job, 'step: $name'),
      force: true,
    );
  }

  /// One step of [job] settled, passing or not.
  void stepFinished(String job, String name, {required bool passed}) {
    final done = (_stepsDoneByJob[job] ?? 0) + 1;
    _stepsDoneByJob[job] = done;
    _reporter.update(
      done,
      detail: _labelJob(job, 'step: $name (${passed ? 'pass' : 'fail'})'),
      force: true,
    );
  }

  /// Puts [job] in front of [detail] when it is not the job the phase line
  /// names, so a concurrent job's step is not read as the phase job's.
  String _labelJob(String job, String detail) =>
      job == _phaseJob ? detail : '$job: $detail';

  /// Reads a raw output record for counters a test runner wrote. [job] names
  /// the job the counters belong to; without it the phase job's count is the
  /// completed figure and the counters land in the detail.
  void record(String record, {String? job}) {
    final counters = _testCounters.firstMatch(record);
    if (counters == null) return;
    final passed = int.parse(counters.group(1)!);
    final failed = int.tryParse(counters.group(2) ?? '') ?? 0;
    final target = job ?? _phaseJob;
    _reporter.update(
      target == null ? 0 : (_stepsDoneByJob[target] ?? 0),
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

  /// A job settled (ran, failed or was skipped), moving the plan forward. The
  /// settle event carries the phase job's count — the settle API has no
  /// per-job label — so the progress line keeps moving as jobs complete.
  void jobSettled({required String outcome}) {
    _jobsSettled += 1;
    _reporter.update(
      _phaseJob == null ? 0 : (_stepsDoneByJob[_phaseJob] ?? 0),
      detail: 'job $_jobsSettled/$_jobsTotal settled: $outcome',
      force: true,
    );
  }

  /// Ends the run with the exit code the gate returns.
  void end(int exitCode, {String? outcome}) {
    _reporter.end(exitCode: exitCode, outcome: outcome);
  }
}
