/// Executes a [WorkflowPlan] on the machine this is running on.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'expression.dart';
import 'model.dart';
import 'plan.dart';

/// The verdict for one step.
class StepResult {
  StepResult({
    required this.name,
    required this.seconds,
    required this.exitCode,
    this.output = const <String>[],
    this.skippedReason,
  });

  final String name;
  final double seconds;
  final int? exitCode;
  final List<String> output;
  final String? skippedReason;

  bool get ran => exitCode != null;
  bool get passed => exitCode == 0;
}

/// The verdict for one job (one matrix combination).
class JobResult {
  JobResult({
    required this.workflowFile,
    required this.jobId,
    required this.matrix,
    required this.steps,
    required this.notes,
    required this.seconds,
  });

  final String workflowFile;
  final String jobId;
  final Map<String, String> matrix;
  final List<StepResult> steps;
  final List<String> notes;
  final double seconds;

  bool get failed => steps.any((step) => step.ran && !step.passed);

  /// True when the job finished but a step could not be reproduced locally.
  bool get partial => !failed && notes.isNotEmpty;

  /// A job that produced a verdict at all.
  bool get passed => !failed;

  String get status {
    if (failed) return 'FAIL';
    if (partial) return 'PARTIAL';
    return 'PASS';
  }

  String get label {
    if (matrix.isEmpty) return jobId;
    return '$jobId [${matrix.entries.map((e) => '${e.key}=${e.value}').join(',')}]';
  }
}

/// Runs jobs in dependency order, carrying `needs` outputs between them.
class LocalCiRunner {
  LocalCiRunner({
    required this.repoRoot,
    required this.runnerTemp,
    this.baseBranch,
    this.headBranch,
    this.commit,
    this.eventName,
    this.verbose = true,
    this.keepGoing = false,
    this.onEvent,
  });

  final String repoRoot;
  final Directory runnerTemp;
  final String? baseBranch;
  final String? headBranch;
  final String? commit;

  /// The event being simulated, for `${{ github.event_name }}`.
  final String? eventName;
  final bool verbose;

  /// When true a failing job does not end the plan; its dependents are still
  /// skipped, but unrelated jobs keep their verdict.
  final bool keepGoing;
  final void Function(String line)? onEvent;

  final Map<String, Map<String, String>> _jobOutputs =
      <String, Map<String, String>>{};

  /// Runs every job in [plan], stopping the plan at the first failing job so
  /// the result mirrors CI, where a failed `needs` skips its dependents.
  Future<List<JobResult>> runPlan(WorkflowPlan plan) async {
    final results = <JobResult>[];
    for (final planned in plan.jobs) {
      final needsFailed = planned.job.needs.any(
        (need) => results.any((r) => r.jobId == need && r.failed),
      );
      if (needsFailed) {
        _emit('  ${planned.label}: SKIP (a `needs` job failed)');
        continue;
      }
      final result = await runJob(planned);
      results.add(result);
      if (result.failed && !keepGoing) break;
    }
    return results;
  }

