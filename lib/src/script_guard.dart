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
/// standalone, so both are left alone. A heredoc body is data, not code, so it
/// is never rewritten. With [allowClean] the script is untouched.
ScriptGuardResult interceptDestructiveCacheCommands(
  String script, {
  bool allowClean = false,
}) {
  if (allowClean) return ScriptGuardResult(script: script, skipped: const []);
  final skipped = <String>[];
  final rewritten = _rewriteCodeLines(script, (line) {
    final command = _standaloneDestructiveCommand(_codeOnly(line));
    if (command == null) return line;
    skipped.add(command);
    return '# [zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: $command\n:';
  });
  return ScriptGuardResult(script: rewritten, skipped: skipped);
}

/// Adds the concurrency cap to a bare `dart test` / `flutter test`, so
/// parallel jobs never each fan out to every core (forklift#176).
///
/// A line that already names its own concurrency is respected: the explicit
/// choice wins over the runner default. Heredoc bodies are data and are left
/// alone, like in [interceptDestructiveCacheCommands].
String applyTestConcurrency(String script, int concurrency) {
  if (concurrency < 1) return script;
  return _rewriteCodeLines(
    script,
    (line) => _rewriteSegments(line, (segment) {
      final code = _codeOnly(segment);
      if (RegExp(r'\bdart\s+test\b').hasMatch(code)) {
        if (RegExp(r'(^|\s)-j(\d|\s|$)|\s--concurrency[= ]').hasMatch(code)) {
          return segment;
        }
        return _replaceCodeMatch(
          segment,
          code,
          RegExp(r'\bdart\s+test\b'),
          'dart test -j $concurrency',
        );
      }
      if (RegExp(r'\bflutter\s+test\b').hasMatch(code)) {
        if (RegExp(r'(^|\s)-j(\d|\s|$)|\s--concurrency[= ]').hasMatch(code)) {
          return segment;
        }
        return _replaceCodeMatch(
          segment,
          code,
          RegExp(r'\bflutter\s+test\b'),
          'flutter test --concurrency=$concurrency',
        );
      }
      return segment;
    }),
  );
}

/// Adds a per-test timeout to a bare `dart test` / `flutter test`, so an
/// off-platform run is not graded by a 30-second window calibrated for one
/// Linux runner (zuraffa_ci#68).
///
/// The flag is `--timeout <duration>` on both runners (`90s`, `2x`, ...). A
/// line that already names its own timeout is respected: the repo's explicit
/// choice wins over the runner default. Heredoc bodies are data and are left
/// alone, like in [interceptDestructiveCacheCommands].
String applyTestTimeout(String script, String timeout) {
  final value = timeout.trim();
  if (value.isEmpty) return script;
  return _rewriteCodeLines(
    script,
    (line) => _rewriteSegments(line, (segment) {
      final code = _codeOnly(segment);
      for (final command in const <String>['dart test', 'flutter test']) {
        final pattern = RegExp('\\b${command.replaceFirst(' ', r'\s+')}\\b');
        if (!pattern.hasMatch(code)) continue;
        if (RegExp(r'\s--timeout[= ]').hasMatch(code)) return segment;
        return _replaceCodeMatch(
          segment,
          code,
          pattern,
          '$command --timeout $value',
        );
      }
      return segment;
    }),
  );
}

/// Replaces the first [pattern] match of [code] in [line].
///
/// [_codeOnly] keeps every index of [line], so the match offsets apply to the
/// original text: a quoted literal before or after the command is never
/// touched, however the pattern's own spelling differs from the raw line.
String _replaceCodeMatch(
  String line,
  String code,
  RegExp pattern,
  String replacement,
) {
  final match = pattern.firstMatch(code);
  if (match == null) return line;
  return line.replaceRange(match.start, match.end, replacement);
}

/// One half-open span of [line] in character offsets.
typedef _Span = ({int start, int end});

/// Rewrites every unquoted segment of [line] — split on `&&`, `||`, `;`, `|`
/// at the offsets [_codeOnly] reports, so a separator inside quotes or
/// backslash-escaped stays inside its segment — with [rewriteSegment], then
/// rejoins the segments with their original separators. A line with no
/// unquoted separator is rewritten whole as a single segment.
String _rewriteSegments(
  String line,
  String Function(String segment) rewriteSegment,
) {
  final code = _codeOnly(line);
  final separators = <_Span>[];
  var index = 0;
  while (index < code.length) {
    final char = code[index];
    if (char == '\\' && index + 1 < code.length) {
      index += 2; // escaped character: not a separator
      continue;
    }
    if (code.startsWith('&&', index) || code.startsWith('||', index)) {
      separators.add((start: index, end: index + 2));
      index += 2;
      continue;
    }
    if (char == ';' || char == '|') {
      separators.add((start: index, end: index + 1));
      index += 1;
      continue;
    }
    index += 1;
  }
  if (separators.isEmpty) return rewriteSegment(line);
  final parts = <String>[];
  var cursor = 0;
  for (final separator in separators) {
    parts.add(line.substring(cursor, separator.start));
    parts.add(line.substring(separator.start, separator.end));
    cursor = separator.end;
  }
  parts.add(line.substring(cursor));
  for (var i = 0; i < parts.length; i += 2) {
    parts[i] = rewriteSegment(parts[i]);
  }
  return parts.join();
}

