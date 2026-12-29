part of '../workflow_loader.dart';

/// `concurrency:` is a bare group name or a map carrying `group:`.
String? _parseConcurrencyGroup(Object? node) {
  if (node == null) return null;
  if (node is String) return node;
  final map = _asMap(node);
  return map?['group']?.toString();
}

/// `container:` is a string image or a map carrying `image:`.
String? _parseContainer(Object? node) {
  if (node == null) return null;
  if (node is String) return node;
  final map = _asMap(node);
  return map?['image']?.toString();
}

/// The caller job's matrix combinations, or one empty combination when it
/// declares none.
///
/// A value that is itself an expression cannot be known before the run, so
/// that call keeps GitHub's include-less shape (one combination) and says so
/// rather than silently running a wrong slice.
List<Map<String, String>> _callerMatrixCombinations(
  Map<Object?, Object?> jobMap,
  String origin,
  String jobId,
) {
  final matrixNode = _asMap(_asMap(jobMap['strategy'])?['matrix']);
  if (matrixNode == null) {
    return const <Map<String, String>>[<String, String>{}];
  }
  final dimensions = <String, List<String>>{};
  final include = <Map<String, String>>[];
  final exclude = <Map<String, String>>[];
  for (final entry in matrixNode.entries) {
    final key = entry.key.toString();
    if (key == 'include') {
      include.addAll(_parseMatrixEntries(entry.value));
      continue;
    }
    if (key == 'exclude') {
      exclude.addAll(_parseMatrixEntries(entry.value));
      continue;
    }
    final values = _asList(entry.value);
    if (values == null) {
      stderr.writeln(
        '[zuraffa_ci] GAP-REUSABLE-CALLER-STRATEGY: $origin job '
        '$jobId: matrix.$key is not a list; running one combination',
      );
      return const <Map<String, String>>[<String, String>{}];
    }
    dimensions[key] = values.map((value) => value.toString()).toList();
  }
  final combinations = expandMatrix(
    matrix: dimensions,
    include: include,
    exclude: exclude,
  );
  for (final combination in combinations) {
    for (final value in combination.values) {
      if (value.contains(r'${{')) {
        stderr.writeln(
          '[zuraffa_ci] GAP-REUSABLE-CALLER-STRATEGY: $origin job '
          '$jobId: an expression matrix value is not expanded before the '
          'run; running one combination',
        );
        return const <Map<String, String>>[<String, String>{}];
      }
    }
  }
  return combinations;
}

/// A matrix combination as an id-safe slug: `sdk-3.5_os-linux`.
String _combinationSlug(Map<String, String> combination) => combination.entries
    .map(
      (entry) =>
          '${entry.key}-${entry.value.replaceAll(RegExp(r'[^A-Za-z0-9_.]'), '_')}',
    )
    .join('-');

/// Parses a `steps:` list. Shared by workflows and composite actions, so a
/// composite step is exactly a workflow step.
List<CiStep> _parseSteps(
  Object? node, {
  String? defaultWorkingDirectory,
  String? defaultShell,
}) {
  final steps = <CiStep>[];
  final stepsNode = _asList(node) ?? const <Object?>[];
  var index = 0;
  for (final stepNode in stepsNode) {
    final stepMap = _asMap(stepNode);
    index += 1;
    if (stepMap == null) continue;
    final run = stepMap['run']?.toString();
    final uses = stepMap['uses']?.toString();
    steps.add(
      CiStep(
        name:
            stepMap['name']?.toString() ??
            (run == null
                ? uses ?? 'step $index'
                : firstLine(run, maxLength: 60, empty: "")),
        run: run,
        uses: uses,
        workingDirectory:
            stepMap['working-directory']?.toString() ?? defaultWorkingDirectory,
        env: _parseEnv(stepMap['env']),
        withInputs: _parseEnv(stepMap['with']),
        shell: stepMap['shell']?.toString() ?? defaultShell,
        id: stepMap['id']?.toString(),
        ifCondition: stepMap['if']?.toString(),
        continueOnError: _parseContinueOnError(stepMap['continue-on-error']),
      ),
    );
  }
  return steps;
}

