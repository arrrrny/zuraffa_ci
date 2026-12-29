/// Local composite actions: `uses: ./.github/actions/<name>`.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'model.dart';
import 'paths.dart';
import 'workflow_loader.dart';

/// A repo-local composite action, read from its `action.yml`.
class CompositeAction {
  CompositeAction({
    required this.directory,
    required this.inputs,
    required this.steps,
    required this.outputs,
  });

  /// The canonical absolute action directory, bound to
  /// `${{ github.action_path }}`.
  final String directory;

  /// Input name -> default value.
  final Map<String, String> inputs;

  /// The action's steps, parsed exactly like a workflow's.
  final List<CiStep> steps;

  /// Output name -> the expression that produces its value.
  final Map<String, String> outputs;
}

/// Loads the composite action at [uses] (a `./…` path) under [repoRoot].
///
/// Returns null when the action is local but not composite (a node or docker
/// action cannot run here, and the caller records that as a gap). Throws
/// [CiConfigError] when the action is missing or unreadable: that is a broken
/// workflow, not a step the runner may quietly skip.
CompositeAction? loadCompositeAction(String repoRoot, String uses) {
  final directory = p.normalize(p.join(repoRoot, uses.substring(2)));
  // insideResolved treats the root itself as inside (`uses: ./` runs a root
  // action.yml) and resolves symlinks before comparing, so a link pointing
  // outside the repository is rejected before it is read.
  if (!insideResolved(repoRoot, directory)) {
    throw CiConfigError('local action escapes the repository: $uses');
  }
  File? file;
  for (final name in const <String>['action.yml', 'action.yaml']) {
    final candidate = File(p.join(directory, name));
    if (candidate.existsSync()) {
      file = candidate;
      break;
    }
  }
  if (file == null) {
    throw CiConfigError('local action not found: $uses ($directory)');
  }
  final document = loadYaml(file.readAsStringSync());
  if (document is! Map) {
    throw CiConfigError('local action is not a YAML map: $uses');
  }
  final runs = document['runs'];
  if (runs is! Map || runs['using']?.toString() != 'composite') {
    return null;
  }

  final inputs = <String, String>{};
  final inputsNode = document['inputs'];
  if (inputsNode is Map) {
    for (final entry in inputsNode.entries) {
      final node = entry.value;
      inputs[entry.key.toString()] = node is Map
          ? (node['default']?.toString() ?? '')
          : '';
    }
  }

  final outputs = <String, String>{};
  final outputsNode = document['outputs'];
  if (outputsNode is Map) {
    for (final entry in outputsNode.entries) {
      final node = entry.value;
      if (node is Map && node['value'] != null) {
        outputs[entry.key.toString()] = node['value'].toString();
      }
    }
  }

  return CompositeAction(
    directory: directory,
    inputs: inputs,
    steps: WorkflowLoader.parseSteps(runs['steps']),
    outputs: outputs,
  );
}
