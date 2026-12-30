/// The OS-process half of one workflow step: spawn, pump, watchdog, kill.
///
/// Split out of `runner.dart`, which mixed wave scheduling with process-group
/// spawning and stream pumping. Everything here answers one question: how does
/// a step's process tree run and die on this host?
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../cleanup.dart';
import '../process_group.dart';
import '../script_guard.dart';
import '../secrets.dart';
import '../status.dart' show parseCpuTime;
part 'step/output.dart';
part 'step/group.dart';

/// The process-wide counter that keeps step temp files unique.
///
/// `DateTime.now().microsecondsSinceEpoch` alone is not a name: under
/// `parallelism > 1` two steps can start in the same microsecond, and the
/// second write then overwrites the first's script, wrapper or pid file - so
/// one step runs the other's command, or kills its process group. The counter
/// never repeats inside the process.
int _stepSequence = 0;

/// A collision-free name for one step temp file.
///
/// [stamp] is the microsecond clock (unique across processes), the monotonic
/// sequence is unique inside this process, and together they name every
/// script, wrapper and pid file a step creates.
String stepTempName(String prefix, int stamp, String suffix) =>
    '${prefix}_${stamp}_${_stepSequence++}$suffix';

/// Deletes [file] if it is there, ignoring an already-gone or unremovable file:
/// a leftover temp file must never mask the step's own verdict.
void _deleteQuietly(File file) {
  try {
    if (file.existsSync()) file.deleteSync();
  } on FileSystemException {
    // Best effort: the run's temp tree is removed with the run anyway.
  }
}

/// One heartbeat of a silent step: how long it has been quiet, and what the
/// step's process group CPU did across the sample window.
class StepHeartbeat {
  StepHeartbeat({required this.silence, this.cpuBefore, this.cpuAfter});

  /// How long the step has been quiet: no output and no advancing CPU
  /// evidence. An advancing sample restarts the clock, so a long busy suite
  /// reads as at most one heartbeat interval, not true output silence.
  final Duration silence;

  /// CPU time of the step's process group before the sample window.
  final Duration? cpuBefore;

  /// CPU time after it.
  final Duration? cpuAfter;

  /// True when CPU advanced, false when it was flat, null when unreadable.
  /// Only a readable, unchanged sample is the shape of a hang.
  bool? get cpuAdvancing =>
      cpuBefore == null || cpuAfter == null ? null : cpuAfter! > cpuBefore!;
}

/// Runs one step's script and returns its verdict.
///
/// Every step runs in its own process group, so a kill reaches the whole tree
/// (a hung `dart test` under bash, the mutant runner under that). The idle
/// watchdog and the hard ceiling are armed before the first await, so they can
/// actually preempt.
class StepProcess {
  StepProcess({
    required this.runnerTemp,
    required this.masker,
    required this.emit,
    required this.verbose,
    required this.allowClean,
    required this.testConcurrency,
    this.testTimeout,
    this.idleTimeoutSeconds,
    this.onRecord,
    this.heartbeatInterval,
    this.onHeartbeat,
    this.cpuSample,
    this.heartbeatSampleWindow = const Duration(seconds: 1),
  });

  final Directory runnerTemp;

  /// Redacts every active secret from recorded and printed step output.
  final SecretMasker masker;

  /// Receives every line of runner-level narration.
  final void Function(String line) emit;

  /// When true, each line of step output is echoed as it arrives.
  final bool verbose;

  /// When true, a `flutter clean` / `pub cache clean` line runs as written.
  final bool allowClean;

  /// Cap applied to a bare `dart test` / `flutter test` in a step.
  final int? testConcurrency;

  /// Per-test timeout applied to a bare `dart test` / `flutter test` in a step
  /// (e.g. `90s`). Null leaves the runner's own default.
  final String? testTimeout;

  /// How long a step may go without emitting a byte or advancing its process
  /// group's CPU before the watchdog kills it. `0` disables the idle watchdog.
  final int? idleTimeoutSeconds;

  /// Receives every output record as it arrives, a record ending at `\r` or
  /// `\n`: test runners write their counters `\r`-ended, so a `\n`-only split
  /// would show nothing until the suite exits.
  final void Function(String record)? onRecord;

  /// How often a silent step proves it is alive. Null disables the heartbeat.
  final Duration? heartbeatInterval;

  /// Receives each heartbeat with the CPU evidence for its verdict.
  final void Function(StepHeartbeat beat)? onHeartbeat;

  /// Reads the CPU time of a process group. Injectable so a test can decide
  /// what the heartbeat sees without a real CPU burner.
  final Future<Duration?> Function(int groupId)? cpuSample;

  /// How long the CPU is sampled for before deciding "advancing".
  final Duration heartbeatSampleWindow;

  /// The idle window when the caller does not choose one.
  static const int defaultIdleTimeoutSeconds = 15 * 60;

  /// The hard ceiling when the caller does not choose one.
  static const int defaultStepTimeoutSeconds = 45 * 60;

