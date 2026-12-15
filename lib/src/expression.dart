/// Expansion of the `${{ ... }}` expressions a workflow uses, limited to the
/// contexts a local run can actually supply.
///
/// Anything else raises [UnsupportedExpression] instead of expanding to an
/// empty string: a step that silently loses its base ref or matrix value would
/// report a verdict about a command nobody wrote.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'glob.dart';
import 'model.dart';
import 'sha256.dart';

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
    this.vars = const {},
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

  /// `vars.<name>` configuration variables. GitHub resolves an undefined
  /// variable to the empty string, so a missing key is `''`, not an error.
  final Map<String, String> vars;

  /// `github.ref` for the event being simulated.
  ///
  /// A pull_request run checks out the merge ref, so it is `refs/pull/…/merge`
  /// (`local` stands in for the PR number a local run does not have); a push
  /// run is the pushed branch. Null when nothing names a branch at all.
  String? get ref {
    if (eventName == 'pull_request') return 'refs/pull/local/merge';
    final head = headBranch;
    if (head != null && head.isNotEmpty && head != 'HEAD') {
      return 'refs/heads/$head';
    }
    final base = baseBranch;
    if (base != null && base.isNotEmpty) return 'refs/heads/$base';
    return null;
  }

  /// `github.ref_name`: the short form of [ref].
  String? get refName {
    final full = ref;
    if (full == null) return null;
    if (full.startsWith('refs/heads/')) return full.substring(11);
    if (full.startsWith('refs/pull/')) return full.substring(10);
    return full;
  }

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
    final call = RegExp(r'^([A-Za-z_][A-Za-z0-9_-]*)\((.*)\)$', dotAll: true)
        .firstMatch(expression);
    if (call != null) return _callFunction(call.group(1)!, call.group(2)!);

    switch (expression) {
      case 'github.base_ref':
        return baseBranch ?? '';
      case 'github.head_ref':
        return headBranch ?? '';
      case 'github.sha':
        return commit ?? '';
      case 'github.ref':
        return _required(ref, expression);
      case 'github.ref_name':
        return _required(refName, expression);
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

    final varsMatch = RegExp(r'^vars\.(.+)$').firstMatch(expression);
    if (varsMatch != null) return vars[varsMatch.group(1)!] ?? '';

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

  /// A value that must exist: `github.ref` has no meaning without a branch.
  String _required(String? value, String expression) {
    if (value == null) throw UnsupportedExpression(expression);
    return value;
  }

  /// Expands one function call. The argument list is split at top-level
  /// commas, so a nested call keeps its own arguments together.
  String _callFunction(String name, String rawArguments) {
    final arguments = _splitArguments(rawArguments)
        .map((argument) => _resolveArgument(argument))
        .toList();
    switch (name) {
      case 'fromJSON':
        if (arguments.length != 1) break;
        final decoded = jsonDecode(arguments.single);
        if (decoded is String) return decoded;
        if (decoded is num || decoded is bool || decoded == null) {
          return '$decoded';
        }
        return jsonEncode(decoded);
      case 'toJSON':
        if (arguments.length != 1) break;
        // A string-only expander loses the argument's type; re-encoding a
        // value that already is JSON keeps `toJSON(fromJSON(x))` faithful.
        final raw = arguments.single;
        try {
          return jsonEncode(jsonDecode(raw));
        } on FormatException {
          return jsonEncode(raw);
        }
      case 'hashFiles':
        return hashFiles(arguments);
    }
    throw UnsupportedExpression('$name($rawArguments)');
  }

  /// Splits an argument list at commas outside quotes and parentheses.
  static List<String> _splitArguments(String raw) {
    final arguments = <String>[];
    final buffer = StringBuffer();
    var depth = 0;
    var quoted = false;
    for (var i = 0; i < raw.length; i++) {
      final character = raw[i];
      if (character == "'") quoted = !quoted;
      if (!quoted) {
        if (character == '(') depth += 1;
        if (character == ')') depth -= 1;
        if (character == ',' && depth == 0) {
          arguments.add(buffer.toString());
          buffer.clear();
          continue;
        }
      }
      buffer.write(character);
    }
    if (buffer.isNotEmpty) arguments.add(buffer.toString());
    return arguments;
  }

  /// One argument: a quoted literal (GitHub doubles an inner quote) or a
  /// nested expression.
  String _resolveArgument(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length >= 2 &&
        trimmed.startsWith("'") &&
        trimmed.endsWith("'")) {
      return trimmed.substring(1, trimmed.length - 1).replaceAll("''", "'");
    }
    return _resolve(trimmed);
  }

  /// `hashFiles(patterns…)`: the SHA-256 of every matching file's bytes,
  /// concatenated in sorted path order. No match is the empty string, exactly
  /// as GitHub returns.
  ///
  /// It is a stable content identity, not a byte-for-byte copy of GitHub's
  /// digest: the local runner only needs two identical trees to hash alike.
  String hashFiles(List<String> patterns) {
    final root = Directory(repoRoot);
    if (!root.existsSync()) return '';
    final matched = <String>{};
    for (final entity in root.listSync(recursive: true)) {
      if (entity is! File) continue;
      final relative =
          p.posix.joinAll(p.split(p.relative(entity.path, from: root.path)));
      if (patterns.any((pattern) => matchesGlob(pattern, relative))) {
        matched.add(relative);
      }
    }
    if (matched.isEmpty) return '';
    final sorted = matched.toList()..sort();
    final bytes = <int>[];
    for (final relative in sorted) {
      bytes.addAll(File(p.join(root.path, relative)).readAsBytesSync());
    }
    return sha256Hex(bytes);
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
