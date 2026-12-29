part of '../../runner.dart';

Future<StepResult> _runStep(
  _StepExecutor executor, {
  required String jobLabel,
  required String name,
  required String script,
  required String cwd,
  required Map<String, String> env,
  String? shell,
  bool advisory = false,
  int? timeout,
  int? testTimeout,
}) async {
  final runner = executor.runner;
  final progress = runner.progress;
  progress?.stepStarted(jobLabel, name);
  // The CPU-activity feed protects the idle watchdog, not the progress
  // display: arm it whenever the watchdog is (0 disables it), so a run with
  // `--progress none` still survives a silent CPU-busy step (#131).
  final heartbeatInterval = runner.idleTimeoutSeconds == 0
      ? progress?.heartbeatInterval
      : progress?.heartbeatInterval ?? const Duration(seconds: 30);
  final result =
      await StepProcess(
        runnerTemp: runner.runnerTemp,
        masker: runner.masker,
        emit: runner._emit,
        verbose: runner.verbose,
        allowClean: runner.allowClean,
        testConcurrency: runner.testConcurrency,
        testTimeout: testTimeout == null ? null : '${testTimeout}s',
        idleTimeoutSeconds: runner.idleTimeoutSeconds,
        // Progress reads the same stream the recorded output does, but splits
        // its records on `\r` too: a test runner's counters arrive that way.
        onRecord: (line) => progress?.record(line, job: jobLabel),
        heartbeatInterval: heartbeatInterval,
        heartbeatSampleWindow:
            progress?.heartbeatSampleWindow ?? const Duration(seconds: 1),
        onHeartbeat: progress == null
            ? null
            : (beat) => progress.heartbeat(
                silence: beat.silence,
                cpuBefore: beat.cpuBefore,
                cpuAfter: beat.cpuAfter,
              ),
      ).run(
        name: name,
        script: script,
        cwd: cwd,
        env: env,
        shell: shell,
        advisory: advisory,
        timeout: timeout,
      );
  progress?.stepFinished(jobLabel, name, passed: result.passed);
  return result;
}
