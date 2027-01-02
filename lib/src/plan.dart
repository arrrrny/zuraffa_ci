/// Turns parsed workflows into an ordered, selectable set of local jobs.
library;

import 'dart:io';

import 'model.dart';

/// One job to run locally, with its matrix values already chosen.
class PlannedJob {
  PlannedJob({
    required this.workflowFile,
    required this.job,
    required this.matrix,
    this.workflowEnv = const <String, String>{},
    this.inputs = const <String, String>{},
    this.offPlatform = false,
    this.foreignOs,
  });

  final String workflowFile;
  final CiJob job;

  /// The single matrix combination this plan entry stands for.
  final Map<String, String> matrix;

  /// Workflow-level `env:`, which every job inherits.
  final Map<String, String> workflowEnv;

  /// `inputs.<name>` for this job, supplied by a reusable workflow caller.
  final Map<String, String> inputs;

  /// True when `runs-on:` names an OS this host is not: the job is
  /// inconclusive here rather than faked as a pass or a fail.
  final bool offPlatform;

  /// The OS `runs-on:` targets when it is not this host's, and the run asked
  /// for it anyway (`--run-off-platform`). The job then runs natively and every
  /// one of its results carries a note naming what it was written for.
  final String? foreignOs;

  String get label {
    if (matrix.isEmpty) return job.id;
    final suffix = matrix.entries.map((e) => '${e.key}=${e.value}').join(',');
    return '${job.id} [$suffix]';
  }

  /// A coarse hint for `--dry-run`: the sweeps are the only jobs measured in
  /// hours, everything else in this fleet is minutes.
  String get costHint {
    if (job.isMutationSweep) return 'hours';
    if (job.id.contains('mutation') || job.id.contains('coverage')) {
      return 'tens of minutes';
    }
    if (job.id.contains('scaffold') ||
        job.id.contains('compiles') ||
        job.id.contains('smoke')) {
      return 'minutes (spawns compilers)';
    }
    return 'under a minute to a few minutes';
  }
}

/// The ordered plan for one workflow.
class WorkflowPlan {
  WorkflowPlan({
    required this.workflow,
    required this.jobs,
    required this.notes,
  });

  final CiWorkflow workflow;

  /// Jobs in dependency order (a `needs` target runs before its dependent).
  final List<PlannedJob> jobs;

  /// Why a job was left out, one line each.
  final List<String> notes;
}

/// Builds plans from parsed workflows.
class PlanBuilder {
  PlanBuilder({
    required this.includeMutationSweeps,
    this.jobFilter = const <String>{},
    this.mutationOnly = false,
    this.hostOs,
    this.runOffPlatform = false,
  });

  final bool includeMutationSweeps;

  /// The host's OS (`linux`, `macos`, `windows`) for `runs-on:` comparison.
  /// Defaults to this machine; tests pin it.
  final String? hostOs;

  /// Run a job whose `runs-on:` names another OS instead of reporting it
  /// INCONCLUSIVE-OFF-PLATFORM.
  ///
  /// A fleet whose packages are pure Dart gates them on `ubuntu-latest`, so on
  /// a macOS or Windows host every job used to be inconclusive and the local
  /// run graded nothing. Opting in executes those jobs on this host and labels
  /// each result with the OS it was written for: a step that needs the other
  /// OS's tooling still fails, loudly, and no verdict is presented as though it
  /// came from that OS.
  final bool runOffPlatform;

  String get _hostOs => hostOs ?? Platform.operatingSystem;

  /// Job ids (or `workflow:job`) to restrict the plan to. Empty means every
  /// eligible job.
  final Set<String> jobFilter;

  /// Keep only the mutation jobs — the scope census, the sweeps and the grader
  /// that consumes their reports. Implies the sweeps are in scope.
  final bool mutationOnly;

  final List<String> _notes = <String>[];

  /// Every note the last [build] produced, each prefixed with its workflow
  /// file: what was skipped and why, ready for an empty-plan error.
  List<String> get notes => List<String>.unmodifiable(_notes);

  List<WorkflowPlan> build(List<CiWorkflow> workflows) {
    _notes.clear();
    final plans = <WorkflowPlan>[];
    for (final workflow in workflows) {
      final plan = buildForWorkflow(workflow);
      _notes.addAll(plan.notes.map((note) => '${workflow.file}: $note'));
      if (plan.jobs.isNotEmpty) plans.add(plan);
    }
    return plans;
  }

