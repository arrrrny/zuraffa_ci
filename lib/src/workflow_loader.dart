/// Reads `.github/workflows/*.y(a)ml` into [CiWorkflow]s.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'model.dart';

/// Loads the workflows under [repoRoot]/.github/workflows that a pull request
/// triggers.
class WorkflowLoader {
  WorkflowLoader(this.repoRoot);

  final String repoRoot;

  Directory get workflowDir =>
      Directory(p.join(repoRoot, '.github', 'workflows'));

  /// Every workflow file that parses.
  List<CiWorkflow> loadAll() {
    final dir = workflowDir;
    if (!dir.existsSync()) return const <CiWorkflow>[];
    final files = dir.listSync().whereType<File>().where((file) {
      final name = p.basename(file.path);
      return name.endsWith('.yml') || name.endsWith('.yaml');
    }).toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final workflows = <CiWorkflow>[];
    for (final file in files) {
      final parsed = _parse(file);
      if (parsed != null) workflows.add(parsed);
    }
    return workflows;
  }

  /// The workflows a pull request triggers, in file-name order.
  List<CiWorkflow> loadPullRequestWorkflows() => loadForEvent('pull_request');

  /// The workflows [event] triggers, in file-name order.
  List<CiWorkflow> loadForEvent(String event) =>
      loadAll().where((workflow) => workflow.triggers.contains(event)).toList();

  CiWorkflow? _parse(File file) {
    final Object? document = loadYaml(file.readAsStringSync());
    final root = _asMap(document);
    if (root == null) return null;

    final jobsNode = _asMap(root['jobs']);
    if (jobsNode == null) return null;

    final defaults = _parseDefaults(root['defaults']);
    final jobs = <String, CiJob>{};
    for (final entry in jobsNode.entries) {
      final jobId = entry.key.toString();
      final jobMap = _asMap(entry.value);
      if (jobMap == null) continue;
      jobs[jobId] = _parseJob(jobId, jobMap, defaults);
    }

    return CiWorkflow(
      file: p.basename(file.path),
      name: root['name']?.toString(),
      triggers: _parseTriggers(root),
      jobs: jobs,
      env: _parseEnv(root['env']),
      defaultWorkingDirectory: defaults.workingDirectory,
      defaultShell: defaults.shell,
    );
  }

  CiJob _parseJob(
    String id,
    Map<Object?, Object?> jobMap,
    ({String? workingDirectory, String? shell}) workflowDefaults,
  ) {
    final matrix = <String, List<String>>{};
    final matrixInclude = <Map<String, String>>[];
    final matrixExclude = <Map<String, String>>[];
    final strategy = _asMap(jobMap['strategy']);
    final matrixNode = strategy == null ? null : _asMap(strategy['matrix']);
    if (matrixNode != null) {
      for (final entry in matrixNode.entries) {
        final key = entry.key.toString();
        if (key == 'include') {
          matrixInclude.addAll(_parseMatrixEntries(entry.value));
          continue;
        }
        if (key == 'exclude') {
          matrixExclude.addAll(_parseMatrixEntries(entry.value));
          continue;
        }
        final values = _asList(entry.value);
        if (values == null) continue;
        matrix[key] = values.map((value) => value.toString()).toList();
      }
    }

    final jobDefaults = _parseDefaults(jobMap['defaults']);
    final workingDirectory =
        jobDefaults.workingDirectory ?? workflowDefaults.workingDirectory;
    final shell = jobDefaults.shell ?? workflowDefaults.shell;

    final steps = <CiStep>[];
    final stepsNode = _asList(jobMap['steps']) ?? const <Object?>[];
    var index = 0;
    for (final stepNode in stepsNode) {
      final stepMap = _asMap(stepNode);
      index += 1;
      if (stepMap == null) continue;
      final run = stepMap['run']?.toString();
      final uses = stepMap['uses']?.toString();
      final env = <String, String>{};
      final envNode = _asMap(stepMap['env']);
      if (envNode != null) {
        for (final entry in envNode.entries) {
          env[entry.key.toString()] = entry.value.toString();
        }
      }
      steps.add(
        CiStep(
          name: stepMap['name']?.toString() ??
              (run == null ? uses ?? 'step $index' : _firstLine(run)),
          run: run,
          uses: uses,
          workingDirectory:
              stepMap['working-directory']?.toString() ?? workingDirectory,
          env: env,
          withInputs: _parseEnv(stepMap['with']),
          shell: stepMap['shell']?.toString() ?? shell,
          id: stepMap['id']?.toString(),
          ifCondition: stepMap['if']?.toString(),
          continueOnError: _parseContinueOnError(stepMap['continue-on-error']),
        ),
      );
    }

    final timeout = jobMap['timeout-minutes'];
    return CiJob(
      id: id,
      name: jobMap['name']?.toString() ?? id,
      needs: _parseNeeds(jobMap['needs']),
      matrix: matrix,
      matrixInclude: matrixInclude,
      matrixExclude: matrixExclude,
      runsOn: _parseRunsOn(jobMap['runs-on']),
      defaultWorkingDirectory: jobDefaults.workingDirectory,
      defaultShell: jobDefaults.shell,
      ifCondition: jobMap['if']?.toString(),
      continueOnError: _parseContinueOnError(jobMap['continue-on-error']),
      steps: steps,
      env: _parseEnv(jobMap['env']),
      timeoutMinutes: timeout is num ? timeout.toInt() : null,
    );
  }

