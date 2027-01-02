part of '../manifest_check.dart';

/// The OS implementation directory suffixes a federated plugin is laid out
/// with (`foo_android`, `foo_web`, …).
const Set<String> _federatedPlatformSuffixes = <String>{
  '_android',
  '_ios',
  '_macos',
  '_linux',
  '_windows',
  '_web',
};

/// The `flutter.plugin.platforms` map of [doc], as `<os>` -> `default_package`.
Map<String, String> _endorsements(YamlMap doc) {
  final flutter = doc['flutter'];
  if (flutter is! YamlMap) return const <String, String>{};
  final plugin = flutter['plugin'];
  if (plugin is! YamlMap) return const <String, String>{};
  final platforms = plugin['platforms'];
  if (platforms is! YamlMap) return const <String, String>{};
  final endorsements = <String, String>{};
  for (final entry in platforms.entries) {
    final config = entry.value;
    if (config is! YamlMap) continue;
    final defaultPackage = config['default_package'];
    if (defaultPackage is String && defaultPackage.isNotEmpty) {
      endorsements[entry.key.toString()] = defaultPackage;
    }
  }
  return endorsements;
}

/// Whether [doc] declares a `flutter.plugin` block at all — i.e. it is a real
/// Flutter plugin rather than a pure-Dart package that injects its channel seam.
bool _declaresFlutterPlugin(YamlMap doc) {
  final flutter = doc['flutter'];
  return flutter is YamlMap && flutter['plugin'] is YamlMap;
}

/// The roots of the tree's intentionally pure-Dart federated families: a
/// facade package `<name>` (not a platform suffix, not `_platform_interface`)
/// that declares no `flutter.plugin`, owns a `<name>_platform_interface`
/// member, and every `<name>_<os>` implementation in its family also declares
/// no `flutter.plugin`. Such a family endorses no `default_package` by
/// design — the adapters are pure-Dart packages that inject their channel
/// seam — so the "must endorse" contract does not apply.
/// (zuraffa_auth#74)
Set<String> _pureDartFacadeRoots(List<_ManifestPackage> packages) {
  final byName = <String, _ManifestPackage>{};
  for (final package in packages) {
    final name = package.name;
    if (name != null) byName.putIfAbsent(name, () => package);
  }
  final roots = <String>{};
  for (final package in packages) {
    final facade = package.name;
    if (facade == null) continue;
    if (_federatedPlatformSuffixes.any(facade.endsWith) ||
        facade.endsWith('_platform_interface')) {
      continue;
    }
    if (_declaresFlutterPlugin(package.doc)) continue;
    if (byName['${facade}_platform_interface'] == null) continue;
    final implementations = packages.where((member) {
      final name = member.name;
      return name != null &&
          name.startsWith('${facade}_') &&
          _federatedPlatformSuffixes.any(name.endsWith);
    }).toList();
    if (implementations.isEmpty) continue;
    if (implementations.every(
      (member) => !_declaresFlutterPlugin(member.doc),
    )) {
      roots.add(facade);
    }
  }
  return roots;
}

/// Whether the tree is pure-Dart-only federated: every package that looks
/// federated or declares `flutter.plugin` belongs to one of the tree's
/// pure-Dart facade families. When a tree is pure-only the "must endorse"
/// contract does not apply and the bypass is safe; a single plugin facade or
/// implementation outside the families keeps the bypass off, so it is still
/// enforced.
/// (zuraffa_auth#74)
bool _isPureDartOnlyFederatedTree(List<_ManifestPackage> packages) {
  final roots = _pureDartFacadeRoots(packages);
  for (final package in packages) {
    final name = package.name;
    if (name == null) continue;
    final looksFederated =
        name.endsWith('_platform_interface') ||
        _federatedPlatformSuffixes.any(name.endsWith);
    if (!looksFederated && !_declaresFlutterPlugin(package.doc)) continue;
    final inFamily = roots.any(
      (root) => name == root || name.startsWith('${root}_'),
    );
    if (!inFamily) return false;
  }
  return true;
}

