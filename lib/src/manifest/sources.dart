part of '../manifest_check.dart';

void _checkSources(
  String root,
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  final partDirective = RegExp(r"""part\s+['"][^'"]*\.g\.dart['"]\s*;""");
  // Split like the banned-symbol table: the scanner must not match itself.
  final header = RegExp(
    r'source:zuraffa'
    r'_core@([^\s|]+)',
  );
  // Per-check, not process-global: a pubspec.lock rewritten between checks
  // must be re-read instead of served from a stale cache.
  final lockVersions = <String, String?>{};
  for (final package in packages) {
    // One walk and one read per file feeds both source scanners.
    for (final file in _dartFiles(package.directory)) {
      final content = _readSource(file);
      if (content == null) continue;
      // A marked file is scanner data (its own tests and fixtures), not
      // subject code: it must be able to name what it bans.
      if (content.contains(ManifestCheck.ignoreMarker)) continue;
      final relative = p.relative(file.path, from: root);
      // The nearest lock decides: a nested package with its own lock must not
      // be graded against the monorepo root's resolution.
      final resolved = _resolvedZuraffaCore(
        root,
        file.parent.path,
        lockVersions,
      );
      // The banned-symbol scan runs on the comment-stripped text so an
      // explanatory comment that names what the code does not use
      // (zuraffa-generated zfa_scope.dart: 'with no package:provider or
      // package:get_it dependency') is not flagged; the proof.v2 header scan
      // keeps the raw text (issue #285).
      final scanSource = _stripDartComments(content);
      if (content.contains('@Zorphy') && partDirective.hasMatch(content)) {
        violations.add(
          ManifestViolation(
            path: relative,
            message:
                'a @Zorphy class must not generate a part .g.dart file '
                '(use the zorphy generator output, not part)',
          ),
        );
      }
      for (var i = 0; i < ManifestCheck.bannedSymbols.length; i++) {
        if (_bannedSymbolPatterns[i].hasMatch(scanSource)) {
          violations.add(
            ManifestViolation(
              path: relative,
              message: "banned symbol '${ManifestCheck.bannedSymbols[i]}'",
            ),
          );
        }
      }
      for (final match in header.allMatches(content)) {
        final claimed = match.group(1)!;
        if (resolved == null) {
          violations.add(
            ManifestViolation(
              path: relative,
              message:
                  'proof.v2 header names zuraffa_core@$claimed but '
                  'pubspec.lock does not resolve zuraffa_core',
            ),
          );
        } else if (!_sameVersion(claimed, resolved)) {
          violations.add(
            ManifestViolation(
              path: relative,
              message:
                  'proof.v2 header names zuraffa_core@$claimed but '
                  'zuraffa_core resolves to $resolved',
            ),
          );
        }
      }
    }
  }
}

/// zuraffa_core's resolved version for [directory]: the nearest
/// `pubspec.lock` at or above it, up to [root]. When that lock is the root
/// lock and the root package is zuraffa_core itself, the version falls back
/// to the root `pubspec.yaml`: a root package is never in its own
/// `pubspec.lock` (pub design), so a root self-header would otherwise be
/// permanently flagged as unresolved.
///
/// One read per lock file, keyed by its path: a package tree may hold many
/// nested packages sharing the workspace root's lock.
String? _resolvedZuraffaCore(
  String root,
  String directory,
  Map<String, String?> lockVersions,
) {
  var current = p.normalize(directory);
  final rootPath = p.normalize(root);
  while (true) {
    final lock = File(p.join(current, 'pubspec.lock'));
    if (lock.existsSync()) {
      final version = lockVersions.putIfAbsent(
        lock.path,
        () => _zuraffaCoreVersion(lock),
      );
      if (version != null) return version;
      if (current == rootPath) return _rootSelfVersion(rootPath);
      return null;
    }
    if (current == rootPath) return null;
    final parent = p.dirname(current);
    if (parent == current ||
        (!p.isWithin(rootPath, parent) && parent != rootPath)) {
      return null;
    }
    current = parent;
  }
}

/// The version of [rootPath]'s package when that root package is
/// zuraffa_core itself, or null otherwise. Read from the root `pubspec.yaml`,
/// which carries the version the root lock cannot.
String? _rootSelfVersion(String rootPath) {
  final doc = _readYaml(File(p.join(rootPath, 'pubspec.yaml')));
  if (doc?['name'] != 'zuraffa_core') return null;
  final version = doc?['version'];
  return version is String ? version : null;
}