  /// `continue-on-error:` is a boolean or an expression; the scalar is kept
  /// verbatim so the runner can expand it per matrix combination.
  static String? _parseContinueOnError(Object? node) {
    if (node == null) return null;
    final text = node.toString().trim();
    return text.isEmpty ? null : text;
  }

  /// `defaults:` at workflow or job level, reduced to the `run:` keys that
  /// cascade onto steps.
  static ({String? workingDirectory, String? shell}) _parseDefaults(
    Object? node,
  ) {
    final map = _asMap(node);
    final run = map == null ? null : _asMap(map['run']);
    return (
      workingDirectory: run?['working-directory']?.toString(),
      shell: run?['shell']?.toString(),
    );
  }

  /// `strategy.matrix.include` / `exclude`: a list of partial value maps.
  static List<Map<String, String>> _parseMatrixEntries(Object? node) {
    final list = _asList(node);
    if (list == null) return const <Map<String, String>>[];
    final entries = <Map<String, String>>[];
    for (final item in list) {
      final map = _asMap(item);
      if (map == null) continue;
      entries.add(<String, String>{
        for (final entry in map.entries)
          entry.key.toString(): entry.value.toString(),
      });
    }
    return entries;
  }

  /// `runs-on:` is a label, a label list, or a `group`/`labels` map.
  static List<String> _parseRunsOn(Object? node) {
    if (node == null) return const <String>[];
    if (node is String) return <String>[node];
    final list = _asList(node);
    if (list != null) {
      return list.map((value) => value.toString()).toList();
    }
    final map = _asMap(node);
    if (map != null) {
      final labels = _asList(map['labels']);
      if (labels != null) {
        return labels.map((value) => value.toString()).toList();
      }
      return map.values.map((value) => value.toString()).toList();
    }
    return const <String>[];
  }

  /// A workflow- or job-level `env:` map. Values may themselves hold
  /// expressions; they are expanded where they are consumed.
  static Map<String, String> _parseEnv(Object? node) {
    final map = _asMap(node);
    if (map == null) return const <String, String>{};
    return <String, String>{
      for (final entry in map.entries)
        entry.key.toString(): entry.value.toString(),
    };
  }

  static List<String> _parseNeeds(Object? node) {
    if (node == null) return const <String>[];
    if (node is String) return <String>[node];
    final list = _asList(node);
    if (list == null) return const <String>[];
    return list.map((value) => value.toString()).toList();
  }

  static List<String> _parseTriggers(Map<Object?, Object?> root) {
    // YAML 1.1 parsers read a bare `on:` key as the boolean `true`, so both
    // spellings are accepted.
    final on = root['on'] ?? root[true];
    if (on == null) return const <String>[];
    if (on is String) return <String>[on];
    final map = _asMap(on);
    if (map != null) return map.keys.map((key) => key.toString()).toList();
    final list = _asList(on);
    if (list != null) return list.map((value) => value.toString()).toList();
    return const <String>[];
  }

  static String _firstLine(String run) {
    final first = run.trim().split('\n').first.trim();
    return first.length > 60 ? '${first.substring(0, 60)}…' : first;
  }

  static Map<Object?, Object?>? _asMap(Object? node) {
    if (node is Map) return node.cast<Object?, Object?>();
    return null;
  }

  static List<Object?>? _asList(Object? node) {
    if (node is List) return node.cast<Object?>();
    return null;
  }
}
