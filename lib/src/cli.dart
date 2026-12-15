/// The `local_ci` command line.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'cleanup.dart';
import 'coverage/command.dart';
import 'hooks/command.dart';
import 'model.dart';
import 'janitor/command.dart';
import 'manifest_check.dart';
import 'plan.dart';
import 'publish_check.dart';
import 'report.dart';
import 'secrets.dart';
import 'tuning.dart';
import 'workspace.dart';
import 'workspace_command.dart';
import 'runner.dart';
import 'workflow_loader.dart';

/// The largest whole minute a `Duration` can hold: it stores microseconds in a
/// signed 64-bit int, so a larger minute count wraps to a tiny window (or a
/// negative one, which disables the idle watchdog entirely).
const int _maxIdleMinutes =
    0x7FFFFFFFFFFFFFFF ~/ Duration.microsecondsPerMinute;

/// Runs the local CI and returns the process exit code.
Future<int> runLocalCi(List<String> arguments) async {
  if (arguments.isNotEmpty) {
    final root = Directory.current.path;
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
      case 'publish-check':
        return PublishCheck(root: root).run(arguments.sublist(1));
      case 'janitor':
        return JanitorCommand().run(arguments.sublist(1));
      case 'coverage':
        return CoverageCommand(root: root).run(arguments.sublist(1));
      case 'hooks':
        return HooksCommand(root: root).run(arguments.sublist(1));
    }
  }

  final parser = ArgParser()
    ..addOption('repo',
        abbr: 'r',
        defaultsTo: '.',
        help: 'Repository to gate (defaults to the cwd).')
    ..addMultiOption('workflow',
        help: 'Restrict to workflow files (repeatable, comma-separated).')
    ..addMultiOption('job',
        abbr: 'j', help: 'Restrict to job ids (repeatable, comma-separated).')
    ..addOption('base',
        defaultsTo: 'origin/master',
        help: 'Branch the PR targets (supplies github.base_ref).')
    ..addOption('head',
        defaultsTo: 'HEAD',
        help: 'Branch under test (supplies github.head_ref).')
    ..addFlag('diff-only',
        negatable: false,
        help: 'Grade only the files the diff touches instead of the whole '
            'scope a PR run judges. Leaves github.base_ref empty, which is how '
            'each workflow picks the pushed-range scope. Combine with --before '
            'to name the commit the range starts at.')
    ..addOption('before',
        help: 'Commit the simulated push started from, for '
            'github.event.before. Defaults to the merge base with --base, '
            'which is the range a local run judges.')
    ..addOption('merge-with',
        help:
            'Merge this ref into the checkout first, in a throwaway worktree.')
    ..addOption('event',
        defaultsTo: 'pull_request',
        help: 'GitHub event to simulate: pull_request (default) or push.')
    ..addFlag('include-mutation',
        negatable: false, help: 'Also run the mutation sweeps (hours).')
    ..addFlag('mutation',
        negatable: false,
        help: 'Run only the mutation chain: the scope census, the shards and '
            'the grader that consumes their reports.')
    ..addFlag('run-off-platform',
        negatable: false,
        help: 'Run jobs whose `runs-on:` names another OS instead of '
            'reporting them INCONCLUSIVE-OFF-PLATFORM. Each such job runs '
            'natively here and every verdict carries the OS it was written '
            'for; a step needing that OS\'s tooling fails honestly.')
    ..addFlag('dry-run',
        negatable: false,
        help: 'Print the plan and its cost hints, run nothing.')
    ..addFlag('plan',
        negatable: false,
        help: 'Alias for --dry-run, as the earlier scripts had.')
    ..addFlag('keep-going',
        negatable: false, help: 'Keep running unrelated jobs after one fails.')
    ..addFlag('list',
        negatable: false,
        help: 'List the workflows and jobs found, run nothing.')
    ..addFlag('json',
        negatable: false, help: 'Print the machine-readable report.')
    ..addFlag('quiet',
        abbr: 'q',
        negatable: false,
        help: 'Print the report only, not each step.')
    ..addOption('parallel',
        defaultsTo: '1',
        help: 'How many jobs to run at once. Above 1, each job gets its own '
            'worktree so two jobs cannot write the same working files.')
    ..addOption('jobs',
        help: 'Alias of --parallel: how many jobs to run at once.')
    ..addOption('test-concurrency',
        help: 'Cap the concurrency of a bare `dart test` / `flutter test` in '
            'every step (env LOCAL_CI_TEST_CONCURRENCY). --optimal defaults '
            'it to 2, the shared-host cap.')
    ..addFlag('optimal',
        negatable: false,
        help: 'Choose --parallel from this machine: one job per core, one core '
            'left free, and no more than the memory allows.')
    ..addOption('timeout',
        help: 'Kill any step still running after this many seconds. A killed '
            'step fails the job, naming the timeout.')
    ..addOption('step-timeout',
        help: 'The hard ceiling for one step (default 45m). Accepts seconds '
            'or a duration such as 45m; --timeout is its old spelling.')
    ..addOption('idle-timeout',
        help: 'Kill a step that emits no output for this long (default 15m, '
            'env LOCAL_CI_STEP_IDLE_MINUTES). The run then exits 4, because a '
            'silent step is inconclusive, not red.')
    ..addOption('min-free-mb',
        help: 'Abort with exit 4 before running jobs when the volume has less '
            'than this many MB free (default 256, env LOCAL_CI_MIN_FREE_MB; '
            '0 disables the guard).')
    ..addFlag('allow-clean',
        negatable: false,
        help: 'Run `flutter clean` / `pub cache clean` lines instead of '
            'skipping them. Off by default: the cache is the host\'s.')
    ..addFlag('keep-worktree',
        negatable: false,
        help: 'Leave the throwaway merge and per-job worktrees on disk.')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('local_ci: ${error.message}\n');
    stderr.writeln(parser.usage);
    return 2;
  }

  if (args['help'] as bool) {
    stdout.writeln('${parser.usage}\n$_subcommandsHelp');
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
    Process.runSync(
      'git',
      <String>[
        '-C',
        repoRoot,
        'worktree',
        'remove',
        '--force',
        mergeWorktree.path
      ],
    );
    Process.runSync('git', <String>['-C', repoRoot, 'worktree', 'prune']);
  }

  // An abort skips the finally below, so the same undo work is registered
  // with the signal handler. Newest-first order removes the worktree before
  // the temp directory that holds it.
  cleanup.register(removeTemp);
  String runRoot = repoRoot;

  try {
    final mergeWith = args['merge-with'] as String?;
    if (mergeWith != null) {
      final merged = await _mergeWorktree(repoRoot, mergeWith, runnerTemp);
      if (merged == null) return 2;
      mergeWorktree = merged;
      cleanup.register(removeMergeWorktree);
      runRoot = merged.path;
      stdout.writeln(
          'merged $mergeWith into a throwaway worktree: ${merged.path}');
    }

    final loader = WorkflowLoader(runRoot);
    final diffOnly = args['diff-only'] as bool;
    final event = args['event'] as String;
    final allWorkflows = loader.loadAll();
    var workflows = loader.loadForEvent(event);
    if (workflows.isEmpty && event == 'pull_request') {
      // A private repo's CI is parked on `workflow_dispatch` while Actions is
      // billing-blocked, so an empty `pull_request` set means "run the parked
      // workflows", not "there is nothing to gate".
      final parked = loader.loadForEvent('workflow_dispatch');
      if (parked.isNotEmpty) {
        stderr.writeln(
            'local_ci: no pull_request workflow found; falling back to workflow_dispatch (private repo CI is parked)');
        workflows = parked;
      }
    }
    final inactive = allWorkflows
        .where((workflow) => !workflow.triggers.contains(event))
        .toList();

    final workflowFilter = _splitAll(args['workflow'] as List<String>);
    if (workflowFilter.isNotEmpty) {
      workflows = workflows
          .where((workflow) => workflowFilter.contains(workflow.file))
          .toList();
    }

    if (workflows.isEmpty) {
      stderr.writeln(
          'local_ci: no $event workflow found under ${p.join(runRoot, '.github/workflows')}');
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
    final plans = PlanBuilder(
      includeMutationSweeps: (args['include-mutation'] as bool) || mutationOnly,
      jobFilter: _splitAll(args['job'] as List<String>),
      mutationOnly: mutationOnly,
      runOffPlatform: args['run-off-platform'] as bool,
    ).build(workflows);

    if (plans.isEmpty) {
      stderr.writeln('local_ci: the plan is empty — check --job / --workflow');
      return 2;
    }

    final requested = int.tryParse(
        (args['jobs'] as String?) ?? (args['parallel'] as String? ?? '1'));
    if (requested == null || requested < 1) {
      stderr.writeln('local_ci: --parallel/--jobs needs a positive integer');
      return 2;
    }
    final testConcurrencyArg = (args['test-concurrency'] as String?) ??
        Platform.environment['LOCAL_CI_TEST_CONCURRENCY'];
    final testConcurrency = testConcurrencyArg != null
        ? int.tryParse(testConcurrencyArg)
        : (args['optimal'] as bool ? 2 : null);
    if (testConcurrencyArg != null &&
        (testConcurrency == null || testConcurrency < 1)) {
      stderr.writeln('local_ci: --test-concurrency needs a positive integer');
      return 2;
    }
    var parallelism = requested;
    if (args['optimal'] as bool) {
      parallelism = optimalParallelism(testConcurrency: testConcurrency ?? 1);
      stderr.writeln('local_ci: --optimal chose --parallel $parallelism '
          '(${Platform.numberOfProcessors} cores, '
          '${_describeMemory()}, '
          'test concurrency ${testConcurrency ?? 1})');
    }
    final timeout =
        (args['step-timeout'] as String?) ?? args['timeout'] as String?;
    final stepTimeout = timeout == null ? null : parseDurationSeconds(timeout);
    if (timeout != null && (stepTimeout == null || stepTimeout < 1)) {
      stderr.writeln(
          'local_ci: --timeout/--step-timeout needs a positive duration');
      return 2;
    }
    final idleArg = args['idle-timeout'] as String?;
    int? idleTimeout;
    if (idleArg != null) {
      idleTimeout = parseDurationSeconds(idleArg);
      if (idleTimeout == null || idleTimeout < 1) {
        stderr.writeln('local_ci: --idle-timeout needs a positive duration');
        return 2;
      }
    } else {
      final raw = Platform.environment['LOCAL_CI_STEP_IDLE_MINUTES'];
      final minutes = raw == null ? null : int.tryParse(raw.trim());
      if (minutes != null && minutes < 0) {
        stderr.writeln(
            'local_ci: LOCAL_CI_STEP_IDLE_MINUTES needs a non-negative integer');
        return 2;
      }
      if (minutes != null && minutes > _maxIdleMinutes) {
        stderr.writeln('local_ci: LOCAL_CI_STEP_IDLE_MINUTES is too large');
        return 2;
      }
      if (minutes != null) {
        // 0 disables the idle watchdog; unset keeps the runner's 15m default.
        idleTimeout = Duration(minutes: minutes).inSeconds;
      }
    }

    if ((args['dry-run'] as bool) || (args['plan'] as bool)) {
      stdout.write(renderPlan(plans));
      stdout.write(
          renderScopeNotice(<CiWorkflow>[...workflows, ...inactive], plans));
      return 0;
    }

    final minFreeRaw = (args['min-free-mb'] as String?) ??
        Platform.environment['LOCAL_CI_MIN_FREE_MB'] ??
        '256';
    final minFreeMb = int.tryParse(minFreeRaw);
    if (minFreeMb == null || minFreeMb < 0) {
      stderr.writeln('local_ci: --min-free-mb needs a non-negative integer');
      return 2;
    }
    if (minFreeMb > 0) {
      final free = freeDiskMb(runRoot);
      if (free != null && free < minFreeMb) {
        stderr.writeln(
            '[zuraffa_ci] DISK-FULL: ${free}MB free on $runRoot is below the '
            '${minFreeMb}MB floor (--min-free-mb / LOCAL_CI_MIN_FREE_MB)');
        return 4;
      }
    }

    final quiet = args['quiet'] as bool;
    // Secrets reach a local run through the environment only; a name that is
    // absent resolves to '' and its step is a neutral skip, never a gap.
    final secrets = resolveSecrets(Platform.environment);
    final masker = SecretMasker(secrets.values);
    // `github.event.before` is a push field; a local run has no push range, so
    // the range it judges is the merge base with the branch it targets. Naming
    // it keeps the scope decision honest instead of leaving it unsupported.
    final baseRef = args['base'] as String;
    if (baseRef.isEmpty) {
      stderr.writeln('local_ci: --base needs a non-empty ref');
      return 2;
    }
    final eventBefore = (args['before'] as String?) ??
        _gitOutput(
          repoRoot,
          <String>['merge-base', baseRef, 'HEAD'],
        );
    // A worktree is checked out at HEAD, so uncommitted changes would be graded
    // as their last commit - a different tree than the one on disk.
    if (parallelism > 1 &&
        JobWorktrees(repoRoot: runRoot, runnerTemp: runnerTemp)
            .hasUncommittedChanges) {
      stderr.writeln(
          'local_ci: --parallel needs a committed tree: a worktree is checked '
          'out at HEAD, so uncommitted changes would not be graded. Commit '
          'them, or use --merge-with to grade a merge in a clean worktree.');
      return 2;
    }

    final runner = LocalCiRunner(
      repoRoot: runRoot,
      runnerTemp: runnerTemp,
      baseBranch: diffOnly ? null : _branchName(baseRef),
      headBranch: args['head'] as String?,
      commit: _gitOutput(repoRoot, const <String>['rev-parse', 'HEAD']),
      eventName: event,
      eventBefore: eventBefore,
      verbose: !quiet,
      keepGoing: args['keep-going'] as bool,
      parallelism: parallelism,
      stepTimeoutSeconds: stepTimeout,
      idleTimeoutSeconds: idleTimeout,
      allowClean: args['allow-clean'] as bool,
      testConcurrency: testConcurrency,
      secrets: secrets,
      masker: masker,
      onEvent: quiet ? null : stdout.writeln,
    )..keepWorktrees = args['keep-worktree'] as bool;

    final results = <JobResult>[];
    var failedJobs = 0;
    for (final plan in plans) {
      final planResults = await runner.runPlan(plan);
      results.addAll(planResults);
      if (planResults.any((result) => result.blocking)) failedJobs += 1;
    }

    if (args['json'] as bool) {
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
    if (results.any((result) => result.hung)) return 4;
    if (failedJobs > 0) return 1;
    if (results.isNotEmpty && results.every((result) => result.offPlatform)) {
      return 3;
    }
    return 0;
  } on CiConfigError catch (error) {
    stderr.writeln('local_ci: $error');
    return 2;
  } finally {
    if (mergeWorktree != null && !keepWorktree) {
      await _git(repoRoot,
          <String>['worktree', 'remove', '--force', mergeWorktree.path]);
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

/// Creates a detached worktree at `HEAD` and merges [ref] into it, returning
/// the directory. A conflict is reported and returns null.
Future<Directory?> _mergeWorktree(
    String repoRoot, String ref, Directory runnerTemp) async {
  final directory = Directory(p.join(runnerTemp.path, 'merge'));
  final added = await _git(repoRoot,
      <String>['worktree', 'add', '--detach', directory.path, 'HEAD']);
  if (added.exitCode != 0) {
    stderr.writeln(
        'local_ci: could not create the merge worktree\n${added.stderr}');
    return null;
  }
  final merged =
      await _git(directory.path, <String>['merge', '--no-edit', ref]);
  if (merged.exitCode != 0) {
    stderr.writeln(
        'local_ci: merging $ref produced conflicts — the PR is not mergeable\n${merged.stdout}${merged.stderr}');
    await _git(
        repoRoot, <String>['worktree', 'remove', '--force', directory.path]);
    return null;
  }
  return directory;
}

String? _resolveRepoRoot(String candidate) {
  final result =
      _gitSync(candidate, const <String>['rev-parse', '--show-toplevel']);
  if (result == null || result.isEmpty) return null;
  return result;
}

/// GitHub's `base_ref` is the branch NAME (`master`), while `--base` names a
/// git ref (`origin/master`) so `git merge-base` can read it. Strip the remote
/// prefix the workflows add back themselves.
String? _branchName(String? ref) {
  if (ref == null) return null;
  for (final prefix in const <String>[
    'origin/',
    'refs/heads/',
    'refs/remotes/'
  ]) {
    if (ref.startsWith(prefix)) {
      return _branchName(ref.substring(prefix.length));
    }
  }
  return ref.startsWith('remotes/') ? _branchName(ref.substring(8)) : ref;
}

/// Names the memory ceiling `--optimal` used, or says it could not read one.
String _describeMemory() {
  final bytes = totalMemoryBytes();
  if (bytes == null) return 'memory unknown, core count only';
  final gb = (bytes / (1024 * 1024 * 1024)).toStringAsFixed(0);
  return '${gb}GB RAM';
}

String? _gitOutput(String repoRoot, List<String> arguments) =>
    _gitSync(repoRoot, arguments);

String? _gitSync(String repoRoot, List<String> arguments) {
  final result = Process.runSync('git', <String>['-C', repoRoot, ...arguments]);
  if (result.exitCode != 0) return null;
  return result.stdout.toString().trim();
}

Future<ProcessResult> _git(String repoRoot, List<String> arguments) =>
    Process.run('git', <String>['-C', repoRoot, ...arguments]);

/// Every value of a repeatable, comma-separated option, flattened.
Set<String> _splitAll(List<String> values) => <String>{
      for (final value in values)
        for (final part in value.split(','))
          if (part.trim().isNotEmpty) part.trim(),
    };

/// The subcommands the same entrypoint serves as `zci` / `local_ci`.
const String _subcommandsHelp = '''
Subcommands (zci <command> --help for each):
  workspace <format|analyze|test|all|pub-get|pub-upgrade|task> [--packages <glob>]
            [--test-concurrency <N>] [--parallel <N>]
  manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|app>
  publish-check --package <name> --version <semver> [--wait-live] [--wait-seconds 180]
  janitor [--owner <login>] [--repos a,b] [--older-than 30] [--cap 1000]
          [--concurrency 4] [--rate-floor 500] [--dry-run] [--yes] [--json]
  coverage [--min 100] [--lcov <path>] [--exempt-file <glob>]
           [--exempt-declaration <regex>] [--json]
  hooks <install|uninstall|status|run> [--force] [--profile <profile>]''';
