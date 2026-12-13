/// The `zci manifest-check` subcommand: a pure YAML + file-content scanner.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

import 'workspace_command.dart';

/// One rule violation, with the file that carries it.
class ManifestViolation {
  ManifestViolation({required this.path, required this.message});

  /// The file the violation was found in, relative to the scan root.
  final String path;

  /// What the rule expected, in one line.
  final String message;

  @override
  String toString() => '$path: $message';
}

/// Scans a repository's manifests and sources against one profile's rules.
///
/// Pure YAML and file-content scanning: no `package:analyzer`, so startup stays
/// in the tens of milliseconds and the check runs on every repo.
///
/// The profile decides which rules apply:
///
/// * `kernel` - version lockstep, Zorphy/`.g.dart` and v7 symbol guard,
///   `proof.v2` header skew, the `zorphy_annotation >=3.8.0` floor and the
///   committed-`dependency_overrides` ban.
/// * `ecosystem-dart`, `ecosystem-flutter` - the above plus the banned
///   production dependencies (`zuraffa`, `get_it`, `provider`, `flutter_test`).
/// * `app` - an application may depend on `zuraffa` itself, and may pin or
///   override dependencies while it resolves its own lockfile, so only the
///   source-level guards and the lockstep/header checks apply.
class ManifestCheck {
  ManifestCheck({required this.root, void Function(String)? emit})
      : emit = emit ?? stdout.writeln;

  /// The profiles a check may run under.
  static const List<String> profiles = <String>[
    'kernel',
    'ecosystem-dart',
    'ecosystem-flutter',
    'app',
  ];

  /// Production dependencies no ecosystem package may carry.
  static const Map<String, String> bannedDependencies = <String, String>{
    'zuraffa': "use 'zuraffa_core' instead of 'zuraffa'",
    'get_it':
        'get_it is banned; wire dependencies via compile-time AppCompositionFactory and ZfaModule',
    'provider': "provider is banned; use zuraffa_core's state",
    'flutter_test': 'flutter_test belongs in dev_dependencies, not production',
  };

  /// Symbols the v7 era exposed and the v8 kernel replaced.
  ///
  /// Each token is split across adjacent literals so this scanner's own source
  /// never carries the sequence it bans - a self-check must pass itself.
  static const List<String> bannedSymbols = <String>[
    'package:get'
        '_it',
    'package:pro'
        'vider',
    'GetIt.'
        'instance',
    'Cancel'
        'Token',
    'Query'
        'Params',
    'Result.'
        'success',
    'Result.'
        'failure',
    'Unauthorized'
        'Failure',
  ];

  /// [bannedSymbols] as whole-token patterns.
  ///
  /// A plain substring match flags unrelated identifiers - `ApiResult.success`,
  /// `MyCancelToken`, `CancellationToken`, `SearchQueryParams` - and a false
  /// positive fails a clean repo at the CI gate.
  static final List<RegExp> _bannedSymbolPatterns = <RegExp>[
    for (final symbol in bannedSymbols)
      RegExp('\\b${RegExp.escape(symbol)}\\b'),
  ];

  /// The lowest `zorphy_annotation` constraint a non-app package may declare.
  ///
  /// A capped emergency pin (`>=3.6.1 <3.7.0`, `3.6.2`) or a stale floor
  /// (`^3.7.0`) left on `master` blocks every downstream solver alignment, so
  /// the declared constraint must be a subset of `>=3.8.0`.
  static final VersionRange _minimumZorphyAnnotation = VersionRange(
    min: Version(3, 8, 0),
    includeMin: true,
  );

  static const Set<String> _skippedDirectories = <String>{
    'build',
    'coverage',
    'node_modules',
  };

  /// The repository root the scan is bounded to.
  final String root;

  /// Emits one line of output.
  final void Function(String) emit;

