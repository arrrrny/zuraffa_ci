/// Rewrites a step's `run:` script before it executes: destructive cache
/// commands are skipped and test concurrency is capped.
library;

/// A script after the guards ran, plus the commands that were skipped.
class ScriptGuardResult {
  ScriptGuardResult({required this.script, required this.skipped});

  /// The script to execute.
  final String script;

  /// The destructive commands that were replaced with a no-op, in order.
  final List<String> skipped;
}

/// Replaces a standalone `flutter clean`, `dart pub cache clean` or
/// `flutter pub cache clean` line with a no-op.
///
/// The point is surgical: a step that cleans a cache and then does real work
/// still does the real work locally, where the cache is the host's and wiping
/// it only makes the next run slower. Lines inside quotes and comments are not
/// commands, and a chained command (`flutter clean && dart pub get`) is not
/// standalone, so both are left alone. With [allowClean] the script is
/// untouched.
ScriptGuardResult interceptDestructiveCacheCommands(
  String script, {
  bool allowClean = false,
}) {
  if (allowClean) return ScriptGuardResult(script: script, skipped: const []);
  final skipped = <String>[];
  final output = <String>[];
  for (final line in script.split('\n')) {
    final command = _standaloneDestructiveCommand(_codeOnly(line));
    if (command == null) {
      output.add(line);
      continue;
    }
    skipped.add(command);
    output
      ..add('# [zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: $command')
      ..add(':');
  }
  return ScriptGuardResult(script: output.join('\n'), skipped: skipped);
}

/// Adds the concurrency cap to a bare `dart test` / `flutter test`, so
/// parallel jobs never each fan out to every core (forklift#176).
///
/// A line that already names its own concurrency is respected: the explicit
/// choice wins over the runner default.
String applyTestConcurrency(String script, int concurrency) {
  if (concurrency < 1) return script;
  return script.split('\n').map((line) {
    final code = _codeOnly(line);
    if (RegExp(r'\bdart\s+test\b').hasMatch(code)) {
      if (RegExp(r'\s-j\s|\s--concurrency[= ]').hasMatch(code)) return line;
      return line.replaceFirst(
        RegExp(r'\bdart\s+test\b'),
        'dart test -j $concurrency',
      );
    }
    if (RegExp(r'\bflutter\s+test\b').hasMatch(code)) {
      if (RegExp(r'\s--concurrency[= ]').hasMatch(code)) return line;
      return line.replaceFirst(
        RegExp(r'\bflutter\s+test\b'),
        'flutter test --concurrency=$concurrency',
      );
    }
    return line;
  }).join('\n');
}

/// The line with comments removed and quoted text blanked out, so a match
/// here means "a real command", never a string or a comment.
String _codeOnly(String line) {
  final buffer = StringBuffer();
  String? quote;
  var index = 0;
  while (index < line.length) {
    final char = line[index];
    if (quote == null) {
      if (char == '#' && (index == 0 || line[index - 1].trim().isEmpty)) {
        break;
      }
      if (char == "'" || char == '"') {
        quote = char;
        buffer.write(' ');
        index += 1;
        continue;
      }
      if (char == '\\' && index + 1 < line.length) {
        buffer.write(line[index + 1]);
        index += 2;
        continue;
      }
      buffer.write(char);
      index += 1;
      continue;
    }
    if (char == '\\' && quote == '"' && index + 1 < line.length) {
      index += 2;
      continue;
    }
    if (char == quote) quote = null;
    index += 1;
  }
  return buffer.toString();
}

/// The full destructive command when [code] is exactly one, else null.
String? _standaloneDestructiveCommand(String code) {
  final trimmed = code.trim();
  if (trimmed.isEmpty) return null;
  final patterns = <RegExp>[
    RegExp(r'^flutter\s+clean(\s+-\S+)*$'),
    RegExp(r'^dart\s+pub\s+cache\s+clean(\s+-\S+)*$'),
    RegExp(r'^flutter\s+pub\s+cache\s+clean(\s+-\S+)*$'),
  ];
  for (final pattern in patterns) {
    if (pattern.hasMatch(trimmed)) return trimmed;
  }
  return null;
}