/// The v8 app contract: a private `src/` import is a dependency on an
/// implementation detail that no version constraint protects.
///
/// Only `zuraffa` and `zuraffa_core` are checked - they are the packages whose
/// public barrel is the sanctioned surface. `part` is included because it binds
/// a file into another library just as `import` does.
void _checkPrivateSrcImports(
  String root,
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  final privateSrc = RegExp(
    r'''^\s*(?:import|export|part)\s+['"]package:(zuraffa|zuraffa_core)/src/''',
    multiLine: true,
  );
  for (final package in packages) {
    for (final file in _dartFiles(package.directory)) {
      final content = _readSource(file);
      if (content == null) continue;
      // A marked file is scanner data (its own fixtures), not subject code.
      if (content.contains(ManifestCheck.ignoreMarker)) continue;
      // Scan the comment- and non-import-string-masked text so an import
      // mentioned in a comment or an ordinary string is not a private src/
      // import, while real import directives are still seen (issue #313).
      for (final match in privateSrc.allMatches(
        _maskCommentsAndStrings(content),
      )) {
        violations.add(
          ManifestViolation(
            path: p.relative(file.path, from: root),
            message:
                "private src/ import 'package:${match.group(1)}/src/...' - "
                'consume the public barrel instead',
          ),
        );
      }
    }
  }
}

/// zuraffa_core's resolved version in [lock], or null when it does not carry it.
String? _zuraffaCoreVersion(File lock) {
  final doc = _readYaml(lock);
  final packages = doc?['packages'];
  if (packages is! YamlMap) return null;
  final core = packages['zuraffa_core'];
  if (core is! YamlMap) return null;
  final version = core['version'];
  return version is String ? version : null;
}

bool _sameVersion(String a, String b) {
  try {
    return Version.parse(a) == Version.parse(b);
  } on FormatException {
    return a == b;
  }
}

/// [ManifestCheck.bannedSymbols] as whole-token patterns.
///
/// A plain substring match flags unrelated identifiers - `ApiResult.success`,
/// `MyCancelToken`, `CancellationToken`, `SearchQueryParams` - and a false
/// positive fails a clean repo at the CI gate.
final List<RegExp> _bannedSymbolPatterns = <RegExp>[
  for (final symbol in ManifestCheck.bannedSymbols)
    RegExp('\\b${RegExp.escape(symbol)}\\b'),
];

/// Replaces Dart comments with spaces so the banned-symbol scan cannot match
/// comment text, leaving code AND string contents intact.
///
/// Block comments nest (Dart allows `/* outer /* inner */ still */`), and raw
/// strings (`r'C:\'`) are recognized so a backslash there is literal and does
/// not escape the closing quote - the old lexer closed raw strings early and
/// swallowed the rest of the file (issue #313). String contents are preserved
/// on purpose: import paths (`import 'package:get_it/...'`) are string literals
/// and must stay visible to the banned-symbol scan.
String _stripDartComments(String source) {
  final out = StringBuffer(source.length);
  final length = source.length;
  var i = 0;
  while (i < length) {
    final c = source[i];
    final next = i + 1 < length ? source[i + 1] : '';
    if (c == '/' && next == '/') {
      i = _maskLineComment(source, i, out);
      continue;
    }
    if (c == '/' && next == '*') {
      i = _maskBlockComment(source, i, out);
      continue;
    }
    final stringStart = _stringLiteralStartAt(source, i);
    if (stringStart != -1) {
      final end = _stringEnd(source, stringStart);
      out.write(source.substring(stringStart, end));
      i = end;
      continue;
    }
    out.write(c);
    i++;
  }
  return out.toString();
}

/// The index just past a line comment that starts at [start], masked to spaces
/// (the newline itself is kept, so line numbers never shift).
int _maskLineComment(String source, int start, StringBuffer out) {
  var i = start;
  while (i < source.length && source[i] != '\n') {
    out.write(' ');
    i++;
  }
  return i;
}

/// The index just past a block comment that starts at [start], masked to spaces
/// and nested to its matching closer, newlines kept.
int _maskBlockComment(String source, int start, StringBuffer out) {
  var i = start;
  var depth = 0;
  while (i < source.length) {
    final c = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (c == '/' && next == '*') {
      depth++;
      out.write('  ');
      i += 2;
      continue;
    }
    if (c == '*' && next == '/') {
      depth--;
      out.write('  ');
      i += 2;
      if (depth == 0) return i;
      continue;
    }
    out.write(c == '\n' ? '\n' : ' ');
    i++;
  }
  return i;
}

/// The start index of the string literal beginning at [i], or -1. Recognizes a
/// raw `r`/`R` prefix so `r'C:\'` is one literal, not an escaped quote.
int _stringLiteralStartAt(String source, int i) {
  final c = source[i];
  if (c == '"' || c == "'") return i;
  if ((c == 'r' || c == 'R') && i + 1 < source.length) {
    final next = source[i + 1];
    if (next == '"' || next == "'") return i;
  }
  return -1;
}