  WorkflowPlan buildForWorkflow(CiWorkflow workflow) {
    final notes = <String>[];
    // With a filter, run the filtered jobs and everything they transitively
    // need. A selected job consumes `needs.<dep>.outputs` — inlined reusable
    // jobs included, whose ids carry the `<caller>__<callee>` prefix — so
    // dropping the dependency from the run resolved those expressions to
    // nothing and the consumer was skipped with an unsupported expression
    // (zuraffa_ci#443). A mutation sweep dependency is only pulled in when
    // sweeps are enabled, matching the off-rule below.
    final runIds = <String>{};
    if (jobFilter.isEmpty) {
      runIds.addAll(workflow.jobs.keys);
    } else {
      final pending = <String>[];
      for (final job in workflow.jobs.values) {
        if (jobFilter.contains(job.id) ||
            jobFilter.contains('${workflow.file}:${job.id}')) {
          if (runIds.add(job.id)) pending.add(job.id);
        }
      }
      while (pending.isNotEmpty) {
        final id = pending.removeLast();
        final job = workflow.jobs[id];
        if (job == null) continue;
        for (final need in job.needs) {
          if (runIds.contains(need)) continue;
          final needJob = workflow.jobs[need];
          if (needJob == null) continue;
          if (needJob.isMutationSweep && !includeMutationSweeps) continue;
          runIds.add(need);
          pending.add(need);
        }
      }
    }
    final selected = <String, CiJob>{};

    for (final job in workflow.jobs.values) {
      if (!runIds.contains(job.id)) continue;
      final unresolved = job.unresolvedReusableWorkflow;
      if (unresolved != null) {
        notes.add(
          '${job.id}: skipped (reusable workflow $unresolved was not fetched)',
        );
        continue;
      }
      if (mutationOnly &&
          !job.id.toLowerCase().replaceAll('_', '-').contains('mutation')) {
        notes.add('${job.id}: skipped (not a mutation job)');
        continue;
      }
      if (job.isMutationSweep && !includeMutationSweeps) {
        notes.add(
          '${job.id}: skipped (mutation sweep — pass --include-mutation to run it)',
        );
        continue;
      }
      if (job.steps
          .where((step) => step.isRunnable || step.isLocalAction)
          .isEmpty) {
        notes.add('${job.id}: skipped (no runnable step)');
        continue;
      }
      // A job that reads what a sweep wrote cannot be graded without it: the
      // report is what the sweep produces, so running the grader alone turns a
      // locally-green run into a red it invented.
      final needsSweep = job.needs.any(
        (need) => workflow.jobs[need]?.isMutationSweep ?? false,
      );
      if (needsSweep && !includeMutationSweeps) {
        notes.add(
          '${job.id}: skipped (it grades a mutation sweep that is off)',
        );
        continue;
      }
      selected[job.id] = job;
    }

    final ordered = <PlannedJob>[];
    final visited = <String>{};

    void visit(String jobId) {
      if (visited.contains(jobId)) return;
      final job = selected[jobId];
      if (job == null) return;
      // Pre-order: a cycle that re-enters this job stops at the guard above,
      // so the guard set is the visited set and a second `visiting` set (whose
      // removal no test could observe) does not exist.
      visited.add(jobId);
      for (final need in job.needs) {
        if (!selected.containsKey(need)) {
          notes.add('$jobId: its `needs: $need` job is not in this run');
        }
        visit(need);
      }
      for (final combination in job.matrixCombinations) {
        final targetOs = runsOnOs(job.runsOn, matrix: combination);
        final foreign = targetOs != null && targetOs != _hostOs;
        ordered.add(
          PlannedJob(
            workflowFile: workflow.file,
            job: job,
            matrix: combination,
            workflowEnv: workflow.env,
            inputs: job.inputs,
            offPlatform: foreign && !runOffPlatform,
            foreignOs: foreign ? targetOs : null,
          ),
        );
      }
    }

    for (final jobId in selected.keys) {
      visit(jobId);
    }

    return WorkflowPlan(workflow: workflow, jobs: ordered, notes: notes);
  }
}

/// The mutation work one job runs, read from its step commands.
///
/// Hosted CI owns full-scope mutation: a local entrypoint refuses [full]
/// unless an operator explicitly opts in ([changed] and [none] always run).
enum MutationScope {
  /// No mutation command in the job.
  none,

  /// A changed slice: `--changed-only`, `--changed-since`, a diff sweep.
  changed,

  /// The whole scope: a shard fan-out or a full manifest sweep.
  full,
}

