/// The `local_ci` command line.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'model.dart';
import 'plan.dart';
import 'report.dart';
import 'runner.dart';
import 'workflow_loader.dart';

/// Runs the local CI and returns the process exit code.
Future<int> runLocalCi(List<String> arguments) async {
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
    ..addOption('merge-with',
        help:
            'Merge this ref into the checkout first, in a throwaway worktree.')
    ..addOption('event',
        defaultsTo: 'pull_request',
        help: 'GitHub event to simulate: pull_request (default) or push.')
    ..addFlag('include-mutation',
        negatable: false, help: 'Also run the mutation sweeps (hours).')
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
    ..addFlag('keep-worktree',
        negatable: false, help: 'Leave the throwaway merge worktree on disk.')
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
    stdout.writeln(parser.usage);
    return 0;
  }

  final repoRoot = _resolveRepoRoot(args['repo'] as String);
  if (repoRoot == null) {
    stderr.writeln('local_ci: not a git repository: ${args['repo']}');
    return 2;
  }

  final runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_');
  String runRoot = repoRoot;
  Directory? mergeWorktree;

  try {
    final mergeWith = args['merge-with'] as String?;
    if (mergeWith != null) {
      final merged = await _mergeWorktree(repoRoot, mergeWith, runnerTemp);
      if (merged == null) return 2;
      mergeWorktree = merged;
      runRoot = merged.path;
      stdout.writeln(
          'merged $mergeWith into a throwaway worktree: ${merged.path}');
    }

    final loader = WorkflowLoader(runRoot);
    final event = args['event'] as String;
    final allWorkflows = loader.loadAll();
    var workflows = loader.loadForEvent(event);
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
          'local_ci: no pull_request workflow found under ${p.join(runRoot, '.github/workflows')}');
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

    final plans = PlanBuilder(
      includeMutationSweeps: args['include-mutation'] as bool,
      jobFilter: _splitAll(args['job'] as List<String>),
    ).build(workflows);

    if (plans.isEmpty) {
      stderr.writeln('local_ci: the plan is empty — check --job / --workflow');
      return 2;
    }

    if ((args['dry-run'] as bool) || (args['plan'] as bool)) {
      stdout.write(renderPlan(plans));
      stdout.write(
          renderScopeNotice(<CiWorkflow>[...workflows, ...inactive], plans));
      return 0;
    }

    final quiet = args['quiet'] as bool;
    final runner = LocalCiRunner(
      repoRoot: runRoot,
      runnerTemp: runnerTemp,
      baseBranch: args['base'] as String?,
      headBranch: args['head'] as String?,
      commit: _gitOutput(repoRoot, const <String>['rev-parse', 'HEAD']),
      eventName: event,
      verbose: !quiet,
      keepGoing: args['keep-going'] as bool,
      onEvent: quiet ? null : stdout.writeln,
    );

    final results = <JobResult>[];
    var failedJobs = 0;
    for (final plan in plans) {
      final planResults = await runner.runPlan(plan);
      results.addAll(planResults);
      if (planResults.any((result) => result.failed)) failedJobs += 1;
    }

    if (args['json'] as bool) {
      stdout.writeln(
          renderJson(repoRoot: runRoot, results: results, plans: plans));
    } else {
      stdout.write(renderResults(results));
    }
    return failedJobs == 0 ? 0 : 1;
  } finally {
    if (mergeWorktree != null && !(args['keep-worktree'] as bool)) {
      _git(repoRoot,
          <String>['worktree', 'remove', '--force', mergeWorktree.path]);
    }
    try {
      if (runnerTemp.existsSync()) runnerTemp.deleteSync(recursive: true);
    } on FileSystemException {
      // A locked temp directory is not worth failing the verdict over.
    }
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
