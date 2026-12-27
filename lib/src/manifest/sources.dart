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
      final resolved = _resolvedZuraffaCore(root, file.parent.path);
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
      // The banned-symbol scan runs on comment-free text: a doc comment that
      // merely mentions a banned package name is not a violation (issue #269).
      final code = _stripComments(content);
      for (var i = 0; i < ManifestCheck.bannedSymbols.length; i++) {
        if (_bannedSymbolPatterns[i].hasMatch(code)) {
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
final Map<String, String?> _lockVersions = <String, String?>{};

String? _resolvedZuraffaCore(String root, String directory) {
  var current = p.normalize(directory);
  final rootPath = p.normalize(root);
  while (true) {
    final lock = File(p.join(current, 'pubspec.lock'));
    if (lock.existsSync()) {
      final version = _lockVersions.putIfAbsent(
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

/// Strips line (`//`) and block (`/* ... */`) comments from [source].
///
/// String literals are copied verbatim, so a `//` or `/*` inside one (a URL, an
/// example string) never starts a comment and a banned symbol inside string
/// data stays visible to the scanner. A comment is replaced by a single space,
/// matching Dart's own lexer, where a comment separates tokens just as a space
/// does, so stripping can never join two tokens into a new symbol.
///
/// The banned-symbol scan runs on the stripped text: a doc comment that merely
/// mentions a banned package name is not a violation (issue #269).
String _stripComments(String source) {
  final buffer = StringBuffer();
  var index = 0;
  while (index < source.length) {
    final char = source[index];
    if (char == '/' &&
        index + 1 < source.length &&
        (source[index + 1] == '/' || source[index + 1] == '*')) {
      final lineComment = source[index + 1] == '/';
      index += 2;
      while (index < source.length) {
        final current = source[index];
        if (lineComment) {
          if (current == '\n') {
            buffer.write('\n');
            index++;
            break;
          }
          index++;
          continue;
        }
        if (current == '*' &&
            index + 1 < source.length &&
            source[index + 1] == '/') {
          buffer.write(' ');
          index += 2;
          break;
        }
        if (current == '\n') buffer.write('\n');
        index++;
      }
      continue;
    }
    if (char == '"' || char == '\'') {
      final quote = char;
      final isTriple =
          index + 2 < source.length &&
          source[index + 1] == quote &&
          source[index + 2] == quote;
      final terminator = isTriple ? '$quote$quote$quote' : quote;
      buffer.write(terminator);
      index += isTriple ? 3 : 1;
      while (index < source.length) {
        final current = source[index];
        if (current == '\\') {
          buffer.write(current);
          if (index + 1 < source.length) buffer.write(source[index + 1]);
          index += 2;
          continue;
        }
        if (current == quote) {
          if (isTriple) {
            if (source.startsWith(terminator, index)) {
              buffer.write(terminator);
              index += 3;
              break;
            }
          } else {
            buffer.write(current);
            index++;
            break;
          }
        }
        buffer.write(current);
        index++;
      }
      continue;
    }
    buffer.write(char);
    index++;
  }
  return buffer.toString();
}