  Future<StepResult> run({
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
    String? shell,
    bool advisory = false,
    int? timeout,
  }) async {
    final shellExecutable = shell == 'sh' ? 'sh' : 'bash';
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final scriptFile = File(
      p.join(runnerTemp.path, stepTempName('step', stamp, '.sh')),
    );
    final guard = interceptDestructiveCacheCommands(
      script,
      allowClean: allowClean,
    );
    for (final command in guard.skipped) {
      emit(
        '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: '
        '${masker.mask(command)}',
      );
    }
    final withTimeout = testTimeout == null
        ? guard.script
        : applyTestTimeout(guard.script, testTimeout!);
    final effectiveScript = testConcurrency == null
        ? withTimeout
        : applyTestConcurrency(withTimeout, testConcurrency!);
    // GitHub's `sh` shell is `sh -e {0}`: POSIX sh does not define `pipefail`,
    // and a pipeline's status is its last command's there. Bash keeps
    // `-eo pipefail`, matching GitHub's bash shell.
    scriptFile.writeAsStringSync(
      shellExecutable == 'sh'
          ? 'set -e\n$effectiveScript\n'
          : 'set -eo pipefail\n$effectiveScript\n',
    );

    final shellArgs = shellExecutable == 'bash'
        ? <String>['--noprofile', '--norc', scriptFile.path]
        : <String>[scriptFile.path];

    // A step inherits the runner's environment, but never the variables that
    // carry secrets: a workflow reads a secret through `${{ secrets.X }}`,
    // not by finding LOCAL_CI_SECRET_X in its shell.
    final processEnvironment = <String, String>{
      ...withoutLocalCiSecrets(Platform.environment),
      ...env,
    };

    // The primitive spawns the step in its own process group (see
    // lib/src/process_group.dart) and owns the handle: the abort and
    // watchdog paths below signal the whole group through it, so a step's
    // grandchildren die with it. `processEnvironment` is the complete child
    // environment (secrets already stripped), which the primitive takes as-is
    // without inheriting the parent.
    // The per-step scratch script never outlives the step; the same cleanup
    // covers a spawn that throws before there is a handle to own it.
    void deleteScratch() {
      _deleteQuietly(scriptFile);
    }

    final ProcessGroupHandle handle;
    try {
      handle = await spawnProcessGroup(
        shellExecutable,
        shellArgs,
        workingDirectory: cwd,
        environment: processEnvironment,
        // The full map already has secrets stripped: do not inherit the
        // parent's (which would re-add them).
        includeParentEnvironment: false,
      );
    } on ProcessException {
      deleteScratch();
      rethrow;
    }
    final process = handle.process;

    final cleanup = CleanupRegistry.instance;
    // An abort must take the step's whole tree with it. The primitive owns the
    // group (the step leads it under setsid/the wrapper), so terminating the
    // handle signals every member; the grace lets a cleanup handler run before
    // the SIGKILL escalation. The runner's own group is never targeted because
    // the step is in a group of its own.
    Future<void> abortStep() async {
      await handle.terminate(grace: abortGracePeriod);
    }

    cleanup.register(abortStep);
    try {
      final stopwatch = Stopwatch()..start();
      final activity = Stopwatch()..start();
      final lines = StepOutputBuffer();
      for (final command in guard.skipped) {
        lines.add(
          '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: ${masker.mask(command)}',
        );
      }

      Future<void> pump(Stream<List<int>> stream) async {
        // Line-buffered so a secret split across two stream chunks is still
        // masked as one value, and so a partial line is not recorded twice.
        final buffer = StringBuffer();
        // The progress records are split independently of the recorded lines:
        // a `\r` ends a record but must not change what the output keeps.
        final records = StringBuffer();
        void record(String line) {
          final masked = masker.mask(line);
          lines.add(masked);
          if (verbose) emit('    │ $masked');
        }

        void recordEvents(String text) {
          if (onRecord == null) return;
          records.write(text);
          var pending = records.toString();
          var end = recordEnd(pending);
          while (end != -1) {
            final event = pending.substring(0, end);
            // The progress lane is output too: mask before it leaves, exactly
            // like the recorded line above.
            if (event.isNotEmpty) onRecord!(masker.mask(event));
            pending = pending.substring(end + 1);
            end = recordEnd(pending);
          }
          records
            ..clear()
            ..write(pending);
        }

        await for (final chunk in stream.transform(
          const Utf8Decoder(allowMalformed: true),
        )) {
          activity.reset();
          recordEvents(chunk);
          buffer.write(chunk);
          var text = buffer.toString();
          var newline = text.indexOf('\n');
          while (newline != -1) {
            record(text.substring(0, newline));
            text = text.substring(newline + 1);
            newline = text.indexOf('\n');
          }
          buffer
            ..clear()
            ..write(text);
        }
        final remainder = buffer.toString();
        if (remainder.isNotEmpty) record(remainder);
        final trailing = records.toString();
        if (trailing.isNotEmpty) onRecord?.call(masker.mask(trailing));
      }

      final drained = Future.wait(<Future<void>>[
        pump(process.stdout),
        pump(process.stderr),
      ]).then((_) => process.exitCode);
      final finished = Completer<void>();
      // The watchdog only needs to know the step ended. An error from the
      // pump is kept for the `drained` await below: attaching an error handler
      // here stops it from surfacing as an unhandled async error too.
      unawaited(
        drained.then(
          (_) => finished.complete(),
          onError: (Object _, StackTrace _) {
            if (!finished.isCompleted) finished.complete();
          },
        ),
      );

      final idle = idleTimeoutSeconds ?? defaultIdleTimeoutSeconds;
      final hard = timeout ?? defaultStepTimeoutSeconds;
      final killed = Completer<String>();
      final watchdog = Timer.periodic(const Duration(milliseconds: 100), (
        timer,
      ) {
        if (finished.isCompleted) {
          timer.cancel();
          return;
        }
        final idleExpired = idleWindowExpired(activity.elapsed, idle);
        final hardExpired = hardCeilingExpired(stopwatch.elapsed, hard);
        if (idleExpired || hardExpired) {
          timer.cancel();
          if (!killed.isCompleted) {
            killed.complete(idleExpired ? 'idle' : 'hard');
          }
        }
      });

      // A silent compile or a long suite emits nothing for minutes: the
      // heartbeat samples the step's process group CPU so a reader can tell
      // alive-quiet (CPU advancing) from a suspected hang (CPU flat) before
      // the idle watchdog fires, and an advancing sample restarts the idle
      // window so the watchdog never kills a working step. The evidence
      // protects the watchdog, not the display, so the timer is armed by the
      // interval alone and [onHeartbeat] is an optional consumer. The sample
      // is awaited between ticks, and a tick that lands while one is still
      // sampling is dropped.
      final heartbeatWindow = heartbeatInterval;
      Timer? heartbeat;
      var sampling = false;
      if (heartbeatWindow != null) {
        heartbeat = Timer.periodic(heartbeatWindow, (_) async {
          if (finished.isCompleted || sampling) return;
          final silence = activity.elapsed;
          if (silence < heartbeatWindow) return;
          sampling = true;
          try {
            final group = handle.pgid ?? process.pid;
            final sample = cpuSample ?? processGroupCpuTime;
            final before = await sample(group);
            await Future<void>.delayed(heartbeatSampleWindow);
            final after = await sample(group);
            if (finished.isCompleted) return;
            final beat = StepHeartbeat(
              silence: silence,
              cpuBefore: before,
              cpuAfter: after,
            );
            // A silent step that still burns CPU is working, not hung: CPU
            // evidence restarts the idle window exactly like a byte of output
            // does, so a long suite is not killed mid-run. A flat or
            // unreadable sample proves nothing and leaves the clock alone.
            if (beat.cpuAdvancing ?? false) activity.reset();
            onHeartbeat?.call(beat);
          } on Object {
            // An unreadable sample proves nothing; a heartbeat is evidence,
            // never a verdict, so it must not decide the run either.
          } finally {
            sampling = false;
          }
        });
      }

      // The watchdog is armed before the first await, so it can actually
      // preempt: awaiting the drained stream first would let a hung step run
      // forever and then be "checked" against a bound that had already expired.
      final Object outcome;
      try {
        outcome = await Future.any<Object>(<Future<Object>>[
          drained,
          killed.future,
        ]);
      } finally {
        // A pump error (a broken pipe, an undecodable chunk) throws out of the
        // await above; without the finally the 100ms watchdog timer would keep
        // firing for the rest of the run.
        watchdog.cancel();
        heartbeat?.cancel();
      }

      int exitCode;
      var timedOut = false;
      var hung = false;
      if (outcome is String) {
        if (outcome == 'idle') {
          hung = true;
          lines.add('idle for ${idle}s - killed the process group');
          emit('    │ step was idle for ${idle}s - killing its process group');
        } else {
          timedOut = true;
          lines.add('timed out after ${hard}s');
          emit('    │ step exceeded ${hard}s - killing its process group');
        }
        // The primitive owns the group, so the signals hit the whole tree: the
        // step is in a group of its own (never the runner's), and a step that
        // ignores SIGTERM still dies with its grandchildren. The bounded drains
        // keep the exit-code contract: the real code when the tree drains, else
        // 124.
        handle.signalTerminate();
        try {
          exitCode = await drained.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Escalate after the grace period: a process that ignores SIGTERM
          // must not outlive the step.
          handle.signalKill();
          try {
            exitCode = await drained.timeout(const Duration(seconds: 5));
          } on TimeoutException {
            exitCode = 124;
          }
        }
      } else {
        exitCode = outcome as int;
      }
      stopwatch.stop();

      return StepResult(
        name: name,
        seconds: stopwatch.elapsedMilliseconds / 1000,
        exitCode: exitCode,
        output: lines.toList(),
        timedOut: timedOut,
        hung: hung,
        advisory: advisory && exitCode != 0,
      );
    } finally {
      cleanup.unregister(abortStep);
      // The script is per-step scratch: a shared runnerTemp would otherwise
      // accumulate one set per step forever.
      deleteScratch();
    }
  }
}