/// The names a mutation command is invoked by across the fleet.
const List<String> _mutationCommands = <String>[
  'zmutation_gate',
  'zuraffa_mutation_gate',
  'mutation_test',
  'zuraffa_mutation_test',
];

/// The flags that bound a sweep to the changed slice.
const List<String> _changedSliceFlags = <String>[
  '--changed-only',
  '--changed-since',
  '--emit-changed-config',
];

/// The shell separators that begin a new command inside one run line.
final RegExp _commandSeparators = RegExp(r'&&|\|\||[;|&]');

/// A shell comment: `#` at the start of a word runs to the end of the line.
final RegExp _shellComment = RegExp(r'(^|\s)#.*$');

/// `--emit-changed-config <path>` (or `=<path>`): the changed scope a job
/// writes for the sweep and the grader that follow it. The path may be a
/// quoted word, so a name with spaces is captured whole.
final RegExp _emitChangedConfig = RegExp(
  r'''--emit-changed-config(?:=|\s+)(?:"([^"]*)"|'([^']*)'|(\S+))''',
);

/// One shell word: a quoted string (captured without its quotes) or a bare
/// run of non-space characters.
final RegExp _shellWord = RegExp(r'''"([^"]*)"|'([^']*)'|(\S+)''');

/// The commands of one `run:` block, in execution order: comments dropped,
/// continuations joined, shell separators split.
///
/// A comment ends at the physical newline -- bash does not continue one --
/// so it is dropped before a trailing backslash is read as a continuation:
/// the command on the next line still runs.
Iterable<String> _commandsOf(String run) sync* {
  final joined = StringBuffer();
  for (final rawLine in run.replaceAll('\r\n', '\n').split('\n')) {
    final line = rawLine.replaceFirst(_shellComment, '');
    final continued = line.endsWith(r'\');
    joined.write(continued ? line.substring(0, line.length - 1) : line);
    if (continued) continue;
    for (final command in joined.toString().split(_commandSeparators)) {
      yield command;
    }
    joined.clear();
  }
  final rest = joined.toString();
  if (rest.isNotEmpty) {
    for (final command in rest.split(_commandSeparators)) {
      yield command;
    }
  }
}

/// True when [command] consumes one of the changed-scope config files the
/// job emitted earlier: a sweep or grader that reads the emitted slice is
/// changed-scope even without restating `--changed-only`.
bool _consumesEmittedScope(String command, Set<String> emitted) {
  if (emitted.isEmpty) return false;
  for (final match in _shellWord.allMatches(command)) {
    final word = match.group(1) ?? match.group(2) ?? match.group(3)!;
    if (emitted.contains(word)) return true;
    final eq = word.indexOf('=');
    if (eq >= 0 && emitted.contains(word.substring(eq + 1))) return true;
  }
  return false;
}

/// Classifies the mutation work [job]'s steps run.
///
/// The command text decides, never the job id alone: a job may be named
/// `mutation` without sharding, or carry the shard in its matrix. A
/// mutation-shaped job whose command cannot be read is [MutationScope.full]
/// -- the safe default is never an unbounded sweep -- and any full-scope
/// command outweighs a changed one in the same job: each shell segment is
/// classified on its own, and a comment is not a command. An aggregate grader
/// only reads reports, and a tree-guard restore only cleans up, so neither is
/// a sweep at all. A command that consumes the changed scope the job emitted
/// earlier is a changed slice, the same as one carrying `--changed-only`.
///
/// A compile is not a run: `dart compile exe bin/mutation_test.dart` builds
/// the binary and executes no mutation, so it must not classify its job as a
/// full sweep (#232). A job whose every command compiles a binary is not a
/// mutation sweep either.
bool _isCompileOfMutation(String command) {
  if (!RegExp(r'^\s*dart(?:\s+--[^\s]+)*\s+compile\b').hasMatch(command)) {
    return false;
  }
  // The compiled source is the `.dart` argument; a mutation marker in it
  // means this step builds, never runs, the mutation.
  for (final match in _shellWord.allMatches(command)) {
    final word = match.group(1) ?? match.group(2) ?? match.group(3)!;
    if (word.endsWith('.dart') && _mutationCommands.any(word.contains)) {
      return true;
    }
  }
  return false;
}

/// The packages a `[package]:[executable]` mutation entry point can name.
const Set<String> _mutationPackages = <String>{
  'zuraffa_mutation_gate',
  'zuraffa_mutation_test',
};

/// True when [command] invokes `echo` or `printf`, whose arguments are text
/// and never an invocation of a mutation command (#339).
bool _isEchoOrPrintf(String command) {
  final first = _shellWord.firstMatch(command);
  if (first == null) return false;
  final word = first.group(1) ?? first.group(2) ?? first.group(3)!;
  return word == 'echo' || word == 'printf';
}

/// True when [command] invokes a mutation command rather than merely
/// mentioning one (#339): an echo/printf argument, a `dart run` of an
/// example or unknown script path, or any string carrying a mutation
/// package name as text is not a sweep; a script path naming the real gate
/// CLI mutates (#385). Only a bare mutation executable (or a path to one)
/// or a `dart run` of a mutation package:exe or bare mutation command
/// counts.
bool _invokesMutationCommand(String command) {
  if (_isEchoOrPrintf(command)) return false;
  final words = <String>[];
  for (final match in _shellWord.allMatches(command)) {
    words.add(match.group(1) ?? match.group(2) ?? match.group(3)!);
  }
  if (words.isEmpty) return false;
  final target = _invocationTarget(words);
  if (target == null) return false;
  if (target.contains(':')) {
    final pkg = target.substring(0, target.indexOf(':'));
    return _mutationPackages.contains(pkg);
  }
  final basename = target.contains('/')
      ? target.substring(target.lastIndexOf('/') + 1)
      : target;
  if (basename.endsWith('.dart')) {
    // A script path: the example sweeps nothing and an unknown path is text,
    // but the real gate CLI invoked by script path mutates. Scope the
    // exemption to the example/unknown scripts, not the gate (#385: the
    // blanket exemption misclassified `dart run bin/zmutation_gate.dart
    // ratchet` as text).
    final tool = basename.substring(0, basename.length - '.dart'.length);
    return _mutationCommands.contains(tool);
  }
  return _mutationCommands.contains(basename);
}

/// The entry point of [words]: the first word, skipping a leading `:` shell
/// no-op, or for `dart` with global flags followed by `run`, the run target.
/// `null` when the command is not a plain program invocation we can name.
String? _invocationTarget(List<String> words) {
  // The CLI test fixtures write `: zmutation_gate …` to name a mutation
  // command without running it; the shell `:` no-op takes the command as an
  // argument, so the invocation it labels is the next word.
  final invocation = words.first == ':' ? words.sublist(1) : words;
  if (invocation.isEmpty) return null;
  if (invocation[0] == 'dart') {
    var i = 1;
    while (i < invocation.length) {
      if (!invocation[i].startsWith('-')) break;
      i++;
    }
    if (i < invocation.length && invocation[i] == 'run') {
      i++;
      while (i < invocation.length) {
        if (!invocation[i].startsWith('-')) break;
        i++;
      }
      return i < invocation.length ? invocation[i] : null;
    }
    return null;
  }
  return invocation.first;
}

MutationScope mutationScopeOf(CiJob job) {
  var scope = MutationScope.none;
  final emittedScope = <String>{};
  var sawNonCompileCommand = false;
  for (final step in job.steps) {
    final run = step.run;
    if (run == null) continue;
    for (final command in _commandsOf(run)) {
      for (final match in _emitChangedConfig.allMatches(command)) {
        emittedScope.add(match.group(1) ?? match.group(2) ?? match.group(3)!);
      }
      // A compile of a mutation binary builds it; it runs no mutation (#232).
      if (_isCompileOfMutation(command)) continue;
      sawNonCompileCommand = true;
      // #339: only an actual invocation is a mutation sweep. An echo/printf
      // argument, a `dart run <script>.dart` path, or any string that merely
      // mentions a mutation package name is text, not a sweep; a mutation
      // sweep job's conservative fallback still sees the command and stays
      // full.
      if (!_invokesMutationCommand(command)) continue;
      // The certification decision reads evidence; it mutates nothing.
      if (RegExp(r'zmutation_gate(\.dart)?\s+certify\b').hasMatch(command)) {
        continue;
      }
      // Restoring the tree a sweep mutated is cleanup, not a sweep.
      if (RegExp(r'zmutation_gate(\.dart)?\s+tree-guard\b').hasMatch(command)) {
        continue;
      }
      if (command.contains('--aggregate-shards')) continue;
      if (!_changedSliceFlags.any(command.contains) &&
          !_consumesEmittedScope(command, emittedScope)) {
        return MutationScope.full;
      }
      scope = MutationScope.changed;
    }
  }
  if (scope == MutationScope.none &&
      job.isMutationSweep &&
      sawNonCompileCommand) {
    return MutationScope.full;
  }
  return scope;
}
