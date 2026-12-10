/// Turns parsed workflows into an ordered, selectable set of local jobs.
library;

import 'model.dart';

/// One job to run locally, with its matrix values already chosen.
class PlannedJob {
  PlannedJob({
    required this.workflowFile,
    required this.job,
    required this.matrix,
    this.workflowEnv = const <String, String>{},
  });

  final String workflowFile;
  final CiJob job;

  /// The single matrix combination this plan entry stands for.
  final Map<String, String> matrix;

  /// Workflow-level `env:`, which every job inherits.
  final Map<String, String> workflowEnv;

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
  WorkflowPlan(
      {required this.workflow, required this.jobs, required this.notes});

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
  });

  final bool includeMutationSweeps;

  /// Job ids (or `workflow:job`) to restrict the plan to. Empty means every
  /// eligible job.
  final Set<String> jobFilter;

  /// Keep only the mutation jobs — the scope census, the sweeps and the grader
  /// that consumes their reports. Implies the sweeps are in scope.
  final bool mutationOnly;

  List<WorkflowPlan> build(List<CiWorkflow> workflows) {
    return workflows
        .map(buildForWorkflow)
        .where((plan) => plan.jobs.isNotEmpty)
        .toList();
  }

  WorkflowPlan buildForWorkflow(CiWorkflow workflow) {
    final notes = <String>[];
    final selected = <String, CiJob>{};

    for (final job in workflow.jobs.values) {
      if (mutationOnly &&
          !job.id.toLowerCase().replaceAll('_', '-').contains('mutation')) {
        notes.add('${job.id}: skipped (not a mutation job)');
        continue;
      }
      if (job.isMutationSweep && !includeMutationSweeps) {
        notes.add(
            '${job.id}: skipped (mutation sweep — pass --include-mutation to run it)');
        continue;
      }
      if (jobFilter.isNotEmpty) {
        final qualified = '${workflow.file}:${job.id}';
        if (!jobFilter.contains(job.id) && !jobFilter.contains(qualified)) {
          continue;
        }
      }
      if (job.steps.where((step) => step.isRunnable).isEmpty) {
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
        notes
            .add('${job.id}: skipped (it grades a mutation sweep that is off)');
        continue;
      }
      selected[job.id] = job;
    }

    final ordered = <PlannedJob>[];
    final visited = <String>{};
    final visiting = <String>{};

    void visit(String jobId) {
      if (visited.contains(jobId) || visiting.contains(jobId)) return;
      final job = selected[jobId];
      if (job == null) return;
      visiting.add(jobId);
      for (final need in job.needs) {
        if (!selected.containsKey(need)) {
          notes.add('$jobId: its `needs: $need` job is not in this run');
        }
        visit(need);
      }
      visiting.remove(jobId);
      visited.add(jobId);
      for (final combination in job.matrixCombinations) {
        ordered.add(
          PlannedJob(
            workflowFile: workflow.file,
            job: job,
            matrix: combination,
            workflowEnv: workflow.env,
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
