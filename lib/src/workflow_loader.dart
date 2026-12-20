/// Reads `.github/workflows/*.y(a)ml` into [CiWorkflow]s.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'strings.dart';

import 'model.dart';
import 'reusable_workflows.dart';

/// Loads the workflows under [repoRoot]/.github/workflows that a pull request
/// triggers.
class WorkflowLoader {
  WorkflowLoader(
    this.repoRoot, {
    this.remoteWorkflows = const <String, String>{},
  });

  final String repoRoot;

  /// Pinned reusable workflows, keyed by `owner/repo/path@ref`, resolved
  /// before parsing (see `reusable_workflows.dart`). A remote call absent here
  /// is kept as an unresolved job the plan names.
  final Map<String, String> remoteWorkflows;

  Directory get workflowDir =>
      Directory(p.join(repoRoot, '.github', 'workflows'));

  /// Every workflow file that parses.
  List<CiWorkflow> loadAll() {
    final workflows = <CiWorkflow>[];
    for (final file in workflowFiles(repoRoot)) {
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

  CiWorkflow? _parse(File file) =>
      _parseFile(file, depth: 0, stack: <String>[p.normalize(file.path)]);

  /// Parses [file], inlining any repo-local reusable workflow it calls.
  ///
  /// [depth] and [stack] carry the nesting cap and the cycle check through the
  /// recursion: a reusable workflow that calls itself, or a chain deeper than
  /// five, is a configuration error rather than a hang or a stack overflow.
  CiWorkflow? _parseFile(
    File file, {
    required int depth,
    required List<String> stack,
  }) => _parseSource(
    file.readAsStringSync(),
    fileLabel: p.basename(file.path),
    origin: file.path,
    depth: depth,
    stack: stack,
  );

  /// Parses workflow [source].
  ///
  /// [origin] names it in messages, [fileLabel] is the short name a
  /// [CiWorkflow] carries, and [stack] holds the identities of the callers
  /// already being inlined.
  CiWorkflow? _parseSource(
    String source, {
    required String fileLabel,
    required String origin,
    required int depth,
    required List<String> stack,
  }) {
    final Object? document = loadYaml(source);
    final root = _asMap(document);
    if (root == null) return null;

    final jobsNode = _asMap(root['jobs']);
    if (jobsNode == null) return null;

    final defaults = _parseDefaults(root['defaults']);
    final jobs = <String, CiJob>{};
    // caller job id -> the ids its reusable workflow expanded into.
    final expansions = <String, List<String>>{};
    for (final entry in jobsNode.entries) {
      final jobId = entry.key.toString();
      final jobMap = _asMap(entry.value);
      if (jobMap == null) continue;
      final uses = jobMap['uses']?.toString();
      if (uses != null) {
        final remote = uses.startsWith('./')
            ? null
            : ReusableWorkflowRef.parse(uses);
        if (uses.startsWith('./') || remote != null) {
          final callee = _parseCalledWorkflow(
            uses: uses,
            remote: remote,
            origin: origin,
            depth: depth,
            stack: stack,
          );
          if (callee == null) {
            // The pinned source could not be fetched: keep the job so the
            // plan names the workflow it skipped instead of dropping it.
            jobs[jobId] = _parseJob(
              jobId,
              jobMap,
              defaults,
              unresolvedReusableWorkflow: uses,
            );
            continue;
          }
          _expandCall(
            jobId: jobId,
            jobMap: jobMap,
            callee: callee.workflow,
            calleeInputDefaults: callee.inputDefaults,
            callerOrigin: origin,
            jobs: jobs,
            expansions: expansions,
          );
          continue;
        }
      }
      jobs[jobId] = _parseJob(jobId, jobMap, defaults);
    }
    // A job that needs a reusable workflow caller depends on every job it
    // expanded into; without the rewrite it would run immediately, since no
    // planned job carries the caller's id.
    if (expansions.isNotEmpty) {
      for (final job in jobs.values) {
        if (job.needs.isEmpty) continue;
        final rewritten = <String>[];
        for (final need in job.needs) {
          final ids = expansions[need];
          if (ids == null) {
            rewritten.add(need);
          } else {
            rewritten.addAll(ids);
          }
        }
        job.needs
          ..clear()
          ..addAll(rewritten);
      }
    }

    return CiWorkflow(
      file: fileLabel,
      name: root['name']?.toString(),
      triggers: _parseTriggers(root),
      jobs: jobs,
      env: _parseEnv(root['env']),
      defaultWorkingDirectory: defaults.workingDirectory,
      defaultShell: defaults.shell,
    );
  }

  /// Parses the reusable workflow [uses] names.
  ///
  /// [remote] is the parsed remote reference, or null for a repo-local
  /// `./.github/workflows/...` call, and [origin] names the document making
  /// the call. Returns null only when a remote workflow was not fetched: a
  /// local workflow that cannot be read, a relative call made from a fetched
  /// remote document, a cycle and a chain deeper than five are configuration
  /// errors.
  ///
  /// The result pairs the parsed callee with its `workflow_call` input
  /// defaults, read from the same document so the caller can fill the inputs
  /// it did not pass.
  ({CiWorkflow workflow, Map<String, String> inputDefaults})?
  _parseCalledWorkflow({
    required String uses,
    required ReusableWorkflowRef? remote,
    required String origin,
    required int depth,
    required List<String> stack,
  }) {
    if (remote == null) {
      // GitHub scopes a relative reference to the repository that owns the
      // workflow file, so the caller's checkout is the wrong tree to read
      // from: name the limitation instead of inlining the wrong workflow.
      if (origin.startsWith('remote:')) {
        throw CiConfigError(
          'a remote reusable workflow cannot call a local workflow: '
          '$uses (from $origin)',
        );
      }
      if (!uses.startsWith('./.github/workflows/')) {
        throw CiConfigError(
          'a local job uses: is only supported for .github/workflows: $uses',
        );
      }
      final calleePath = p.normalize(p.join(repoRoot, uses.substring(2)));
      if (!p.isWithin(p.normalize(repoRoot), calleePath)) {
        throw CiConfigError('reusable workflow escapes the repository: $uses');
      }
      if (!File(calleePath).existsSync()) {
        throw CiConfigError('reusable workflow not found: $uses');
      }
      if (stack.contains(calleePath)) {
        throw CiConfigError(
          'reusable workflow cycle: ${<String>[...stack, calleePath].join(' -> ')}',
        );
      }
      // `depth` counts inlined callers already on the stack; five is the
      // ceiling. Written as `> 4` so the bound is an exclusive comparison
      // with no equivalent-mutant twin.
      if (depth > 4) {
        throw CiConfigError(
          'reusable workflow nesting exceeds 5: ${<String>[...stack, calleePath].join(' -> ')}',
        );
      }
      final calleeSource = File(calleePath).readAsStringSync();
      final callee = _parseSource(
        calleeSource,
        fileLabel: p.basename(calleePath),
        origin: calleePath,
        depth: depth + 1,
        stack: <String>[...stack, calleePath],
      );
      if (callee == null) {
        throw CiConfigError('reusable workflow has no jobs: $uses');
      }
      return (
        workflow: callee,
        inputDefaults: _callInputDefaults(loadYaml(calleeSource)),
      );
    }

    final key = remote.key;
    final source = remoteWorkflows[key];
    if (source == null) return null;
    final identity = 'remote:$key';
    if (stack.contains(identity)) {
      throw CiConfigError(
        'reusable workflow cycle: ${<String>[...stack, identity].join(' -> ')}',
      );
    }
    if (depth > 4) {
      throw CiConfigError(
        'reusable workflow nesting exceeds 5: ${<String>[...stack, identity].join(' -> ')}',
      );
    }
    final callee = _parseSource(
      source,
      fileLabel: p.basename(remote.path),
      // The `remote:` prefix tells a relative call inside this document that
      // it belongs to the remote repository, not to the caller's checkout.
      origin: identity,
      depth: depth + 1,
      stack: <String>[...stack, identity],
    );
    if (callee == null) {
      throw CiConfigError('reusable workflow has no jobs: $uses');
    }
    return (
      workflow: callee,
      inputDefaults: _callInputDefaults(loadYaml(source)),
    );
  }

  /// Inlines [callee]'s jobs under the caller [jobId], honouring the caller's
  /// `with:`, `secrets:`, `env:`, `if:`, `needs:` and `strategy.matrix`.
  ///
  /// [calleeInputDefaults] are the callee's declared `workflow_call` input
  /// defaults: they fill every input the caller did not pass, and a caller
  /// value always wins.
  void _expandCall({
    required String jobId,
    required Map<Object?, Object?> jobMap,
    required CiWorkflow callee,
    required Map<String, String> calleeInputDefaults,
    required String callerOrigin,
    required Map<String, CiJob> jobs,
    required Map<String, List<String>> expansions,
  }) {
    final callerInputs = _parseEnv(jobMap['with']);
    // A caller job's own attributes gate the whole reusable call, so they
    // must survive the inline: dropping them would let callee jobs start
    // before the caller's `needs`, or run when its `if:` is false.
    final callerNeeds = _parseNeeds(jobMap['needs']);
    final callerIf = jobMap['if']?.toString();
    final callerEnv = _parseEnv(jobMap['env']);
    final callerAdvisory = _parseContinueOnError(jobMap['continue-on-error']);
    // `secrets: inherit` passes the caller's whole set; a map passes
    // exactly the named ones; no `secrets:` passes none, as on GitHub.
    final callerSecretsNode = jobMap['secrets'];
    final inheritsSecrets = callerSecretsNode?.toString() == 'inherit';
    final callerSecrets = inheritsSecrets || callerSecretsNode == null
        ? const <String, String>{}
        : _parseEnv(callerSecretsNode);
    final callerCombinations = _callerMatrixCombinations(
      jobMap,
      callerOrigin,
      jobId,
    );
    final ids = <String>[];
    for (final combination in callerCombinations) {
      // A caller matrix multiplies the inlined jobs: each combination is
      // its own copy, with `with:` / `env:` / `if:` expanded against it and
      // a suffix keeping the ids apart.
      final suffix = combination.isEmpty
          ? ''
          : '__${_combinationSlug(combination)}';
      final expandedInputs = <String, String>{
        // A declared default fills every input the caller did not pass; the
        // caller's `with:` wins over it, exactly as GitHub resolves them.
        ...calleeInputDefaults,
        for (final entry in callerInputs.entries)
          entry.key: expandMatrixValues(entry.value, combination),
      };
      // A callee's expressions name its jobs by their unprefixed ids, while
      // the inlined jobs carry the caller prefix (and the matrix suffix). The
      // rewrite mapping mirrors the `needs:` graph rewrite below.
      final needsRenames = <String, String>{
        for (final calleeId in callee.jobs.keys)
          calleeId: '$jobId${suffix}__$calleeId',
      };
      final expandedEnv = <String, String>{
        for (final entry in callerEnv.entries)
          entry.key: expandMatrixValues(entry.value, combination),
      };
      final expandedIf = callerIf == null
          ? null
          : expandMatrixValues(callerIf, combination);
      final expandedSecrets = <String, String>{
        for (final entry in callerSecrets.entries)
          entry.key: expandMatrixValues(entry.value, combination),
      };
      for (final calleeJob in callee.jobs.entries) {
        final inlinedId = '$jobId${suffix}__${calleeJob.key}';
        ids.add(inlinedId);
        jobs[inlinedId] = _inlinedJob(
          calleeJob.value,
          id: inlinedId,
          needs: <String>[
            ...callerNeeds,
            ...calleeJob.value.needs.map((need) => '$jobId${suffix}__$need'),
          ],
          ifCondition: expandedIf,
          continueOnError: callerAdvisory,
          inputs: expandedInputs,
          needsRenames: needsRenames,
          workflowEnv: callee.env,
          callerEnv: expandedEnv,
          callerSecrets: expandedSecrets,
          inheritsSecrets: inheritsSecrets,
        );
      }
    }
    expansions[jobId] = ids;
  }

  CiJob _parseJob(
    String id,
    Map<Object?, Object?> jobMap,
    ({String? workingDirectory, String? shell}) workflowDefaults, {
    String? unresolvedReusableWorkflow,
  }) {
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

    final steps = parseSteps(
      jobMap['steps'],
      defaultWorkingDirectory: workingDirectory,
      defaultShell: shell,
    );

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
      outputs: _parseEnv(jobMap['outputs']),
      container: _parseContainer(jobMap['container']),
      services: _parseEnv(jobMap['services']),
      concurrencyGroup: _parseConcurrencyGroup(jobMap['concurrency']),
      timeoutMinutes: timeout is num ? timeout.toInt() : null,
      unresolvedReusableWorkflow: unresolvedReusableWorkflow,
    );
  }

  /// `concurrency:` is a bare group name or a map carrying `group:`.
  static String? _parseConcurrencyGroup(Object? node) {
    if (node == null) return null;
    if (node is String) return node;
    final map = _asMap(node);
    return map?['group']?.toString();
  }

  /// `container:` is a string image or a map carrying `image:`.
  static String? _parseContainer(Object? node) {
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
  static List<Map<String, String>> _callerMatrixCombinations(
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
  static String _combinationSlug(Map<String, String> combination) => combination
      .entries
      .map(
        (entry) =>
            '${entry.key}-${entry.value.replaceAll(RegExp(r'[^A-Za-z0-9_.]'), '_')}',
      )
      .join('-');

  /// Parses a `steps:` list. Shared by workflows and composite actions, so a
  /// composite step is exactly a workflow step.
  static List<CiStep> parseSteps(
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
              stepMap['working-directory']?.toString() ??
              defaultWorkingDirectory,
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
  static CiJob _inlinedJob(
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
    concurrencyGroup: _rewriteNeedsCondition(
      job.concurrencyGroup,
      needsRenames,
    ),
    // A nested caller keeps its own mapping; otherwise the outer caller's
    // scope is the one the callee sees.
    secrets: job.secrets ?? callerSecrets,
    inheritsSecrets: job.inheritsSecrets || inheritsSecrets,
  );

  /// [step] with every `needs.<callee-id>` reference inside a `${{ … }}` block
  /// rewritten (and an `if:`/`continue-on-error:` value, which may be a bare
  /// expression, rewritten whole).
  static CiStep _rewrittenStep(CiStep step, Map<String, String> renames) =>
      CiStep(
        name: step.name,
        run: _rewriteNeedsInExpressions(step.run, renames),
        uses: step.uses,
        workingDirectory: _rewriteNeedsInExpressions(
          step.workingDirectory,
          renames,
        ),
        env: _rewriteNeedsMap(step.env, renames),
        withInputs: _rewriteNeedsMap(step.withInputs, renames),
        shell: step.shell,
        id: step.id,
        ifCondition: _rewriteNeedsCondition(step.ifCondition, renames),
        continueOnError: _rewriteNeedsCondition(step.continueOnError, renames),
      );

  /// `${{ … }}` blocks, the same shape the expression expander reads.
  static final RegExp _expressionBlock = RegExp(r'\$\{\{(.*?)\}\}');

  /// A `needs.<id>` reference; the id is the callee's job id to rename.
  static final RegExp _needsReference = RegExp(r'needs\.([A-Za-z0-9_-]+)');

  /// Rewrites every `needs.<id>` in [value] whose id is a key of [renames],
  /// leaving references to jobs outside the callee untouched. Quoted string
  /// literals are data, not references, so their text is preserved exactly.
  static String _rewriteNeeds(String value, Map<String, String> renames) {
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
  static String? _rewriteNeedsInExpressions(
    String? value,
    Map<String, String> renames,
  ) {
    if (value == null) return null;
    return value.replaceAllMapped(
      _expressionBlock,
      (block) => '\${{${_rewriteNeeds(block.group(1)!, renames)}}}',
    );
  }

  /// Rewrites a condition-like value ([value] may be a bare expression or a
  /// `${{ … }}` block), keeping null as null.
  static String? _rewriteNeedsCondition(
    String? value,
    Map<String, String> renames,
  ) => value == null ? null : _rewriteNeeds(value, renames);

  /// Applies [_rewriteNeedsInExpressions] to every value of [values].
  static Map<String, String> _rewriteNeedsMap(
    Map<String, String> values,
    Map<String, String> renames,
  ) => <String, String>{
    for (final entry in values.entries)
      entry.key: _rewriteNeedsInExpressions(entry.value, renames)!,
  };

  /// `outer && inner`, with each side's `${{ }}` wrapper stripped so the
  /// result is one well-formed expression. Null when both are absent.
  static String? _andConditions(String? outer, String? inner) =>
      _combineConditions(outer, inner, '&&');

  /// `outer || inner`, the advisory combination: either side can make the
  /// inlined job continue-on-error.
  static String? _orConditions(String? outer, String? inner) =>
      _combineConditions(outer, inner, '||');

  static String? _combineConditions(
    String? outer,
    String? inner,
    String operator,
  ) {
    if (outer == null) return inner;
    if (inner == null) return outer;
    return '\${{ ${_unwrapCondition(outer)} $operator '
        '${_unwrapCondition(inner)} }}';
  }

  static String _unwrapCondition(String raw) {
    final match = RegExp(
      r'^\$\{\{(.*)\}\}$',
      dotAll: true,
    ).firstMatch(raw.trim());
    return (match?.group(1) ?? raw).trim();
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

  /// `on.workflow_call.inputs.<name>.default`, stringified, from a callee
  /// workflow document.
  ///
  /// A workflow_call input without a default is simply absent: the expression
  /// expander already resolves a missing input to the empty string.
  static Map<String, String> _callInputDefaults(Object? document) {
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

  static Map<Object?, Object?>? _asMap(Object? node) {
    if (node is Map) return node.cast<Object?, Object?>();
    return null;
  }

  static List<Object?>? _asList(Object? node) {
    if (node is List) return node.cast<Object?>();
    return null;
  }
}