/// Applies [rewrite] to every code line of [script]. Lines inside a heredoc
/// body are copied verbatim: they are the payload a command reads, so a
/// rewrite there would change the file the step writes.
String _rewriteCodeLines(String script, String Function(String) rewrite) {
  final output = <String>[];
  final pending = <_Heredoc>[];
  for (final line in script.split('\n')) {
    if (pending.isNotEmpty) {
      output.add(line);
      final open = pending.first;
      final candidate = open.stripTabs
          ? line.replaceFirst(RegExp(r'^\t+'), '')
          : line;
      if (candidate == open.delimiter) pending.removeAt(0);
      continue;
    }
    output.add(rewrite(line));
    pending.addAll(_heredocOpeners(line));
  }
  return output.join('\n');
}

/// One `<<WORD` / `<<-WORD` / `<<'WORD'` opener.
typedef _Heredoc = ({String delimiter, bool stripTabs});

/// The heredoc delimiters [line] opens, in order. Quotes and comments are
/// honoured, so a `<<` inside a string or a comment is not an opener.
List<_Heredoc> _heredocOpeners(String line) {
  final openers = <_Heredoc>[];
  String? quote;
  var index = 0;
  var arithDepth = 0;
  while (index < line.length) {
    final char = line[index];
    if (quote != null) {
      if (char == '\\' && quote == '"' && index + 1 < line.length) {
        index += 2;
        continue;
      }
      if (char == quote) quote = null;
      index += 1;
      continue;
    }
    if (char == '#' && (index == 0 || line[index - 1].trim().isEmpty)) break;
    if (char == "'" || char == '"') {
      quote = char;
      index += 1;
      continue;
    }
    if (char == '\\' && index + 1 < line.length) {
      index += 2;
      continue;
    }
    if (char == '(' && index + 1 < line.length && line[index + 1] == '(') {
      arithDepth += 1;
      index += 2;
      continue;
    }
    if (char == ')' &&
        index + 1 < line.length &&
        line[index + 1] == ')' &&
        arithDepth > 0) {
      arithDepth -= 1;
      index += 2;
      continue;
    }
    if (char == '<' && index + 1 < line.length && line[index + 1] == '<') {
      if (arithDepth > 0) {
        index += 2; // arithmetic bit-shift, not a heredoc opener
        continue;
      }
      var cursor = index + 2;
      var stripTabs = false;
      if (cursor < line.length && line[cursor] == '-') {
        stripTabs = true;
        cursor += 1;
      }
      while (cursor < line.length &&
          (line[cursor] == ' ' || line[cursor] == '\t')) {
        cursor += 1;
      }
      final delimiterQuote =
          cursor < line.length && (line[cursor] == "'" || line[cursor] == '"')
          ? line[cursor]
          : null;
      if (delimiterQuote != null) cursor += 1;
      final start = cursor;
      while (cursor < line.length) {
        final current = line[cursor];
        if (delimiterQuote != null) {
          if (current == delimiterQuote) break;
        } else if (RegExp(r'[\s;|&()<>]').hasMatch(current)) {
          break;
        }
        cursor += 1;
      }
      final delimiter = line.substring(start, cursor);
      if (delimiter.isNotEmpty) {
        openers.add((delimiter: delimiter, stripTabs: stripTabs));
      }
      index = delimiterQuote != null && cursor < line.length
          ? cursor + 1
          : cursor;
      continue;
    }
    index += 1;
  }
  return openers;
}

/// The line with comments removed and quoted text blanked out, so a match
/// here means "a real command", never a string or a comment.
///
/// Every index of [line] survives: a blanked character becomes one space, so a
/// caller can map a match offset in the result back onto the original line.
String _codeOnly(String line) {
  final buffer = StringBuffer();
  String? quote;
  var index = 0;
  while (index < line.length) {
    final char = line[index];
    if (quote == null) {
      if (char == '#' && (index == 0 || line[index - 1].trim().isEmpty)) {
        buffer.write(' ' * (line.length - index));
        break;
      }
      if (char == "'" || char == '"') {
        quote = char;
        buffer.write(' ');
        index += 1;
        continue;
      }
      if (char == '\\' && index + 1 < line.length) {
        buffer.write(line.substring(index, index + 2));
        index += 2;
        continue;
      }
      buffer.write(char);
      index += 1;
      continue;
    }
    if (char == '\\' && quote == '"' && index + 1 < line.length) {
      buffer.write('  ');
      index += 2;
      continue;
    }
    if (char == quote) quote = null;
    buffer.write(' ');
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