/// Whether [source] names [marker] as a whole token.
bool _mentions(String source, String marker) =>
    RegExp('\\b${RegExp.escape(marker)}\\b').hasMatch(source);

/// Whether any `.dart` file under `<directory>/test` names [marker].
bool _testMentions(String directory, String marker) {
  final test = Directory(p.join(directory, 'test'));
  if (!test.existsSync()) return false;
  for (final file in _walk(test)) {
    if (!file.path.endsWith('.dart')) continue;
    final source = _readSource(file);
    if (source == null) continue;
    // A marked file is scanner data, not subject code; and a mention inside a
    // comment or string literal is not a real reference (issue #313).
    if (source.contains(ManifestCheck.ignoreMarker)) continue;
    if (_mentions(_maskCommentsAndStrings(source), marker)) return true;
  }
  return false;
}

/// The federated-plugin contract: endorsements agree with the packages on
/// disk, the family is one version, the platform interface is kernel-only, and
/// its barrels carry their API goldens and the shared conformance suite.
///
/// The app-facing package is any package declaring
/// `flutter.plugin.platforms`; its family is every package named after it
/// (`<app>_platform_interface`, `<app>_android`, …). A repository with several
/// plugins checks each family independently.
void _checkFederatedPlugin(
  String root,
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
) {
  final byName = <String, _ManifestPackage>{};
  for (final package in packages) {
    final name = package.name;
    if (name != null) byName.putIfAbsent(name, () => package);
  }
  final appFacing = packages
      .where((package) => _endorsements(package.doc).isNotEmpty)
      .toList();
  final looksFederated = packages.any((package) {
    final name = package.name;
    return name != null &&
        (name.endsWith('_platform_interface') ||
            _federatedPlatformSuffixes.any(name.endsWith));
  });
  if (appFacing.isEmpty) {
    // A tree with no federated package at all passes vacuously: the profile is
    // selected per repository, and there is no plugin to endorse. Once a
    // platform interface or implementation exists, the missing app-facing
    // package is a real hole — EXCEPT when the family is intentionally
    // pure-Dart: the facade declares no `flutter.plugin` and every adapter is
    // a pure-Dart package that injects its channel seam, so the family
    // correctly endorses no `default_package` and there is no endorsement
    // contract to enforce (zuraffa_auth#74).
    if (!looksFederated) return;
    if (_isPureDartOnlyFederatedTree(packages)) return;
    violations.add(
      ManifestViolation(
        path: packages.isEmpty ? 'pubspec.yaml' : packages.first.path,
        message:
            'federated-plugin: no package declares '
            'flutter.plugin.platforms - the app-facing package must endorse '
            'its platform implementations',
      ),
    );
    return;
  }

  for (final app in appFacing) {
    final appName = app.name ?? _packageNameOf(app);
    final endorsements = _endorsements(app.doc);
    final family = packages
        .where(
          (package) =>
              package.name == appName ||
              (package.name?.startsWith('${appName}_') ?? false),
        )
        .toList();
    final interfaces = family
        .where(
          (package) => package.name?.endsWith('_platform_interface') ?? false,
        )
        .toList();
    final implementations = family
        .where(
          (package) =>
              package.name != null &&
              _federatedPlatformSuffixes.any(package.name!.endsWith),
        )
        .toList();

    // 1. Every endorsement names a real package, and every implementation is
    // endorsed. A `default_package` pointing at a renamed or deleted package
    // is a registration that silently binds nothing.
    for (final entry in endorsements.entries) {
      if (!byName.containsKey(entry.value)) {
        violations.add(
          ManifestViolation(
            path: app.path,
            message:
                "federated-plugin: '$appName' endorses '${entry.value}' for "
                "${entry.key} but no package of that name exists in the "
                'workspace',
          ),
        );
      }
    }
    final endorsed = endorsements.values.toSet();
    for (final implementation in implementations) {
      final name = implementation.name!;
      if (!endorsed.contains(name)) {
        violations.add(
          ManifestViolation(
            path: implementation.path,
            message:
                "federated-plugin: platform package '$name' is not endorsed "
                "by '$appName' - add it under "
                'flutter.plugin.platforms.<os>.default_package',
          ),
        );
      }
    }

    // 2. One version across the app-facing package, the platform interface and
    // every implementation: a federated family publishes together.
    final expected = app.doc['version'];
    if (expected is String) {
      for (final member in family) {
        final version = member.doc['version'];
        if (version is! String || version == expected) continue;
        violations.add(
          ManifestViolation(
            path: member.path,
            message:
                "federated-plugin: '${member.name}' is at version "
                "'$version', out of lockstep with '$appName' at '$expected'",
          ),
        );
      }
    }

    // 3. The platform interface is the kernel-facing contract: zuraffa_core
    // only, no Flutter widgets, no third-party platform SDK.
    for (final interface in interfaces) {
      final name = interface.name!;
      final dependencies = interface.doc['dependencies'];
      if (dependencies is YamlMap) {
        for (final dependency in dependencies.keys) {
          if (dependency == 'zuraffa_core') continue;
          violations.add(
            ManifestViolation(
              path: interface.path,
              message:
                  "federated-plugin: platform interface '$name' must depend "
                  "on zuraffa_core only, found '$dependency'",
            ),
          );
        }
      }
      for (final file in _dartFiles(interface.directory)) {
        final source = _readSource(file);
        if (source == null) continue;
        // A marked file is scanner data, not subject code; and an import inside
        // a comment or string literal is not a Flutter dependency (issue #313).
        if (source.contains(ManifestCheck.ignoreMarker)) continue;
        for (final match in _flutterImport.allMatches(
          _maskCommentsAndStrings(source),
        )) {
          violations.add(
            ManifestViolation(
              path: p.relative(file.path, from: root),
              message:
                  "federated-plugin: platform interface '$name' imports "
                  "Flutter widgets ('${match.group(1)}'); it must stay "
                  'zuraffa_core only',
            ),
          );
        }
      }

      // 4. The shared conformance suite is what pins a platform adapter:
      // registerWith binds a port, a cancelled context stays a typed failure,
      // the taxonomy classifies every native error, stop() leaks nothing
      // (zuraffa_core#362).
      final covered =
          _testMentions(interface.directory, _conformanceSuite) ||
          family.any(
            (member) => _testMentions(member.directory, _conformanceSuite),
          );
      if (!covered) {
        violations.add(
          ManifestViolation(
            path: interface.path,
            message:
                "federated-plugin: platform interface '$name' has no test "
                'referencing $_conformanceSuite - the adapter contract is '
                'uncovered (zuraffa_core#362)',
          ),
        );
      }
    }

    // 5. A barrel without its api.txt golden has no reviewed public surface,
    // and a golden without the barrel proves nothing.
    for (final member in <_ManifestPackage>[app, ...interfaces]) {
      final name = member.name ?? _packageNameOf(member);
      final barrel = File(p.join(member.directory, 'lib', '$name.dart'));
      if (!barrel.existsSync()) {
        violations.add(
          ManifestViolation(
            path: member.path,
            message:
                "federated-plugin: '$name' has no lib/$name.dart barrel - "
                'there is no public surface to prove',
          ),
        );
      }
      final golden = File(p.join(member.directory, 'api.txt'));
      final text = golden.existsSync() ? golden.readAsStringSync().trim() : '';
      if (text.isEmpty) {
        violations.add(
          ManifestViolation(
            path: member.path,
            message:
                "federated-plugin: '$name' has no api.txt golden - commit "
                'the reviewed public API',
          ),
        );
      }
    }
  }
}

/// A package's `name:` or its directory when the pubspec carries none.
String _packageNameOf(_ManifestPackage package) =>
    package.name ?? p.basename(package.directory);

/// `package:flutter/...` imports, the widget dependency the platform
/// interface must not have.
final RegExp _flutterImport = RegExp(
  r'''^\s*(?:import|export)\s+['"](package:flutter/[^'"]+)['"]''',
  multiLine: true,
);

/// The kernel's shared platform conformance suite (zuraffa_core#362).
const String _conformanceSuite = 'ZfaPlatformConformanceSuite';
