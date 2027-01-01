/// The `local_ci` command line.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'api_golden.dart';
import 'app_gate.dart';
import 'cleanup.dart';
import 'coverage/command.dart';
import 'file_length_check.dart';
import 'hooks/command.dart';
import 'init.dart';
import 'model.dart';
import 'janitor/command.dart';
import 'manifest_check.dart';
import 'plan.dart';
import 'progress.dart';
import 'proof/command.dart';
import 'deps.dart';
import 'publish_check.dart';
import 'release_audit.dart';
import 'report.dart';
import 'reusable_workflows.dart';
import 'run_progress.dart';
import 'secrets.dart';
import 'command_progress.dart';
import 'status.dart';
import 'strings.dart';
import 'sweep_progress.dart';
import 'train_runner.dart';
import 'tuning.dart';
import 'version.dart';
import 'workspace.dart';
import 'workspace_command.dart';
import 'zorphy.dart';
import 'runner.dart';
import 'workflow_loader.dart';

part 'cli/git.dart';
part 'cli/options.dart';
part 'cli/settings.dart';

String? _outerOffPlatform(Map<String, String> environment) {
  final value = environment['ZCI_OFF_PLATFORM'];
  if (value == null || value.trim().isEmpty) return null;
  return normalizeOsName(value);
}

