/// Reads `.github/workflows/*.y(a)ml` into [CiWorkflow]s.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'strings.dart';

import 'model.dart';
import 'paths.dart';
import 'reusable_workflows.dart';

part 'workflow_loader/loader.dart';
part 'workflow_loader/parsing.dart';

/// Loads the workflows under [repoRoot]/.github/workflows that a pull request
/// triggers.
///
/// This is the single library root and the public surface: the constructor, the
/// [repoRoot]/[remoteWorkflows] fields, [workflowDir], the `load*` entry points
/// and the static [parseSteps] keep their signatures and behavior. The loading
/// pipeline lives in the private `_WorkflowEngine` (`workflow_loader/loader.dart`)
/// and the parsing/expression helpers as top-level functions
/// (`workflow_loader/parsing.dart`), both `part` of this library, so no single
/// file exceeds the 600-LOC ceiling. The logic is unchanged by the split.
class WorkflowLoader {
  WorkflowLoader(
    this.repoRoot, {
    this.remoteWorkflows = const <String, String>{},
  }) : _engine = _WorkflowEngine(repoRoot, remoteWorkflows: remoteWorkflows);

  final String repoRoot;

  /// Pinned reusable workflows, keyed by `owner/repo/path@ref`, resolved
  /// before parsing (see `reusable_workflows.dart`). A remote call absent here
  /// is kept as an unresolved job the plan names.
  final Map<String, String> remoteWorkflows;

  final _WorkflowEngine _engine;

  Directory get workflowDir => _engine.workflowDir;

  /// Every workflow file that parses.
  List<CiWorkflow> loadAll() => _engine.loadAll();

  /// The workflows a pull request triggers, in file-name order.
  List<CiWorkflow> loadPullRequestWorkflows() =>
      _engine.loadPullRequestWorkflows();

  /// The workflows [event] triggers, in file-name order.
  List<CiWorkflow> loadForEvent(String event) => _engine.loadForEvent(event);

  /// Parses a `steps:` list. Shared by workflows and composite actions, so a
  /// composite step is exactly a workflow step.
  static List<CiStep> parseSteps(
    Object? node, {
    String? defaultWorkingDirectory,
    String? defaultShell,
  }) => _parseSteps(
    node,
    defaultWorkingDirectory: defaultWorkingDirectory,
    defaultShell: defaultShell,
  );
}
