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
      for (final match in privateSrc.allMatches(content)) {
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
/// comment text, leaving code intact.
///
/// Zuraffa-generated code carries explanatory comments that name what it
/// deliberately does not use ("with no package:provider or package:get_it
/// dependency"); scanning the raw text flagged them as violations on the
/// zuraffa facades (issue #285). String and character literals are consumed
/// verbatim so a `//` or `/*` inside one (a URL, for example) is not mistaken
/// for comment syntax, and a comment is replaced by a space rather than
/// removed so the tokens on either side are never joined into a new
/// identifier.
String _stripDartComments(String source) {
  final out = StringBuffer(source.length);
  final length = source.length;
  var i = 0;
  while (i < length) {
    final c = source[i];
    if (c == '/' && i + 1 < length && source[i + 1] == '/') {
      // Line comment: blank to the newline, which the outer loop emits.
      while (i < length && source[i] != '\n') {
        out.write(' ');
        i++;
      }
      continue;
    }
    if (c == '/' && i + 1 < length && source[i + 1] == '*') {
      // Block comment: blank through the closer, keeping the newlines.
      out.write('  ');
      i += 2;
      while (i < length) {
        if (source[i] == '*' && i + 1 < length && source[i + 1] == '/') {
          i += 2;
          break;
        }
        out.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
      continue;
    }
    if (c == '"' || c == "'") {
      i = _consumeDartLiteral(source, i, out);
      continue;
    }
    out.write(c);
    i++;
  }
  return out.toString();
}

/// Consumes the Dart literal starting at [start] - a single-quoted,
/// double-quoted or triple-quoted string or char literal - writes it verbatim
/// to [out], and returns the index just past it.
///
/// A comment marker inside the literal is data, not comment syntax, so the
/// literal is never scanned for comments; backslash escapes are kept as
/// pairs so an escaped quote does not terminate the literal early.
int _consumeDartLiteral(String source, int start, StringBuffer out) {
  final length = source.length;
  final quote = source[start];
  final triple =
      start + 2 < length &&
      source[start + 1] == quote &&
      source[start + 2] == quote;
  out.write(quote);
  var i = start + 1;
  if (triple) {
    out.write(quote);
    out.write(quote);
    i = start + 3;
  }
  while (i < length) {
    final ch = source[i];
    if (ch == r'\') {
      out.write(ch);
      i++;
      if (i < length) {
        out.write(source[i]);
        i++;
      }
      continue;
    }
    out.write(ch);
    if (ch == quote) {
      if (triple) {
        if (i + 2 < length &&
            source[i + 1] == quote &&
            source[i + 2] == quote) {
          out.write(quote);
          out.write(quote);
          i += 3;
          break;
        }
        i++;
        continue;
      }
      i++;
      break;
    }
    i++;
  }
  return i;
}