/// Runs the local CI and returns the process exit code.
Future<int> runLocalCi(List<String> arguments) async {
  // `version` answers before the floor: it is how a caller asks whether a
  // floor is met, and even a too-old engine must be able to say what it is.
  if (arguments.isNotEmpty && arguments.first == 'version') {
    return runVersionCommand(arguments.sublist(1));
  }
  // --help is not a run: an unmet floor must never make the remedy unreadable.
  final wantsHelp = arguments.contains('--help') || arguments.contains('-h');
  if (!wantsHelp) {
    final floorError = engineFloorError(Platform.environment);
    if (floorError != null) {
      stderr.writeln(floorError);
      return 2;
    }
  }

  if (arguments.isNotEmpty) {
    final root = Directory.current.path;
    final offPlatformOs = _outerOffPlatform(Platform.environment);
    switch (arguments.first) {
      case 'workspace':
        return WorkspaceCommand(root: root).run(arguments.sublist(1));
      case 'manifest-check':
        final manifestCheck = ManifestCheck(root: root);
        try {
          return await manifestCheck.run(arguments.sublist(1));
        } finally {
          manifestCheck.close();
        }
      case 'file-length-check':
        return FileLengthCheck(root: root).run(arguments.sublist(1));
      case 'proof-check':
        return ProofCheckCommand(root: root).run(arguments.sublist(1));
      case 'publish-check':
        return PublishCheck(root: root).run(arguments.sublist(1));
      case 'deps':
        final deps = Deps(root: root);
        try {
          return await deps.run(arguments.sublist(1));
        } finally {
          deps.close();
        }
      case 'janitor':
        return JanitorCommand().run(arguments.sublist(1));
      case 'release-audit':
        final audit = ReleaseAudit(root: root);
        try {
          return await audit.run(arguments.sublist(1));
        } finally {
          audit.close();
        }
      case 'coverage':
        return CoverageCommand(
          root: root,
          offPlatformOs: offPlatformOs,
        ).run(arguments.sublist(1));
      case 'hooks':
        return HooksCommand(root: root).run(arguments.sublist(1));
      case 'app-gate':
        return AppGate(
          root: root,
          offPlatformOs: offPlatformOs,
        ).run(arguments.sublist(1));
      case 'init':
        return ZciInit(root: root).run(arguments.sublist(1));
      case 'api-golden':
        return ApiGoldenCommand(root: root).run(arguments.sublist(1));
      case 'sweep-progress':
        return runSweepProgressCommand(arguments.sublist(1));
      case 'status':
        return StatusProbe().run(arguments.sublist(1));
      case 'run':
        return runCommand(arguments.sublist(1));
      case 'train':
        return runTrainCommand(arguments.sublist(1));
      case 'zorphy':
        return ZorphyCommand(root: root).run(arguments.sublist(1));
    }
  }

  final parser = _buildParser();

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('local_ci: ${error.message}\n');
    stderr.writeln(parser.usage);
    return 2;
  }

  if (args['help'] as bool) {
    stdout.writeln('${parser.usage}\n\n$_subcommandsHelp');
    return 0;
  }

  if (args['version'] as bool) {
    stdout.writeln(engineVersion);
    return 0;
  }

  final repoRoot = _resolveRepoRoot(args['repo'] as String);
  if (repoRoot == null) {
    stderr.writeln('local_ci: not a git repository: ${args['repo']}');
    return 2;
  }

  final runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_');
  final cleanup = CleanupRegistry.instance;
  final keepWorktree = args['keep-worktree'] as bool;
  Directory? mergeWorktree;
  void removeTemp() {
    if (keepWorktree) return;
    try {
      if (runnerTemp.existsSync()) runnerTemp.deleteSync(recursive: true);
    } on FileSystemException {
      // A locked temp directory is not worth failing the verdict over.
    }
  }

  void removeMergeWorktree() {
    if (keepWorktree || mergeWorktree == null) return;
    Process.runSync('git', <String>[
      '-C',
      repoRoot,
      'worktree',
      'remove',
      '--force',
      mergeWorktree.path,
    ]);
    Process.runSync('git', <String>['-C', repoRoot, 'worktree', 'prune']);
  }

  // An abort skips the finally below, so the same undo work is registered
  // with the signal handler. Newest-first order removes the worktree before
  // the temp directory that holds it.
  cleanup.register(removeTemp);
  String runRoot = repoRoot;
  RunProgress? runProgress;
  var progressEnded = false;

  try {
    final mergeWith = args['merge-with'] as String?;
    if (mergeWith != null) {
      final merged = await _mergeWorktree(repoRoot, mergeWith, runnerTemp);
      if (merged == null) return 2;
      mergeWorktree = merged;
      cleanup.register(removeMergeWorktree);
      runRoot = merged.path;
      stdout.writeln(
        'merged $mergeWith into a throwaway worktree: ${merged.path}',
      );
    }

    // A generated caller is often only a SHA-pinned reusable call; fetch the
    // pinned sources first so the plan can expand them instead of finding
    // every job step-less. --list only names what the local files hold, so it
    // never pays for the network, and a fetch failure is always named on
    // stderr: a plan that still has local jobs would otherwise hide it.
    final remoteWorkflows = (args['list'] as bool)
        ? const <String, String>{}
        : await resolveRemoteReusableWorkflows(
            repoRoot: runRoot,
            fetch: fetchReusableWorkflow,
            onGap: (message) => stderr.writeln('[zuraffa_ci] $message'),
          );
    final loader = WorkflowLoader(runRoot, remoteWorkflows: remoteWorkflows);
    final diffOnly = args['diff-only'] as bool;
    final event = args['event'] as String;
    final allWorkflows = loader.loadAll();
    var workflows = loader.loadForEvent(event);
    var parkedFallback = false;
    if (workflows.isEmpty && event == 'pull_request') {
      // A private repo's CI is parked on `workflow_dispatch` while Actions is
      // billing-blocked, so an empty `pull_request` set means "run the parked
      // workflows", not "there is nothing to gate". It is a stopgap, not
      // post-merge certification, and it is said out loud.
      final parked = loader.loadForEvent('workflow_dispatch');
      if (parked.isNotEmpty) {
        stderr.writeln(
          'local_ci: MIGRATION-BLOCKED: no pull_request workflow found; '
          'Actions is unavailable in this private repository. Running the '
          'parked workflow_dispatch workflows locally is a stopgap, not '
          'hosted certification.',
        );
        workflows = parked;
        parkedFallback = true;
      }
    }
    final inactive = allWorkflows
        .where((workflow) => !workflow.triggers.contains(event))
        .toList();

    final workflowFilter = splitAll(args['workflow'] as List<String>);
    if (workflowFilter.isNotEmpty) {
      workflows = workflows
          .where((workflow) => workflowFilter.contains(workflow.file))
          .toList();
    }

    if (workflows.isEmpty) {
      stderr.writeln(
        'local_ci: no $event workflow found under ${p.join(runRoot, '.github/workflows')}',
      );
      return 2;
    }

    if (args['list'] as bool) {
      for (final workflow in workflows) {
        stdout.writeln('${workflow.file}  [${workflow.triggers.join(', ')}]');
        for (final job in workflow.jobs.values) {
          final marker = job.isMutationSweep ? ' (mutation sweep)' : '';
          stdout.writeln('  ${job.id}$marker');
        }
      }
      return 0;
    }

    final mutationOnly = args['mutation'] as bool;
    PlanBuilder planBuilder(bool runOffPlatform) => PlanBuilder(
      includeMutationSweeps: (args['include-mutation'] as bool) || mutationOnly,
      jobFilter: splitAll(args['job'] as List<String>),
      mutationOnly: mutationOnly,
      runOffPlatform: runOffPlatform,
    );
    final requestedOffPlatform = args['run-off-platform'] as bool;
    var builder = planBuilder(requestedOffPlatform);
    var plans = builder.build(workflows);
    // A plan where every job targets another OS grades nothing: run it here
    // instead of reporting every job INCONCLUSIVE-OFF-PLATFORM. An explicit
    // --run-off-platform keeps its meaning for a mixed plan, where the jobs
    // that do match this OS already give the run something to grade.
    final nothingTargetsHost =
        plans.isNotEmpty &&
        plans.every((plan) => plan.jobs.every((job) => job.offPlatform));
    if (!requestedOffPlatform && nothingTargetsHost) {
      builder = planBuilder(true);
      plans = builder.build(workflows);
      stderr.writeln(
        '[local_ci] no job targets ${Platform.operatingSystem}: running the '
        'plan off-platform instead of reporting INCONCLUSIVE-OFF-PLATFORM',
      );
    }

    if (plans.isEmpty) {
      final skipped = builder.notes;
      throw CiConfigError(
        'the plan is empty — check --job / --workflow'
        '${skipped.isEmpty ? '' : '\n${skipped.join('\n')}'}',
      );
    }

    final controls = _resolveRunControls(args);
    final parallelism = controls.parallelism;
    final testConcurrency = controls.testConcurrency;
    final stepTimeout = controls.stepTimeout;
    final idleTimeout = controls.idleTimeout;
    final testTimeout = controls.testTimeout;

    // Secrets reach a local run through the environment only. A malformed
    // LOCAL_CI_SECRETS is a usage error, not a silent gap: it fails closed
    // here — above the --plan/--dry-run early return — so a plan with a
    // typo'd secrets value exits 2 with the fix hint instead of planning as
    // if the secrets resolved fine.
    final secrets = Map<String, String>.unmodifiable(() {
      try {
        return resolveSecrets(Platform.environment);
      } on FormatException catch (error) {
        throw CiConfigError(
          '${error.message} --> fix: LOCAL_CI_SECRETS must be a JSON object '
          'like {"GH_TOKEN":"..."} or unset.',
        );
      }
    }());

    if ((args['dry-run'] as bool) || (args['plan'] as bool)) {
      stdout.write(renderPlan(plans));
      stdout.write(
        renderScopeNotice(<CiWorkflow>[...workflows, ...inactive], plans),
      );
      return 0;
    }

    // Full-scope mutation is hosted-only. This is checked before a sweep can
    // start, not left to the mutation engine: the local entrypoint owns the
    // refusal, and a changed slice stays available with no flag.
    if (!(args['allow-local-full'] as bool)) {
      final fullScope = <String>{
        for (final plan in plans)
          for (final planned in plan.jobs)
            if (mutationScopeOf(planned.job) == MutationScope.full)
              '${plan.workflow.file}:${planned.job.id}',
      };
      if (fullScope.isNotEmpty) {
        final named = fullScope.join(', ');
        if (parkedFallback) {
          throw CiConfigError(
            'MIGRATION-BLOCKED: this private repository\'s Actions is '
            'unavailable, and a local full-scope mutation sweep is not the '
            'fallback for hosted certification ($named). Migrate the '
            'repository to hosted Actions, or pass --allow-local-full for an '
            'explicit operator-run.',
          );
        }
        throw CiConfigError(
          'refusing a full-scope local mutation sweep ($named): full '
          'mutation is hosted-only and the hosted PR/push workflows are the '
          'certification path. Run the changed slice instead (zci: '
          '--diff-only; the mutation command itself takes --changed-only / '
          '--changed-since), or pass --allow-local-full for an explicit '
          'operator-run.',
        );
      }
    }

    final minFreeMb = _resolveMinFreeMb(args);
    if (minFreeMb > 0) {
      final free = freeDiskMb(runRoot);
      if (free != null && free < minFreeMb) {
        stderr.writeln(
          '[zuraffa_ci] DISK-FULL: ${free}MB free on $runRoot is below the '
          '${minFreeMb}MB floor (--min-free-mb / LOCAL_CI_MIN_FREE_MB)',
        );
        return 4;
      }
    }

    final quiet = args['quiet'] as bool;
    // With --json the stdout stream must carry exactly the JSON document, so
    // both the runner verbosity and the per-event narration are off (zuraffa_ci#272).
    final json = args['json'] as bool;
    final masker = SecretMasker(secrets.values);
    // `github.event.before` is a push field; a local run has no push range, so
    // the range it judges is the merge base with the branch it targets. Naming
    // it keeps the scope decision honest instead of leaving it unsupported.
    final baseRef = args['base'] as String;
    if (baseRef.isEmpty) {
      throw CiConfigError('--base needs a non-empty ref');
    }
    final eventBefore =
        (args['before'] as String?) ??
        _gitOutput(runRoot, <String>['merge-base', baseRef, 'HEAD']);
    // A worktree is checked out at HEAD, so uncommitted changes would be graded
    // as their last commit - a different tree than the one on disk.
    if (parallelism > 1 &&
        JobWorktrees(
          repoRoot: runRoot,
          runnerTemp: runnerTemp,
        ).hasUncommittedChanges) {
      throw CiConfigError(
        '--parallel needs a committed tree: a worktree is checked out at '
        'HEAD, so uncommitted changes would not be graded. Commit them, or '
        'use --merge-with to grade a merge in a clean worktree.',
      );
    }

    final progressMode = args['progress'] as String;
    final progressFile = args['progress-file'] as String?;
    if (progressMode != 'none') {
      // Progress is diagnostic: it goes to stderr, so --json's document on
      // stdout stays exactly one document and the exit code is untouched.
      runProgress = RunProgress(
        emit: (event) => stderr.writeln(
          progressMode == 'json' ? event.toJsonLine() : renderPlain(event),
        ),
        snapshotPath: progressFile,
      )..start(jobs: plans.fold(0, (total, plan) => total + plan.jobs.length));
    }

    final runner = LocalCiRunner(
      repoRoot: runRoot,
      runnerTemp: runnerTemp,
      baseBranch: diffOnly ? null : _branchName(baseRef),
      headBranch: args['head'] as String?,
      commit: _gitOutput(runRoot, const <String>['rev-parse', 'HEAD']),
      eventName: event,
      eventBefore: eventBefore,
      verbose: !(quiet || json),
      keepGoing: args['keep-going'] as bool,
      parallelism: parallelism,
      stepTimeoutSeconds: stepTimeout,
      idleTimeoutSeconds: idleTimeout,
      testTimeoutSeconds: testTimeout,
      allowClean: args['allow-clean'] as bool,
      testConcurrency: testConcurrency,
      secrets: secrets,
      masker: masker,
      progress: runProgress,
      onEvent: (quiet || json) ? null : stdout.writeln,
    )..keepWorktrees = args['keep-worktree'] as bool;

    // The run header names the engine that produced every verdict below,
    // the way the total ends the run. --json carries it as a field instead.
    if (!json) stdout.writeln(engineHeader);
    final results = <JobResult>[];
    for (final plan in plans) {
      results.addAll(await runner.runPlan(plan));
    }

    if (json) {
      stdout.writeln(
        renderJson(
          repoRoot: runRoot,
          results: results,
          plans: plans,
          masker: masker,
        ),
      );
    } else {
      stdout.write(renderResults(results, masker: masker));
    }
    int code = 0;
    if (results.any(
      (result) => result.blocking && !result.calibrationOnly && !result.hung,
    )) {
      // A real failure is red even when another job hung: the hang is reported
      // in the summary, but it must not turn a red run into an inconclusive one.
      // A job that itself hung stays inconclusive (4) below; a forced
      // off-platform job whose only failures are calibration is not red (#68).
      code = 1;
    } else if (results.any((result) => result.hung)) {
      code = 4;
    } else if (results.any(
      (result) => result.calibrationOnly && !result.continueOnError,
    )) {
      // A continue-on-error job is advisory: its real failure exits 0, so its
      // calibration-only failure must not turn that run into exit 3 either.
      code = 3;
    }
    runProgress?.end(code);
    progressEnded = true;
    return code;
  } on CiConfigError catch (error) {
    runProgress?.end(2, outcome: 'error');
    progressEnded = true;
    stderr.writeln('local_ci: $error');
    return 2;
  } finally {
    // An exception the gate did not decide (a pump error, a git failure) never
    // reached the ends above: the snapshot must still go terminal, or a reader
    // polling --progress-file waits forever on a run that is over.
    if (!progressEnded) runProgress?.end(2, outcome: 'error');
    if (mergeWorktree != null && !keepWorktree) {
      await _git(repoRoot, <String>[
        'worktree',
        'remove',
        '--force',
        mergeWorktree.path,
      ]);
      // A removal git refused would otherwise leave `.git/worktrees` metadata
      // pointing at the directory this finally deletes.
      await _git(repoRoot, <String>['worktree', 'prune']);
    }
    if (!keepWorktree) {
      try {
        if (runnerTemp.existsSync()) runnerTemp.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing the verdict over.
      }
    }
    // Unregistered last: a signal arriving while the removals above are
    // awaited must still find them registered. Their callbacks are guarded by
    // existence checks, so a second run on abort is harmless.
    cleanup.unregister(removeMergeWorktree);
    cleanup.unregister(removeTemp);
  }
}
