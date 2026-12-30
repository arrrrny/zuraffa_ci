part of '../manifest_check.dart';

void _checkBannedDependencies(
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  for (final package in packages) {
    final dependencies = package.doc['dependencies'];
    if (dependencies is! YamlMap) continue;
    for (final banned in ManifestCheck.bannedDependencies.entries) {
      if (!dependencies.containsKey(banned.key)) continue;
      // The zuraffa umbrella is the Layer-3 facade a zuraffa-family package
      // legitimately builds on - zuraffa_flutter depends on it and its lib/
      // imports package:zuraffa - so the zuraffa_core substitution rule is
      // held for consumers outside the family, not for the family itself
      // (issue #285).
      if (banned.key == 'zuraffa' && _isZuraffaFamily(package.name)) continue;
      // zuraffa_flutter exports its flutter_test-backed widget driver from
      // lib/ (zuraffa_codegen#2001), so package:flutter_test is a real
      // runtime dependency of that facade, not a misdeclared dev dependency
      // (zuraffa_codegen#2079 tracks moving the backend out of lib/).
      if (banned.key == 'flutter_test' && package.name == 'zuraffa_flutter') {
        continue;
      }
      violations.add(
        ManifestViolation(
          path: package.path,
          message:
              "production dependencies must not contain "
              "'${banned.key}' - ${banned.value}",
        ),
      );
    }
  }
}

/// Whether [name] is a zuraffa-family package - the umbrella and the facades
/// generated on top of it - which build on the zuraffa umbrella by design.
bool _isZuraffaFamily(String? name) =>
    name != null && name.startsWith('zuraffa');

/// The v8 app contract: no legacy v7 dependency survives in either section.
///
/// Unlike the ecosystem ban this checks `dev_dependencies` too - the two
/// codegen entries (`hive_ce_generator`, `json_serializable`) are dev
/// dependencies, and a generator still emitting v7 shapes is the same
/// regression as importing them.
void _checkAppLegacyDependencies(
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  for (final package in packages) {
    for (final section in <String>['dependencies', 'dev_dependencies']) {
      final dependencies = package.doc[section];
      if (dependencies is! YamlMap) continue;
      for (final banned in ManifestCheck.appBannedDependencies.entries) {
        if (!dependencies.containsKey(banned.key)) continue;
        violations.add(
          ManifestViolation(
            path: package.path,
            message:
                "app $section must not contain '${banned.key}' - "
                '${banned.value}',
          ),
        );
      }
    }
  }
}

void _checkPinnedDependencies(
  String root,
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  for (final package in packages) {
    final dependencies = package.doc['dependencies'];
    if (dependencies is YamlMap) {
      final pin = dependencies['zorphy_annotation'];
      // A bare constraint is a String; the map form
      // (`zorphy_annotation: {hosted: ..., version: ...}`) carries the same
      // pin under `version`, and a map without one (path/git) is not a
      // constraint at all.
      final pinText = pin is String
          ? pin
          : pin is YamlMap && pin['version'] is String
          ? pin['version'] as String
          : null;
      if (pinText != null) {
        VersionConstraint? constraint;
        try {
          constraint = VersionConstraint.parse(pinText);
        } on FormatException {
          constraint = null;
        }
        if (constraint == null) {
          violations.add(
            ManifestViolation(
              path: package.path,
              message: "unparseable zorphy_annotation constraint '$pinText'",
            ),
          );
        } else if (!_minimumZorphyAnnotation.allowsAll(constraint)) {
          violations.add(
            ManifestViolation(
              path: package.path,
              message:
                  "zorphy_annotation constraint '$pinText' must allow "
                  '>=3.8.0 - a stale emergency pin blocks solver alignment',
            ),
          );
        }
      }
    }
    _checkCommittedOverrides(
      path: package.path,
      doc: package.doc,
      violations: violations,
    );
    final overridesFile = _committedOverrides(package.directory);
    if (overridesFile == null) continue;
    final overridesPath = p.relative(overridesFile.path, from: root);
    final overridesDoc = _readYaml(overridesFile);
    if (overridesDoc == null) {
      violations.add(
        ManifestViolation(
          path: overridesPath,
          message: 'pubspec_overrides.yaml is not readable YAML',
        ),
      );
      continue;
    }
    _checkCommittedOverrides(
      path: overridesPath,
      doc: overridesDoc,
      violations: violations,
    );
  }
}

void _checkCommittedOverrides({
  required String path,
  required YamlMap doc,
  required List<ManifestViolation> violations,
}) {
  final overrides = doc['dependency_overrides'];
  if (overrides is! YamlMap || overrides.isEmpty) return;
  final allPubDevOnly = overrides.keys.every(
    (key) => key is String && ManifestCheck.isPubDevExclusive(key),
  );
  if (allPubDevOnly) return;
  violations.add(
    ManifestViolation(
      path: path,
      message:
          'remove committed dependency_overrides: before merging '
          '(an app resolving its own lockfile is exempt under '
          '--profile app)',
    ),
  );
}

/// The lowest `zorphy_annotation` constraint a non-app package may declare.
///
/// A capped emergency pin (`>=3.6.1 <3.7.0`, `3.6.2`) or a stale floor
/// (`^3.7.0`) left on `master` blocks every downstream solver alignment, so
/// the declared constraint must be a subset of `>=3.8.0`.
final VersionRange _minimumZorphyAnnotation = VersionRange(
  min: Version(3, 8, 0),
  includeMin: true,
);
