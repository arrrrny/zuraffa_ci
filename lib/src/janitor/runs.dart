/// One GitHub Actions workflow run, as much of it as the janitor judges.
library;

/// A run record from `/repos/{owner}/{repo}/actions/runs`.
class WorkflowRun {
  WorkflowRun({
    required this.id,
    required this.workflowId,
    required this.name,
    required this.headBranch,
    required this.status,
    required this.conclusion,
    required this.createdAt,
  });

  final int id;

  /// The workflow's identity. Two workflow files may share a display name (or
  /// one may be renamed), so supersession keys on this, never on [name].
  /// Null only when the payload omits it.
  final int? workflowId;

  /// The workflow's name (`CI Gate`), which is what an audit line should name.
  final String name;

  /// The branch the run was triggered for. Null for a tag build, which has no
  /// branch at all.
  final String? headBranch;

  /// `queued`, `in_progress`, `waiting`, `completed`, …
  final String status;

  final String? conclusion;
  final DateTime createdAt;

  /// A run that is neither finished nor failed — it is holding, or about to
  /// hold, a runner slot.
  bool get active =>
      status == 'queued' || status == 'in_progress' || status == 'waiting';

  bool get completed => status == 'completed';

  /// Parses one `workflow_runs[]` entry. A record with no id or no creation time
  /// is not something this tool can judge, so it is dropped rather than guessed
  /// at — a wrong id would cancel someone else's run.
  static WorkflowRun? parse(Map<String, Object?> json) {
    final id = json['id'];
    final created = json['created_at'];
    if (id is! int || created is! String) return null;
    final createdAt = DateTime.tryParse(created);
    if (createdAt == null) return null;
    final workflowId = json['workflow_id'];
    final name = json['name'];
    final branch = json['head_branch'];
    final status = json['status'];
    final conclusion = json['conclusion'];
    return WorkflowRun(
      id: id,
      workflowId: workflowId is int ? workflowId : null,
      name: name is String && name.isNotEmpty ? name : '(unnamed workflow)',
      headBranch: branch is String && branch.isNotEmpty ? branch : null,
      status: status is String ? status : 'unknown',
      conclusion: conclusion is String ? conclusion : null,
      createdAt: createdAt.toUtc(),
    );
  }
}

/// `2026-09-15T08:00:00Z`: an audit line's timestamp, stable to the second, so
/// two runs of the same plan print the same line.
String isoSeconds(DateTime time) =>
    '${time.toUtc().toIso8601String().substring(0, 19)}Z';