/// A copy of [job] retargeted for a reusable workflow expansion.
///
/// The callee's workflow env is folded into the job env (the job's own keys
/// win), because the inlined job no longer runs under the callee workflow.
/// [needsRenames] maps the callee's job ids to their inlined ids: every
/// `needs.<callee-id>` reference is rewritten so the callee's expressions
/// keep addressing the jobs they were written against.
CiJob _inlinedJob(
  CiJob job, {
  required String id,
  required List<String> needs,
  required Map<String, String> inputs,
  required Map<String, String> workflowEnv,
  Map<String, String> needsRenames = const <String, String>{},
  Map<String, String> callerEnv = const <String, String>{},
  Map<String, String> callerSecrets = const <String, String>{},
  bool inheritsSecrets = false,
  String? ifCondition,
  String? continueOnError,
}) => CiJob(
  id: id,
  name: job.name,
  needs: needs,
  matrix: job.matrix,
  matrixInclude: job.matrixInclude,
  matrixExclude: job.matrixExclude,
  runsOn: job.runsOn,
  defaultWorkingDirectory: job.defaultWorkingDirectory,
  defaultShell: job.defaultShell,
  ifCondition: _andConditions(
    ifCondition,
    _rewriteNeedsCondition(job.ifCondition, needsRenames),
  ),
  continueOnError: _orConditions(
    continueOnError,
    _rewriteNeedsCondition(job.continueOnError, needsRenames),
  ),
  steps: <CiStep>[
    for (final step in job.steps) _rewrittenStep(step, needsRenames),
  ],
  env: <String, String>{
    ...workflowEnv,
    ...callerEnv,
    ..._rewriteNeedsMap(job.env, needsRenames),
  },
  timeoutMinutes: job.timeoutMinutes,
  inputs: inputs,
  outputs: _rewriteNeedsMap(job.outputs, needsRenames),
  container: job.container,
  services: job.services,
  concurrencyGroup: _rewriteNeedsCondition(job.concurrencyGroup, needsRenames),
  // A nested caller keeps its own mapping; otherwise the outer caller's
  // scope is the one the callee sees.
  secrets: job.secrets ?? callerSecrets,
  inheritsSecrets: job.secrets == null ? inheritsSecrets : job.inheritsSecrets,
);

/// [step] with every `needs.<callee-id>` reference inside a `${{ … }}` block
/// rewritten (and an `if:`/`continue-on-error:` value, which may be a bare
/// expression, rewritten whole).
CiStep _rewrittenStep(CiStep step, Map<String, String> renames) => CiStep(
  name: step.name,
  run: _rewriteNeedsInExpressions(step.run, renames),
  uses: step.uses,
  workingDirectory: _rewriteNeedsInExpressions(step.workingDirectory, renames),
  env: _rewriteNeedsMap(step.env, renames),
  withInputs: _rewriteNeedsMap(step.withInputs, renames),
  shell: step.shell,
  id: step.id,
  ifCondition: _rewriteNeedsCondition(step.ifCondition, renames),
  continueOnError: _rewriteNeedsCondition(step.continueOnError, renames),
);

/// `${{ … }}` blocks, the same shape the expression expander reads.
final RegExp _expressionBlock = RegExp(r'\$\{\{(.*?)\}\}');

/// A `needs.<id>` reference; the id is the callee's job id to rename.
final RegExp _needsReference = RegExp(r'needs\.([A-Za-z0-9_-]+)');

/// Rewrites every `needs.<id>` in [value] whose id is a key of [renames],
/// leaving references to jobs outside the callee untouched. Quoted string
/// literals are data, not references, so their text is preserved exactly.
String _rewriteNeeds(String value, Map<String, String> renames) {
  if (!value.contains('needs.')) return value;
  final out = StringBuffer();
  String? quote;
  var index = 0;
  while (index < value.length) {
    final char = value[index];
    if (quote != null) {
      out.write(char);
      if (char == quote) {
        // A doubled quote is the expression language's escape, not the end
        // of the literal.
        if (index + 1 < value.length && value[index + 1] == quote) {
          out.write(quote);
          index += 2;
          continue;
        }
        quote = null;
      }
      index++;
      continue;
    }
    if (char == "'" || char == '"') {
      quote = char;
      out.write(char);
      index++;
      continue;
    }
    final match = _needsReference.matchAsPrefix(value, index);
    if (match == null) {
      out.write(char);
      index++;
      continue;
    }
    final target = renames[match.group(1)!];
    out.write(target == null ? match.group(0)! : 'needs.$target');
    index = match.end;
  }
  return out.toString();
}