/// The index just past the string literal that starts at [start], or
/// [source.length] when it is unterminated. Handles a raw prefix (no escapes),
/// triple quotes, backslash escapes and `${...}` interpolation (whose contents
/// must not terminate the string early).
int _stringEnd(String source, int start) {
  final length = source.length;
  var i = start;
  var raw = false;
  if ((source[i] == 'r' || source[i] == 'R') &&
      i + 1 < length &&
      (source[i + 1] == '"' || source[i + 1] == "'")) {
    raw = true;
    i++;
  }
  final quote = source[i];
  final triple =
      i + 2 < length && source[i + 1] == quote && source[i + 2] == quote;
  i += triple ? 3 : 1;
  while (i < length) {
    final c = source[i];
    if (!raw && c == r'\') {
      i++; // escaped character: not a terminator
      if (i < length) i++;
      continue;
    }
    if (!raw && c == r'$' && i + 1 < length && source[i + 1] == '{') {
      i = _skipInterpolation(source, i + 2);
      continue;
    }
    if (triple) {
      if (c == quote &&
          i + 2 < length &&
          source[i + 1] == quote &&
          source[i + 2] == quote) {
        return i + 3;
      }
    } else if (c == quote) {
      return i + 1;
    }
    i++;
  }
  return length;
}

/// The index just past the interpolation that starts just after its `{` at
/// [i], skipping nested braces and any strings/comments inside it.
int _skipInterpolation(String source, int i) {
  final length = source.length;
  var depth = 1;
  while (i < length && depth > 0) {
    final c = source[i];
    final next = i + 1 < length ? source[i + 1] : '';
    if (c == '/' && next == '/') {
      while (i < length && source[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && next == '*') {
      var nested = 0;
      while (i < length) {
        if (source[i] == '/' && i + 1 < length && source[i + 1] == '*') {
          nested++;
          i += 2;
          continue;
        }
        if (source[i] == '*' && i + 1 < length && source[i + 1] == '/') {
          nested--;
          i += 2;
          if (nested == 0) break;
          continue;
        }
        i++;
      }
      continue;
    }
    if (c == '"' || c == "'") {
      i = _stringEnd(source, i);
      continue;
    }
    if (c == '{') {
      depth++;
      i++;
      continue;
    }
    if (c == '}') {
      depth--;
      i++;
      continue;
    }
    i++;
  }
  return i;
}

/// The range [start, end) of the string literal that follows [from] in
/// [source] (skipping whitespace and comments), or null. Used to restore real
/// import paths that `maskNonCode` would mask (issue #313).
({int start, int end})? _readStringLiteralRange(String source, int from) {
  final length = source.length;
  var i = from;
  while (i < length) {
    final c = source[i];
    final next = i + 1 < length ? source[i + 1] : '';
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
      i++;
      continue;
    }
    if (c == '/' && next == '/') {
      while (i < length && source[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && next == '*') {
      var nested = 0;
      while (i < length) {
        if (source[i] == '/' && i + 1 < length && source[i + 1] == '*') {
          nested++;
          i += 2;
          continue;
        }
        if (source[i] == '*' && i + 1 < length && source[i + 1] == '/') {
          nested--;
          i += 2;
          if (nested == 0) break;
          continue;
        }
        i++;
      }
      continue;
    }
    break;
  }
  if (i >= length) return null;
  final start = _stringLiteralStartAt(source, i);
  if (start == -1) return null;
  final end = _stringEnd(source, start);
  return (start: start, end: end);
}

/// The source with comments and non-import string contents masked, so a
/// private src/ or Flutter import mentioned in a comment or an ordinary string
/// is not seen while real import/export/part directives stay visible (issue
/// #313).
///
/// `maskNonCode` masks the import path strings too, which would miss real
/// imports, so those paths are copied back from the original at their aligned
/// offsets (the mask is length-preserving and keeps code).
String _maskCommentsAndStrings(String source) {
  final masked = _maskNonCodeSafe(source);
  if (identical(masked, source)) return source;
  final units = masked.codeUnits.toList();
  final directive = RegExp(r'^[ \t]*(import|export|part)\s', multiLine: true);
  for (final match in directive.allMatches(masked)) {
    final whole = match.group(0)!;
    final keyword = match.group(1)!;
    final keywordEnd = match.start + whole.indexOf(keyword) + keyword.length;
    final range = _readStringLiteralRange(source, keywordEnd);
    if (range == null) continue;
    for (var k = range.start; k < range.end && k < units.length; k++) {
      units[k] = source.codeUnitAt(k);
    }
  }
  return String.fromCharCodes(units);
}

/// `maskNonCode` with a safe fallback: a source the lexer cannot parse (e.g. an
/// unterminated literal in a malformed fixture) falls back to the raw text so
/// the check never crashes (issue #313).
String _maskNonCodeSafe(String source) {
  try {
    return maskNonCode(source);
  } on ExemptionException {
    return source;
  }
}
