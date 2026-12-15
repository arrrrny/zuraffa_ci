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
  final resolved = _resolvedZuraffaCore(root);
  for (final package in packages) {
    // One walk and one read per file feeds both source scanners.
    for (final file in _dartFiles(package.directory)) {
      final content = _readSource(file);
      if (content == null) continue;
      final relative = p.relative(file.path, from: root);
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
        if (_bannedSymbolPatterns[i].hasMatch(content)) {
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
                  'pubspec.lock resolves zuraffa_core $resolved',
            ),
          );
        }
      }
    }
  }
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

String? _resolvedZuraffaCore(String root) {
  final lock = File(p.join(root, 'pubspec.lock'));
  if (!lock.existsSync()) return null;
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