/// Rewrites `needs.<id>` only inside `${{ … }}` blocks: free text (a shell
/// script that merely mentions `needs.x`) is left exactly as written.
/// Null stays null (a step that has no `run:` or working directory).
String? _rewriteNeedsInExpressions(String? value, Map<String, String> renames) {
  if (value == null) return null;
  return value.replaceAllMapped(
    _expressionBlock,
    (block) => '\${{${_rewriteNeeds(block.group(1)!, renames)}}}',
  );
}

/// Rewrites a condition-like value ([value] may be a bare expression or a
/// `${{ … }}` block), keeping null as null.
String? _rewriteNeedsCondition(String? value, Map<String, String> renames) =>
    value == null ? null : _rewriteNeeds(value, renames);

/// Applies [_rewriteNeedsInExpressions] to every value of [values].
Map<String, String> _rewriteNeedsMap(
  Map<String, String> values,
  Map<String, String> renames,
) => <String, String>{
  for (final entry in values.entries)
    entry.key: _rewriteNeedsInExpressions(entry.value, renames)!,
};

/// `outer && inner`, with each side's `${{ }}` wrapper stripped so the
/// result is one well-formed expression. Null when both are absent.
String? _andConditions(String? outer, String? inner) =>
    _combineConditions(outer, inner, '&&');

/// `outer || inner`, the advisory combination: either side can make the
/// inlined job continue-on-error.
String? _orConditions(String? outer, String? inner) =>
    _combineConditions(outer, inner, '||');

String? _combineConditions(String? outer, String? inner, String operator) {
  if (outer == null) return inner;
  if (inner == null) return outer;
  return '\${{ ${_unwrapCondition(outer)} $operator '
      '${_unwrapCondition(inner)} }}';
}

String _unwrapCondition(String raw) {
  final match = RegExp(
    r'^\$\{\{(.*)\}\}$',
    dotAll: true,
  ).firstMatch(raw.trim());
  return (match?.group(1) ?? raw).trim();
}

/// `continue-on-error:` is a boolean or an expression; the scalar is kept
/// verbatim so the runner can expand it per matrix combination.
String? _parseContinueOnError(Object? node) {
  if (node == null) return null;
  final text = node.toString().trim();
  return text.isEmpty ? null : text;
}

/// `defaults:` at workflow or job level, reduced to the `run:` keys that
/// cascade onto steps.
({String? workingDirectory, String? shell}) _parseDefaults(Object? node) {
  final map = _asMap(node);
  final run = map == null ? null : _asMap(map['run']);
  return (
    workingDirectory: run?['working-directory']?.toString(),
    shell: run?['shell']?.toString(),
  );
}

/// `strategy.matrix.include` / `exclude`: a list of partial value maps.
List<Map<String, String>> _parseMatrixEntries(Object? node) {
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
List<String> _parseRunsOn(Object? node) {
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
Map<String, String> _parseEnv(Object? node) {
  final map = _asMap(node);
  if (map == null) return const <String, String>{};
  return <String, String>{
    for (final entry in map.entries)
      entry.key.toString(): entry.value.toString(),
  };
}

List<String> _parseNeeds(Object? node) {
  if (node == null) return const <String>[];
  if (node is String) return <String>[node];
  final list = _asList(node);
  if (list == null) return const <String>[];
  return list.map((value) => value.toString()).toList();
}

/// `on.workflow_call.inputs.<name>.default`, stringified, from a callee
/// workflow document.
///
/// A workflow_call input without a default is simply absent: the expression
/// expander already resolves a missing input to the empty string.
Map<String, String> _callInputDefaults(Object? document) {
  final root = _asMap(document);
  if (root == null) return const <String, String>{};
  final on = _asMap(root['on'] ?? root[true]);
  final inputs = _asMap(_asMap(on?['workflow_call'])?['inputs']);
  if (inputs == null) return const <String, String>{};
  final defaults = <String, String>{};
  for (final entry in inputs.entries) {
    final value = _asMap(entry.value)?['default'];
    if (value != null) defaults[entry.key.toString()] = value.toString();
  }
  return defaults;
}

List<String> _parseTriggers(Map<Object?, Object?> root) {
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

Map<Object?, Object?>? _asMap(Object? node) {
  if (node is Map) return node.cast<Object?, Object?>();
  return null;
}

List<Object?>? _asList(Object? node) {
  if (node is List) return node.cast<Object?>();
  return null;
}
