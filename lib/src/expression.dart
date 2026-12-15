/// Expansion of the `${{ ... }}` expressions a workflow uses, limited to the
/// contexts a local run can actually supply.
///
/// Anything else raises [UnsupportedExpression] instead of expanding to an
/// empty string: a step that silently loses its base ref or matrix value would
/// report a verdict about a command nobody wrote.
library;

import 'dart:io';

import 'model.dart';

/// The values a workflow expression may reference during a local run.
class ExpressionContext {
  ExpressionContext({
    required this.repoRoot,
    required this.runnerTemp,
    this.baseBranch,
    this.headBranch,
    this.commit,
    this.eventName,
    this.eventBefore,
    this.workflowFile,
    this.matrix = const {},
    this.env = const {},
    this.secrets = const {},
    this.inputs = const {},
    this.actionPath,
    this.needsOutputs = const {},
    this.stepsOutputs = const {},
  });

  final String repoRoot;
  final Directory runnerTemp;
  final String? baseBranch;
  final String? headBranch;
  final String? commit;

  /// The event being simulated (`pull_request`, `push`), for
  /// `${{ github.event_name }}`.
  final String? eventName;

  /// The commit a push started from, for `${{ github.event.before }}`. A
  /// `pull_request` run has no such field; the local runner fills it from
  /// `--before` so a scope decision keyed on the pushed range can still run.
  final String? eventBefore;
  final String? workflowFile;
  final Map<String, String> matrix;
  final Map<String, String> env;

  /// `inputs.<name>` for a reusable workflow's job or a composite action's
  /// steps.
  final Map<String, String> inputs;

  /// The directory of the composite action being expanded, for
  /// `${{ github.action_path }}`. Null outside a composite action.
  final String? actionPath;

  /// `secrets.<NAME>` values this run holds. A name that is not here resolves
  /// to the empty string, exactly as GitHub resolves an unset secret.
  final Map<String, String> secrets;

  /// Secret names this run read that had no value, recorded while an `if:` is
  /// evaluated so the runner can tell "false because the secret is unset" from
  /// an ordinary false condition.
  final Set<String> unsetSecretsRead = <String>{};

  /// When true, an unset secret resolves to a non-empty placeholder instead of
  /// `''`. The runner re-evaluates a false `if:` under this mode: if it becomes
  /// true, the only reason it was false was the unset secret.
  bool treatUnsetSecretsAsSet = false;

  /// `job id` -> `output name` -> value, gathered from the jobs already run.
  final Map<String, Map<String, String>> needsOutputs;

  /// `step id` -> `output name` -> value, gathered from this job's steps. What
  /// `${{ steps.<id>.outputs.<name> }}` reads - without it a job that passes a
  /// value from one step to the next cannot run at all.
  final Map<String, Map<String, String>> stepsOutputs;

  static final RegExp _expression = RegExp(r'\$\{\{(.*?)\}\}');

  /// Expands every expression in [input].
  String expand(String input) {
    if (!input.contains(r'${{')) return input;
    return input.replaceAllMapped(_expression, (match) {
      return _resolve(match.group(1)!.trim());
    });
  }

  /// Expands a map of values, or throws on the first unsupported expression.
  Map<String, String> expandAll(Map<String, String> values) {
    return <String, String>{
      for (final entry in values.entries) entry.key: expand(entry.value),
    };
  }

  String _resolve(String expression) {
    switch (expression) {
      case 'github.base_ref':
        return baseBranch ?? '';
      case 'github.head_ref':
        return headBranch ?? '';
      case 'github.sha':
        return commit ?? '';
      case 'github.event_name':
        return eventName ?? '';
      case 'github.event.before':
        if (eventBefore == null) throw UnsupportedExpression(expression);
        return eventBefore!;
      case 'github.workspace':
        return repoRoot;
      case 'github.action_path':
        if (actionPath == null) throw UnsupportedExpression(expression);
        return actionPath!;
      case 'github.workflow':
      case 'github.job':
        return workflowFile ?? '';
      case 'runner.temp':
        return runnerTemp.path;
      case 'runner.os':
        return runnerOsName(Platform.operatingSystem);
      case 'strategy.job-index':
        return '0';
      case 'strategy.job-total':
        return '1';
    }

    final needs = RegExp(r'^needs\.([A-Za-z0-9_-]+)\.outputs\.(.+)$')
        .firstMatch(expression);
    if (needs != null) {
      final jobId = needs.group(1)!;
      final key = needs.group(2)!;
      final outputs = needsOutputs[jobId];
      if (outputs == null || !outputs.containsKey(key)) {
        throw UnsupportedExpression(expression);
      }
      return outputs[key]!;
    }

    final steps = RegExp(r'^steps\.([A-Za-z0-9_-]+)\.outputs\.(.+)$')
        .firstMatch(expression);
    if (steps != null) {
      final stepId = steps.group(1)!;
      final key = steps.group(2)!;
      final outputs = stepsOutputs[stepId];
      if (outputs == null || !outputs.containsKey(key)) {
        throw UnsupportedExpression(expression);
      }
      return outputs[key]!;
    }

    final matrixMatch = RegExp(r'^matrix\.(.+)$').firstMatch(expression);
    if (matrixMatch != null) {
      final value = matrix[matrixMatch.group(1)!];
      if (value == null) throw UnsupportedExpression(expression);
      return value;
    }

    final envMatch = RegExp(r'^env\.(.+)$').firstMatch(expression);
    if (envMatch != null) {
      final value = env[envMatch.group(1)!];
      if (value == null) throw UnsupportedExpression(expression);
      return value;
    }

    final inputMatch = RegExp(r'^inputs\.(.+)$').firstMatch(expression);
    if (inputMatch != null) {
      // GitHub resolves an input that was not supplied to ''.
      return inputs[inputMatch.group(1)!] ?? '';
    }

    final secretMatch = RegExp(r'^secrets\.(.+)$').firstMatch(expression);
    if (secretMatch != null) {
      final name = secretMatch.group(1)!;
      // GitHub resolves secret names case-insensitively; a workflow that
      // spells `secrets.token` must read the `TOKEN` value.
      final value = _lookupSecret(secrets, name) ?? '';
      if (value.isEmpty) {
        unsetSecretsRead.add(name);
        if (treatUnsetSecretsAsSet) return '__local_ci_secret_set__';
      }
      return value;
    }

    throw UnsupportedExpression(expression);
  }
}

/// The value of [name] in [secrets], matching GitHub's case-insensitive
/// secret-name resolution: an exact key wins, then any key that differs only
/// in case.
String? _lookupSecret(Map<String, String> secrets, String name) {
  final exact = secrets[name];
  if (exact != null) return exact;
  final lower = name.toLowerCase();
  for (final entry in secrets.entries) {
    if (entry.key.toLowerCase() == lower) return entry.value;
  }
  return null;
}