  /// Runs one job's steps.
  Future<JobResult> runJob(PlannedJob planned) async {
    final stopwatch = Stopwatch()..start();
    final steps = <StepResult>[];
    final notes = <String>[];

    // `env:` declared on the workflow, then on the job: both are visible to a
    // step's `${{ env.X }}` and exported to its process.
    final declaredEnv = <String, String>{};
    for (final entry in <MapEntry<String, String>>[
      ...planned.workflowEnv.entries,
      ...planned.job.env.entries,
    ]) {
      declaredEnv[entry.key] = _expandOrKeep(
        entry.value,
        ExpressionContext(
          repoRoot: repoRoot,
          runnerTemp: runnerTemp,
          baseBranch: baseBranch,
          headBranch: headBranch,
          commit: commit,
          eventName: eventName,
          workflowFile: planned.workflowFile,
          matrix: planned.matrix,
          env: declaredEnv,
          needsOutputs: _jobOutputs,
        ),
      );
    }

    var jobEnv = <String, String>{};
    _emit('');
    _emit('▶ ${planned.workflowFile} :: ${planned.label}');

    for (final step in planned.job.steps) {
      if (step.isToolchainAction) {
        // The local toolchain already provides what these actions install, so
        // satisfying them is the expected case, not a gap in the run.
        continue;
      }
      if (step.isUnsupportedAction) {
        notes.add('${step.name}: `${step.uses}` cannot run locally');
        continue;
      }
      if (!step.isRunnable) continue;

      final context = ExpressionContext(
        repoRoot: repoRoot,
        runnerTemp: runnerTemp,
        baseBranch: baseBranch,
        headBranch: headBranch,
        commit: commit,
        eventName: eventName,
        workflowFile: planned.workflowFile,
        matrix: planned.matrix,
        env: <String, String>{...declaredEnv, ...jobEnv},
        needsOutputs: _jobOutputs,
      );

      String script;
      String? workingDirectory;
      Map<String, String> stepEnv;
      try {
        script = context.expand(step.run!);
        workingDirectory = step.workingDirectory == null
            ? null
            : context.expand(step.workingDirectory!);
        stepEnv = context.expandAll(step.env);
      } on UnsupportedExpression catch (error) {
        notes.add('${step.name}: skipped ($error)');
        steps.add(
          StepResult(
            name: step.name,
            seconds: 0,
            exitCode: null,
            skippedReason: error.toString(),
          ),
        );
        continue;
      }

      final outputFile = File(p.join(runnerTemp.path, 'github_output'));
      final envFile = File(p.join(runnerTemp.path, 'github_env'));
      outputFile.writeAsStringSync('');
      envFile.writeAsStringSync('');

      final cwd = workingDirectory == null
          ? repoRoot
          : p.normalize(p.join(repoRoot, workingDirectory));
      final result = await _runStep(
        name: step.name,
        script: script,
        cwd: cwd,
        env: <String, String>{
          ...declaredEnv,
          ...jobEnv,
          ...stepEnv,
          'GITHUB_OUTPUT': outputFile.path,
          'GITHUB_ENV': envFile.path,
          'RUNNER_TEMP': runnerTemp.path,
          'GITHUB_ACTIONS': 'true',
          'CI': 'true',
        },
      );
      steps.add(result);

      _jobOutputs[planned.job.id] = <String, String>{
        ...?_jobOutputs[planned.job.id],
        ..._parseKeyValues(outputFile.readAsStringSync()),
      };
      jobEnv = <String, String>{
        ...jobEnv,
        ..._parseKeyValues(envFile.readAsStringSync()),
      };

      if (!result.passed) {
        _emit(
            '  ✗ ${step.name} (exit ${result.exitCode}, ${_duration(result.seconds)})');
        break;
      }
      _emit('  ✓ ${step.name} (${_duration(result.seconds)})');
    }

    stopwatch.stop();
    return JobResult(
      workflowFile: planned.workflowFile,
      jobId: planned.job.id,
      matrix: planned.matrix,
      steps: steps,
      notes: notes,
      seconds: stopwatch.elapsedMilliseconds / 1000,
    );
  }

  Future<StepResult> _runStep({
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
  }) async {
    final scriptFile = File(
      p.join(
          runnerTemp.path, 'step_${DateTime.now().microsecondsSinceEpoch}.sh'),
    );
    scriptFile.writeAsStringSync('set -eo pipefail\n$script\n');

    final stopwatch = Stopwatch()..start();
    final lines = <String>[];
    final process = await Process.start(
      'bash',
      <String>['--noprofile', '--norc', scriptFile.path],
      workingDirectory: cwd,
      environment: env,
      includeParentEnvironment: true,
      runInShell: false,
    );

    Future<void> pump(Stream<List<int>> stream) async {
      await for (final chunk in stream.transform(utf8.decoder)) {
        for (final line in const LineSplitter().convert(chunk)) {
          lines.add(line);
          if (verbose) _emit('    │ $line');
        }
      }
    }

    await Future.wait(
        <Future<void>>[pump(process.stdout), pump(process.stderr)]);
    final exitCode = await process.exitCode;
    stopwatch.stop();

    return StepResult(
      name: name,
      seconds: stopwatch.elapsedMilliseconds / 1000,
      exitCode: exitCode,
      output: lines,
    );
  }

  /// Reads the `KEY=VALUE` lines GitHub writes to `$GITHUB_OUTPUT` /
  /// `$GITHUB_ENV`. The heredoc form (`KEY<<DELIM`) is supported too.
  static Map<String, String> _parseKeyValues(String contents) {
    final values = <String, String>{};
    final lines = const LineSplitter().convert(contents);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) continue;
      final heredoc =
          RegExp(r'^([A-Za-z_][A-Za-z0-9_]*?)<<(.+)$').firstMatch(line);
      if (heredoc != null) {
        final key = heredoc.group(1)!;
        final delimiter = heredoc.group(2)!;
        final buffer = <String>[];
        i += 1;
        while (i < lines.length && lines[i] != delimiter) {
          buffer.add(lines[i]);
          i += 1;
        }
        values[key] = buffer.join('\n');
        continue;
      }
      final eq = line.indexOf('=');
      if (eq > 0) values[line.substring(0, eq)] = line.substring(eq + 1);
    }
    return values;
  }

  /// Expands [value], keeping it verbatim when it names a context this run
  /// cannot supply: an `env:` entry is not the place to fail a whole job.
  String _expandOrKeep(String value, ExpressionContext context) {
    try {
      return context.expand(value);
    } on UnsupportedExpression {
      return value;
    }
  }

  void _emit(String line) => onEvent?.call(line);

  static String _duration(double seconds) {
    if (seconds < 60) return '${seconds.toStringAsFixed(1)}s';
    final minutes = seconds ~/ 60;
    final remainder = seconds - minutes * 60;
    return '${minutes}m${remainder.toStringAsFixed(0)}s';
  }
}
