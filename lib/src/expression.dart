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
part 'expression_condition.dart';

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
    this.jobId,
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
  final String? jobId;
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

  /// An expression followed by an operator/quote/paren: the shape that must be
  /// evaluated as a boolean/ternary expression rather than treated as a bare
  /// context lookup. The prefix lookups in [_resolve] are ambiguous with this
  /// (`inputs.a == 'x'` would otherwise swallow the comparison as an input
  /// name), so they never run on a match.
  static final RegExp _operatorLike = RegExp(
    "==|!=|<=|>=|<|>|&&|\\|\\||[!()'\"]",
  );

  static final RegExp _functionCall = RegExp(
    r'^([A-Za-z_][A-Za-z0-9_-]*)\((.*)\)$',
    dotAll: true,
  );

  static const Set<String> _directFunctions = <String>{
    'fromJSON',
    'toJSON',
    'hashFiles',
  };

  /// Expands every expression in [input].
  ///
  /// The `${{ ... }}` scanner is quote-aware: an expression may span newlines
  /// and its closing `}}` is the first one outside a single-quoted string (a
  /// `''` is an escaped quote, and a `}}` inside the quoted literal — as in
  /// `fromJSON('{"a":{"b":1}}')` — is part of the expression, not its close,
  /// matching the `if:` tokenizer. An unterminated expression is left verbatim
  /// instead of silently dropping it.
  String expand(String input) {
    if (!input.contains(r'${{')) return input;
    final result = StringBuffer();
    var index = 0;
    while (true) {
      final start = input.indexOf(r'${{', index);
      if (start < 0) {
        result.write(input.substring(index));
        break;
      }
      result.write(input.substring(index, start));
      final bodyStart = start + r'${{'.length;
      final closeStart = _findExpressionEnd(input, bodyStart);
      if (closeStart < 0) {
        // Unterminated: keep the rest verbatim, as the previous regex left it.
        result.write(input.substring(start));
        break;
      }
      result.write(_resolve(input.substring(bodyStart, closeStart).trim()));
      index = closeStart + 2; // past the closing `}}`
    }
    return result.toString();
  }

  /// The index of the `}` opening the `}}` that closes the expression starting
  /// at [start], or -1 when there is none. A single-quoted string is skipped
  /// whole (`''` is an escaped quote inside it), so a `}}` inside one is not
  /// the close; an apostrophe with no closing partner is a literal character,
  /// so a malformed expression still yields its extent and surfaces at
  /// resolution instead of being silently dropped.
  static int _findExpressionEnd(String input, int start) {
    var i = start;
    while (i < input.length) {
      if (input[i] == "'") {
        final close = _findStringEnd(input, i);
        if (close < 0) {
          i += 1; // literal apostrophe, not a string opener
          continue;
        }
        i = close;
        continue;
      }
      if (input.startsWith('}}', i)) return i;
      i += 1;
    }
    return -1;
  }

  /// The index just past the closing quote of the string literal opened by the
  /// `'` at [quoteStart], or -1 when no closing quote exists. `''` inside the
  /// string is an escaped quote, not a close.
  static int _findStringEnd(String input, int quoteStart) {
    var i = quoteStart + 1;
    while (i < input.length) {
      if (input[i] == "'") {
        if (i + 1 < input.length && input[i + 1] == "'") {
          i += 2; // escaped quote inside the string
          continue;
        }
        return i + 1;
      }
      i += 1;
    }
    return -1;
  }

  /// Expands a map of values, or throws on the first unsupported expression.
  Map<String, String> expandAll(Map<String, String> values) {
    return <String, String>{
      for (final entry in values.entries) entry.key: expand(entry.value),
    };
  }

  String _resolve(String expression) {
    final call = _functionCall.firstMatch(expression);
    if (call != null &&
        _directFunctions.contains(call.group(1)!) &&
        _closesAtEnd(expression, call.group(1)!.length)) {
      return _callFunction(call.group(1)!, call.group(2)!);
    }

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
        return workflowFile ?? '';
      case 'github.job':
        return jobId ?? '';
      case 'runner.temp':
        return runnerTemp.path;
      case 'runner.os':
        return runnerOsName(Platform.operatingSystem);
      case 'strategy.job-index':
        return '0';
      case 'strategy.job-total':
        return '1';
    }

    // Value path: a comparison/boolean/ternary expression. GitHub's `&&`
    // yields the left operand when it is falsy and the right one otherwise,
    // and `||` the left when truthy and the right otherwise, so a ternary
    // keeps a string rather than collapsing to a bool; this evaluates the
    // condition parser in value-returning mode and formats the result. A
    // context the parser cannot resolve is still unsupported.
    if (_operatorLike.hasMatch(expression)) {
      try {
        final parser = _ConditionParser(
          _tokenizeCondition(expression),
          this,
          success: true,
          failure: false,
          cancelled: false,
        );
        final value = parser.parseOrValue();
        if (!parser.atEnd) throw UnsupportedExpression(expression);
        return _formatExpressionValue(value);
      } on _UnknownCondition {
        throw UnsupportedExpression(expression);
      } on FormatException {
        throw UnsupportedExpression(expression);
      }
    }

    final needs = RegExp(r'^needs\.([A-Za-z0-9_-]+)\.outputs\.(.+)$')
        .firstMatch(expression);
    if (needs != null) {
      final needsJobId = needs.group(1)!;
      final key = needs.group(2)!;
      final outputs = needsOutputs[needsJobId];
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

  /// True iff the `(` at [openIndex] closes at `expression.length - 1`
  /// outside single-quoted string literals (`''` is an escaped quote).
  static bool _closesAtEnd(String expression, int openIndex) {
    var depth = 0;
    var inQuote = false;
    for (var i = openIndex; i < expression.length; i += 1) {
      final unit = expression.codeUnitAt(i);
      if (inQuote) {
        if (unit == 0x27 /* ' */ ) {
          if (i + 1 < expression.length &&
              expression.codeUnitAt(i + 1) == 0x27) {
            i += 1;
          } else {
            inQuote = false;
          }
        }
        continue;
      }
      if (unit == 0x27 /* ' */ ) {
        inQuote = true;
      } else if (unit == 0x28 /* ( */ ) {
        depth += 1;
      } else if (unit == 0x29 /* ) */ ) {
        depth -= 1;
        if (depth == 0) return i == expression.length - 1;
      }
    }
    return false;
  }

  /// Formats a value-returning expression result the way a `run:` string sees
  /// it: booleans as their GitHub spellings, null as the empty string, JSON
  /// containers re-encoded, and everything else by `toString`.
  static String _formatExpressionValue(Object? value) {
    if (value is bool) return value ? 'true' : 'false';
    if (value == null) return '';
    if (value is Map || value is List) return jsonEncode(value);
    return value.toString();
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
        // jsonEncode writes every finite JSON value exactly as '$decoded'
        // would (a num, a bool, null), but it rejects a non-finite double:
        // `1e400` is a valid JSON number that decodes to Infinity, and
        // GitHub's JSON.parse yields Infinity there too.
        if (decoded is num && !decoded.isFinite) return '$decoded';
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
      if (character == "'") {
        if (quoted && i + 1 < raw.length && raw[i + 1] == "'") {
          // Doubled single quote escapes a literal quote inside a string.
          buffer.write("''");
          i += 1;
          continue;
        }
        quoted = !quoted;
        buffer.write(character);
        continue;
      }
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

  /// Directories the file walk never descends into unless a pattern names
  /// them, mirroring the search skips of `LocalArtifactStore`.
  static const Set<String> _skippedDirectories = <String>{
    '.git',
    '.dart_tool',
    'build',
    '.pub-cache',
  };

  /// The repo-relative files under [root], walked without following links and
  /// pruning the heavyweight directories no [patterns] entry names.
  ///
  /// A symlink is neither a file nor a directory here (`followLinks: false`),
  /// so a broken or cyclic link is skipped instead of crashing the walk.
  static Iterable<String> _walkFiles(
    Directory root,
    List<String> patterns,
  ) sync* {
    final named = <String>{
      for (final pattern in patterns)
        for (final segment in p.posix.split(pattern)) segment,
    };
    final stack = <Directory>[root];
    while (stack.isNotEmpty) {
      final directory = stack.removeLast();
      for (final entity in directory.listSync(followLinks: false)) {
        final name = p.basename(entity.path);
        final skipped =
            _skippedDirectories.contains(name) && !named.contains(name);
        if (entity is Directory) {
          if (skipped) continue;
          stack.add(entity);
        } else if (entity is File) {
          if (skipped) continue; // .git is a file in worktrees/submodules
          yield p.posix.joinAll(
            p.split(p.relative(entity.path, from: root.path)),
          );
        }
      }
    }
  }

  /// `hashFiles(patterns…)`: a SHA-256 over every matching file's relative
  /// path and content digest, in sorted path order. No match is the empty
  /// string, exactly as GitHub returns.
  ///
  /// It is a stable content identity, not a byte-for-byte copy of GitHub's
  /// digest: the local runner only needs two identical trees to hash alike.
  /// Each file is read on its own, so the walk's memory stays bounded by the
  /// largest file, and the path is part of the digest, so two file splits that
  /// concatenate to the same bytes (`a="ab", b="c"` vs `a="a", b="bc"`) or a
  /// rename still hash differently.
  String hashFiles(List<String> patterns) {
    final root = Directory(repoRoot);
    if (!root.existsSync()) return '';
    final matched = <String>{};
    for (final relative in _walkFiles(root, patterns)) {
      if (patterns.any((pattern) => matchesGlob(pattern, relative))) {
        matched.add(relative);
      }
    }
    if (matched.isEmpty) return '';
    final sorted = matched.toList()..sort();
    final manifest = <int>[];
    for (final relative in sorted) {
      final digest = sha256Hex(
        File(p.join(root.path, relative)).readAsBytesSync(),
      );
      manifest.addAll(utf8.encode('$relative\u0000$digest\n'));
    }
    return sha256Hex(manifest);
  }
}

/// Evaluates an `if:` expression: `always()`, `success()`, `failure()`,
/// `cancelled()`, `contains()`, `startsWith()`, `endsWith()`, `&&`, `||`,
/// `!`, `==`, `!=` and parentheses, with the same context expansion the
/// steps use.
///
/// Returns null when the condition is outside that subset or reads a context
/// this run cannot supply, so the caller runs the step and records a gap
/// rather than guessing a verdict.
bool? evaluateCondition(
  String raw,
  ExpressionContext context, {
  bool success = true,
  bool failure = false,
  bool cancelled = false,
}) {
  var expression = raw.trim();
  final wrapped = RegExp(
    r'^\$\{\{(.*)\}\}$',
    dotAll: true,
  ).firstMatch(expression);
  if (wrapped != null) expression = wrapped.group(1)!.trim();

  try {
    final parser = _ConditionParser(
      _tokenizeCondition(expression),
      context,
      success: success,
      failure: failure,
      cancelled: cancelled,
    );
    final value = parser.parseOr();
    if (!parser.atEnd) return null;
    return _truthy(value);
  } on _UnknownCondition {
    return null;
  } on FormatException {
    return null;
  }
}

bool _truthy(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0 && !value.isNaN;
  if (value == null) return false;
  return value.toString().isNotEmpty;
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