  /// Parses and runs `manifest-check --profile <profile>`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption('profile', allowed: profiles, help: 'Rule set to apply.')
      ..addFlag('help', abbr: 'h', negatable: false);
    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      stderr.writeln('manifest-check: ${error.message}\n\n$parser');
      return 2;
    }
    if (args['help'] as bool) {
      stdout.writeln(_usage(parser));
      return 0;
    }
    final profile = args['profile'] as String?;
    if (profile == null) {
      stderr.writeln(
        'manifest-check: --profile is required\n\n'
        '${_usage(parser)}',
      );
      return 2;
    }

    final violations = check(profile);
    if (violations.isEmpty) {
      emit('manifest-check[$profile]: OK');
      return 0;
    }
    emit('manifest-check[$profile]: ${violations.length} violation(s)');
    for (final violation in violations) {
      emit('  $violation');
    }
    return 1;
  }

  /// Applies [profile]'s rules and returns every violation found.
  List<ManifestViolation> check(String profile) {
    if (!profiles.contains(profile)) {
      throw ArgumentError.value(profile, 'profile', 'unknown profile');
    }
    final violations = <ManifestViolation>[];
    final packages = _packages(violations);

    if (profile == 'ecosystem-dart' || profile == 'ecosystem-flutter') {
      _checkBannedDependencies(packages, violations);
    }
    if (profile != 'app') {
      _checkPinnedDependencies(packages, violations);
    }
    _checkVersionLockstep(violations);
    _checkSources(packages, violations);
    return violations;
  }

  String _usage(ArgParser parser) => '''
Usage: zci manifest-check --profile <${profiles.join('|')}>

Scans every pubspec.yaml and lib/ source under the current directory with pure
YAML + text matching (no package:analyzer).

  kernel             lockstep, zorphy/.g.dart, v7 symbols, proof.v2 skew,
                     zorphy_annotation >=3.8.0, no dependency_overrides
  ecosystem-dart     kernel + banned production dependencies
  ecosystem-flutter  kernel + banned production dependencies
  app                lockstep, v7 symbols, proof.v2 skew

Every profile except app rejects a zorphy_annotation constraint that permits
versions below 3.8.0 (a stale emergency pin) and any committed non-empty
dependency_overrides: block. app is exempt from both.

${parser.usage}''';

  List<_ManifestPackage> _packages(List<ManifestViolation> violations) {
    final packages = <_ManifestPackage>[];
    for (final file in _walk(Directory(root))) {
      if (p.basename(file.path) != 'pubspec.yaml') continue;
      final relative = p.relative(file.path, from: root);
      final doc = _readYaml(file);
      if (doc == null) {
        violations.add(
          ManifestViolation(
            path: relative,
            message: 'pubspec.yaml is not readable YAML',
          ),
        );
        continue;
      }
      packages.add(
        _ManifestPackage(path: relative, directory: file.parent.path, doc: doc),
      );
    }
    return packages;
  }

  void _checkBannedDependencies(
    List<_ManifestPackage> packages,
    List<ManifestViolation> violations,
  ) {
    for (final package in packages) {
      final dependencies = package.doc['dependencies'];
      if (dependencies is! YamlMap) continue;
      for (final banned in bannedDependencies.entries) {
        if (!dependencies.containsKey(banned.key)) continue;
        violations.add(
          ManifestViolation(
            path: package.path,
            message: "production dependencies must not contain "
                "'${banned.key}' - ${banned.value}",
          ),
        );
      }
    }
  }

  /// The non-app fail-closed guards: no stale `zorphy_annotation` pin and no
  /// committed `dependency_overrides:`.
  ///
  /// Both are emergency workarounds that outlive their window (the
  /// `8.0.0-dev.34` skew pins across `zuraffa_ui`, `zuraffa_vendure`,
  /// `zuraffa_messaging`): once on `master` they silently block downstream
  /// solver alignment, so a non-app profile rejects them outright.
  ///
  /// Overrides are read from both `pubspec.yaml` and the sibling
  /// `pubspec_overrides.yaml` pub merges over it, and a map-form
  /// `zorphy_annotation` entry is checked through its `version` - both are
  /// valid pubspec shapes that would otherwise bypass these guards.
  void _checkPinnedDependencies(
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
                message: "zorphy_annotation constraint '$pinText' must allow "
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
      final overridesFile =
          File(p.join(package.directory, 'pubspec_overrides.yaml'));
      if (!overridesFile.existsSync()) continue;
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

  /// Rejects a committed non-empty `dependency_overrides:` map in [doc].
  void _checkCommittedOverrides({
    required String path,
    required YamlMap doc,
    required List<ManifestViolation> violations,
  }) {
    final overrides = doc['dependency_overrides'];
    if (overrides is YamlMap && overrides.isNotEmpty) {
      violations.add(
        ManifestViolation(
          path: path,
          message: 'remove committed dependency_overrides: before merging '
              '(an app resolving its own lockfile is exempt under '
              '--profile app)',
        ),
      );
    }
  }

  void _checkVersionLockstep(List<ManifestViolation> violations) {
    final members = WorkspaceCommand(root: root, emit: (_) {}).discover();
    if (members.isEmpty) return;

    // One read per member pubspec: the lockstep, constraint and version
    // checks below all consume these documents.
    final docs = <String, YamlMap?>{};
    final versions = <String, List<String>>{};
    for (final member in members) {
      final doc = _readYaml(File(p.join(member.directory, 'pubspec.yaml')));
      docs[member.path] = doc;
      final version = doc?['version'];
      if (version is String) {
        versions.putIfAbsent(version, () => <String>[]).add(member.name);
      }
    }

    if (versions.length > 1) {
      final expected = _expectedVersion(members, docs, versions);
      // Attribute each conflict to the member that carries it: the root
      // pubspec may be the reference version and none of the problem.
      for (final member in members) {
        final version = docs[member.path]?['version'];
        if (version is! String || version == expected) continue;
        violations.add(
          ManifestViolation(
            path: _pubspecPath(member),
            message: "workspace member '${member.name}' is at version "
                "'$version', out of lockstep with '$expected'",
          ),
        );
      }
    }

    final byName = <String, String>{};
    for (final member in members) {
      final version = docs[member.path]?['version'];
      if (version is! String) continue;
      try {
        Version.parse(version);
        byName[member.name] = version;
      } on FormatException {
        // An unparseable version is not a constraint target.
      }
    }
    for (final member in members) {
      final doc = docs[member.path];
      if (doc == null) continue;
      for (final section in <String>['dependencies', 'dev_dependencies']) {
        final dependencies = doc[section];
        if (dependencies is! YamlMap) continue;
        for (final entry in dependencies.entries) {
          final name = entry.key;
          final value = entry.value;
          final resolved = name is String ? byName[name] : null;
          if (resolved == null || value is! String) continue;
          final VersionConstraint constraint;
          try {
            constraint = VersionConstraint.parse(value);
          } on FormatException {
            violations.add(
              ManifestViolation(
                path: member.path,
                message: "unparseable constraint '$value' on internal "
                    "dependency '$name'",
              ),
            );
            continue;
          }
          if (!constraint.allows(Version.parse(resolved))) {
            violations.add(
              ManifestViolation(
                path: member.path,
                message: "internal constraint '$name: $value' excludes "
                    "$name $resolved",
              ),
            );
          }
        }
      }
    }
  }

  /// The version workspace members are expected to share.
  ///
  /// The root package's version when it declares one; otherwise the version
  /// the most members carry (ties go to the first discovered).
  String _expectedVersion(
    List<WorkspacePackage> members,
    Map<String, YamlMap?> docs,
    Map<String, List<String>> versions,
  ) {
    for (final member in members) {
      if (member.path != '.') continue;
      final version = docs[member.path]?['version'];
      if (version is String) return version;
    }
    String? expected;
    var most = 0;
    for (final entry in versions.entries) {
      if (entry.value.length > most) {
        expected = entry.key;
        most = entry.value.length;
      }
    }
    return expected!;
  }

  String _pubspecPath(WorkspacePackage member) =>
      p.relative(p.join(member.directory, 'pubspec.yaml'), from: root);

  void _checkSources(
    List<_ManifestPackage> packages,
    List<ManifestViolation> violations,
  ) {
    final partDirective = RegExp(r"""part\s+['"][^'"]*\.g\.dart['"]\s*;""");
    // Split like the banned-symbol table: the scanner must not match itself.
    final header = RegExp(
      r'source:zuraffa'
      r'_core@([^\s|]+)',
    );
    final resolved = _resolvedZuraffaCore();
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
              message: 'a @Zorphy class must not generate a part .g.dart file '
                  '(use the zorphy generator output, not part)',
            ),
          );
        }
        for (var i = 0; i < bannedSymbols.length; i++) {
          if (_bannedSymbolPatterns[i].hasMatch(content)) {
            violations.add(
              ManifestViolation(
                path: relative,
                message: "banned symbol '${bannedSymbols[i]}'",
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
                message: 'proof.v2 header names zuraffa_core@$claimed but '
                    'pubspec.lock does not resolve zuraffa_core',
              ),
            );
          } else if (!_sameVersion(claimed, resolved)) {
            violations.add(
              ManifestViolation(
                path: relative,
                message: 'proof.v2 header names zuraffa_core@$claimed but '
                    'pubspec.lock resolves zuraffa_core $resolved',
              ),
            );
          }
        }
      }
    }
  }

  String? _resolvedZuraffaCore() {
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

  static bool _sameVersion(String a, String b) {
    try {
      return Version.parse(a) == Version.parse(b);
    } on FormatException {
      return a == b;
    }
  }

  static Iterable<File> _dartFiles(String directory) sync* {
    final lib = Directory(p.join(directory, 'lib'));
    if (!lib.existsSync()) return;
    for (final file in _walk(lib)) {
      if (file.path.endsWith('.dart')) yield file;
    }
  }

  /// Every file under [directory], skipping build output and VCS metadata.
  static Iterable<File> _walk(Directory directory) sync* {
    final List<FileSystemEntity> entries;
    try {
      entries = directory.listSync(followLinks: false);
    } on FileSystemException {
      return;
    }
    for (final entity in entries) {
      final name = p.basename(entity.path);
      if (entity is Directory) {
        if (name.startsWith('.') || _skippedDirectories.contains(name)) {
          continue;
        }
        yield* _walk(entity);
      } else if (entity is File && !name.startsWith('.')) {
        yield entity;
      }
    }
  }

  static YamlMap? _readYaml(File file) {
    try {
      final doc = loadYaml(file.readAsStringSync());
      return doc is YamlMap ? doc : null;
    } on YamlException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// A source file's text, or null when it cannot be read as UTF-8 text.
  ///
  /// One unreadable file - or a generated/minified `.dart` asset that is not
  /// valid UTF-8 - must not abort the whole scan with a stack trace.
  static String? _readSource(File file) {
    try {
      return file.readAsStringSync();
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// A pubspec found by the scan, with the directory it rules over.
class _ManifestPackage {
  _ManifestPackage({
    required this.path,
    required this.directory,
    required this.doc,
  });

  final String path;
  final String directory;
  final YamlMap doc;
}
