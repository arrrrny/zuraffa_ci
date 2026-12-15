/// The `zci manifest-check` subcommand: a pure YAML + file-content scanner.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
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
///   override dependencies while it resolves its own lockfile, so the
///   source-level guards and the lockstep/header checks apply, and the
///   registry law still runs: app is exempt from the blanket
///   `dependency_overrides` ban and the `zorphy_annotation` floor, not from
///   the single-registry rules.
class ManifestCheck {
  ManifestCheck({
    required this.root,
    http.Client? client,
    void Function(String)? emit,
    this.liveProbeTimeout = const Duration(seconds: 10),
  })  : client = client ?? http.Client(),
        _ownsClient = client == null,
        emit = emit ?? stdout.writeln;

  /// The profiles a check may run under.
  static const List<String> profiles = <String>[
    'kernel',
    'ecosystem-dart',
    'ecosystem-flutter',
    'app',
  ];

  /// The public registry every fleet package resolves from by default.
  static const String pubDevHost = 'https://pub.dev';

  /// The fleet's private registry, for proprietary packages only.
  static const String pubZuzuDevHost = 'https://pub.zuzu.dev';

  /// Named public packages outside the [isPubDevExclusive] prefix families.
  static const Set<String> pubDevExclusiveNames = <String>{
    'dws_contract',
    'dart_web_scraper',
    'dws_testing',
  };

  /// Private packages explicitly allowed to publish to pub.zuzu.dev as well.
  ///
  /// They are dual-hosted by ruling (issue #25): publishing to the private
  /// registry is sanctioned, but they must still consume `zorphy*`/`zuraffa*`
  /// from pub.dev exclusively, so [isPubDevExclusive] still governs their
  /// dependencies.
  static const Set<String> dualHostAllowedNames = <String>{
    'dart_web_scraper',
    'dws_contract',
    'dws_testing',
    'zuraffa_browser_core',
    'dart_curl',
    'dart_curl_flutter',
  };

  /// Whether [name] may publish to both registries by explicit ruling.
  static bool isDualHostAllowed(String name) =>
      dualHostAllowedNames.contains(name);

  /// Whether [name] belongs to a family that may only ever live on pub.dev.
  ///
  /// `zorphy*` and `zuraffa*` are the open-source Zuraffa families; the named
  /// set covers the remaining public packages. A package in this family that
  /// declares `publish_to: https://pub.zuzu.dev`, or whose dependency is
  /// hosted there, is the split-brain the registry law rejects - except for
  /// the [dualHostAllowedNames] the ruling exempts from the publish side.
  static bool isPubDevExclusive(String name) =>
      name.startsWith('zorphy') ||
      name.startsWith('zuraffa') ||
      pubDevExclusiveNames.contains(name);

  /// The dependency sections a manifest may carry entries in.
  static const List<String> _dependencySections = <String>[
    'dependencies',
    'dev_dependencies',
    'dependency_overrides',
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

  /// The HTTP client the optional live registry probe uses; tests mock it.
  final http.Client client;

  /// Whether [client] was created here, and so is closed by [close].
  final bool _ownsClient;

  /// How long one live registry probe may take before it counts as absent.
  final Duration liveProbeTimeout;

  /// Closes [client] when this check created it.
  ///
  /// An injected client is owned by the caller, which decides its lifetime,
  /// so it is left open.
  void close() {
    if (_ownsClient) client.close();
  }

  /// Emits one line of output.
  final void Function(String) emit;

  /// Parses and runs `manifest-check --profile <profile>`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption('profile', allowed: profiles, help: 'Rule set to apply.')
      ..addOption(
        'registry',
        help: 'Offline pub.zuzu.dev package-name snapshot (YAML list).',
      )
      ..addFlag(
        'live',
        negatable: false,
        help: 'Probe pub.zuzu.dev for every scanned package name.',
      )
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

    final pubZuzuDevPackages = <String>{};
    final registryPath = args['registry'] as String?;
    if (registryPath != null) {
      final snapshot = _registry(registryPath);
      if (snapshot == null) {
        stderr.writeln(
          'manifest-check: --registry "$registryPath" is not a YAML list of '
          'package names\n\n${_usage(parser)}',
        );
        return 2;
      }
      pubZuzuDevPackages.addAll(snapshot);
    }
    // One walk serves both the live probe and the rule set.
    final violations = <ManifestViolation>[];
    final packages = _packages(violations);
    if (args['live'] as bool) {
      pubZuzuDevPackages.addAll(await _probeZuzuRegistry(packages));
    }
    violations.addAll(_applyRules(profile, packages, pubZuzuDevPackages));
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
  ///
  /// [pubZuzuDevPackages] is the known pub.zuzu.dev catalogue (an offline
  /// snapshot and/or live probe results); a package that declares
  /// `publish_to: https://pub.zuzu.dev` inside the scanned tree joins it.
  List<ManifestViolation> check(
    String profile, {
    Set<String> pubZuzuDevPackages = const <String>{},
  }) {
    if (!profiles.contains(profile)) {
      throw ArgumentError.value(profile, 'profile', 'unknown profile');
    }
    final violations = <ManifestViolation>[];
    final packages = _packages(violations);
    violations.addAll(_applyRules(profile, packages, pubZuzuDevPackages));
    return violations;
  }

  /// Applies [profile]'s rules to the already-walked [packages].
  List<ManifestViolation> _applyRules(
    String profile,
    List<_ManifestPackage> packages,
    Set<String> pubZuzuDevPackages,
  ) {
    final violations = <ManifestViolation>[];
    if (profile == 'ecosystem-dart' || profile == 'ecosystem-flutter') {
      _checkBannedDependencies(packages, violations);
    }
    if (profile != 'app') {
      _checkPinnedDependencies(packages, violations);
    }
    _checkVersionLockstep(violations);
    _checkRegistryLaw(packages, violations, pubZuzuDevPackages);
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

Registry law (every profile) - one package, one registry:
  dual-host-drift              a package that exists on pub.zuzu.dev must
                               declare publish_to: https://pub.zuzu.dev, and
                               a pub.dev-only package (zorphy*, zuraffa*,
                               dws_contract, dart_web_scraper, dws_testing)
                               must never target pub.zuzu.dev
  zuzu-override-of-pubdev-package
                               no dependency_overrides entry, and no
                               hosted: https://pub.zuzu.dev dependency, may
                               target a pub.dev-only package
  reverse-registry-leakage     a pub.dev package must not depend on a
                               package hosted on pub.zuzu.dev

The dual-host ruling exempts dart_web_scraper, dws_contract, dws_testing,
zuraffa_browser_core, dart_curl and dart_curl_flutter from the publish side:
they may declare publish_to: https://pub.zuzu.dev, but must still consume
zorphy*/zuraffa* from pub.dev.

--registry <file> supplies the offline pub.zuzu.dev catalogue (a YAML list of
package names, or a map with that list under pub_zuzu_dev: or packages:).
--live probes https://pub.zuzu.dev/api/packages/<name> for every scanned
package name instead.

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
  ///
  /// An app is exempt from this blanket ban only: the registry law still
  /// scans its overrides for pub.dev-only targets, which is also why a block
  /// naming nothing but those targets is left to the registry rule instead of
  /// being reported twice.
  void _checkCommittedOverrides({
    required String path,
    required YamlMap doc,
    required List<ManifestViolation> violations,
  }) {
    final overrides = doc['dependency_overrides'];
    if (overrides is! YamlMap || overrides.isEmpty) return;
    final allPubDevOnly =
        overrides.keys.every((key) => key is String && isPubDevExclusive(key));
    if (allPubDevOnly) return;
    violations.add(
      ManifestViolation(
        path: path,
        message: 'remove committed dependency_overrides: before merging '
            '(an app resolving its own lockfile is exempt under '
            '--profile app)',
      ),
    );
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

  /// The strict single-registry law: one package name, one publishing host.
  ///
  /// A package is known to live on pub.zuzu.dev when the offline snapshot or
  /// the live probe lists it, or when a pubspec in this tree declares
  /// `publish_to: https://pub.zuzu.dev` for it.
  void _checkRegistryLaw(
    List<_ManifestPackage> packages,
    List<ManifestViolation> violations,
    Set<String> pubZuzuDevPackages,
  ) {
    final zuzuHosted = <String>{
      for (final name in pubZuzuDevPackages)
        if (!isDualHostAllowed(name)) name,
    };
    for (final package in packages) {
      final name = package.name;
      if (name != null &&
          _publishHost(package.doc) == pubZuzuDevHost &&
          !isDualHostAllowed(name)) {
        zuzuHosted.add(name);
      }
    }

    for (final package in packages) {
      final name = package.name;
      if (name == null) continue;
      final publishHost = _publishHost(package.doc);
      final publishesToZuzu = publishHost == pubZuzuDevHost;
      if (isPubDevExclusive(name) &&
          publishesToZuzu &&
          !isDualHostAllowed(name)) {
        violations.add(
          ManifestViolation(
            path: package.path,
            message: "registry rule 'dual-host-drift': pub.dev-only package "
                "'$name' must not declare publish_to: $pubZuzuDevHost",
          ),
        );
      } else if (!publishesToZuzu && zuzuHosted.contains(name)) {
        // A pub.dev-only name on the catalogue is the drift itself; asking it
        // to declare publish_to would contradict the rule above.
        final pubDevOnly = isPubDevExclusive(name) && !isDualHostAllowed(name);
        violations.add(
          ManifestViolation(
            path: package.path,
            message: pubDevOnly
                ? "registry rule 'dual-host-drift': pub.dev-only package "
                    "'$name' must not exist on $pubZuzuDevHost"
                : "registry rule 'dual-host-drift': package '$name' exists "
                    'on pub.zuzu.dev but this pubspec does not declare '
                    'publish_to: $pubZuzuDevHost',
          ),
        );
      }

      final isPubDevPackage = publishHost == null || publishHost == pubDevHost;
      for (final document in _documents(package)) {
        for (final section in _dependencySections) {
          final entries = document.doc[section];
          if (entries is! YamlMap) continue;
          for (final entry in entries.entries) {
            final dependency = entry.key;
            if (dependency is! String) continue;
            if (isPubDevExclusive(dependency)) {
              if (section == 'dependency_overrides') {
                violations.add(
                  ManifestViolation(
                    path: document.path,
                    message: "registry rule "
                        "'zuzu-override-of-pubdev-package': "
                        "dependency_overrides must not target pub.dev-only "
                        "package '$dependency'",
                  ),
                );
              } else if (_hostedUrl(entry.value) == pubZuzuDevHost) {
                violations.add(
                  ManifestViolation(
                    path: document.path,
                    message: "registry rule "
                        "'zuzu-override-of-pubdev-package': pub.dev-only "
                        "package '$dependency' is hosted on $pubZuzuDevHost",
                  ),
                );
              }
            }
            if (isPubDevPackage &&
                zuzuHosted.contains(dependency) &&
                _resolvesThroughRegistry(entry.value)) {
              violations.add(
                ManifestViolation(
                  path: document.path,
                  message: "registry rule 'reverse-registry-leakage': pub.dev "
                      "package '$name' depends on '$dependency', which is "
                      'hosted on $pubZuzuDevHost',
                ),
              );
            }
          }
        }
      }
    }
  }

  /// The package's own pubspec plus the sibling `pubspec_overrides.yaml` pub
  /// merges over it, each with the path it is reported under.
  Iterable<_ManifestDocument> _documents(_ManifestPackage package) sync* {
    yield _ManifestDocument(package.path, package.doc);
    final overrides = File(p.join(package.directory, 'pubspec_overrides.yaml'));
    if (!overrides.existsSync()) return;
    final doc = _readYaml(overrides);
    if (doc == null) return;
    yield _ManifestDocument(p.relative(overrides.path, from: root), doc);
  }

  /// Reads the offline pub.zuzu.dev snapshot at [path].
  ///
  /// Accepts a YAML list of package names, or a map carrying that list under
  /// `pub_zuzu_dev:` (preferred) or `packages:`. Returns null when the file is
  /// missing, unreadable, or not that shape - the caller turns it into a
  /// usage error rather than silently checking against nothing.
  Set<String>? _registry(String path) {
    final file = File(p.isAbsolute(path) ? path : p.join(root, path));
    final doc = _readYamlValue(file);
    final entries =
        doc is YamlMap ? (doc['pub_zuzu_dev'] ?? doc['packages']) : doc;
    if (entries is! YamlList) return null;
    final names = <String>{};
    for (final entry in entries) {
      if (entry is! String) return null;
      names.add(entry);
    }
    return names;
  }

  /// Every scanned package name that pub.zuzu.dev answers for, the live
  /// counterpart of `--registry`.
  ///
  /// Probes run concurrently, so the whole walk costs at most one
  /// [liveProbeTimeout] instead of one per package, and each name is probed
  /// once however many pubspecs carry it.
  Future<Set<String>> _probeZuzuRegistry(
    List<_ManifestPackage> packages,
  ) async {
    final names = <String>{};
    final candidates = <String>{
      for (final package in packages)
        if (package.name != null) package.name!,
    };
    await Future.wait(<Future<void>>[
      for (final name in candidates)
        _isOnZuzuDev(name).then((hosted) {
          if (hosted) names.add(name);
        }),
    ]);
    return names;
  }

  /// Whether pub.zuzu.dev serves [name]; a timeout or network error is a no.
  Future<bool> _isOnZuzuDev(String name) async {
    try {
      final response = await client
          .get(Uri.parse('$pubZuzuDevHost/api/packages/$name'))
          .timeout(liveProbeTimeout);
      return response.statusCode == 200;
    } on Exception {
      return false;
    }
  }

  /// Whether a dependency entry resolves through a package registry.
  ///
  /// A String constraint does; a map does when it carries `hosted` or
  /// `version`. A `path`, `git` or `sdk` entry never reaches a registry, so it
  /// is not a registry dependency even when it also names a version.
  static bool _resolvesThroughRegistry(Object? entry) {
    if (entry is String) return true;
    if (entry is! YamlMap) return false;
    if (entry.containsKey('path') ||
        entry.containsKey('git') ||
        entry.containsKey('sdk')) {
      return false;
    }
    return entry.containsKey('hosted') || entry.containsKey('version');
  }

  /// The `hosted:` URL of a dependency entry, in the string form
  /// (`hosted: https://…`) or the map form (`hosted: {name: …, url: …}`).
  static String? _hostedUrl(Object? entry) {
    if (entry is! YamlMap) return null;
    final hosted = entry['hosted'];
    if (hosted is String) return _normalizeHost(hosted);
    if (hosted is YamlMap && hosted['url'] is String) {
      return _normalizeHost(hosted['url'] as String);
    }
    return null;
  }

  /// The `publish_to:` host of [doc], with trailing slashes removed.
  static String? _publishHost(YamlMap doc) {
    final value = doc['publish_to'];
    return value is String ? _normalizeHost(value) : null;
  }

  static String _normalizeHost(String host) =>
      host.replaceFirst(RegExp(r'/+$'), '');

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
    for (final package in packages) {
      // One walk and one read per file feeds both source scanners.
      for (final file in _dartFiles(package.directory)) {
        final content = _readSource(file);
        if (content == null) continue;
        // The nearest lock decides: a nested package with its own lock must
        // not be graded against the monorepo root's resolution.
        final resolved = _resolvedZuraffaCore(file.parent.path);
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

  String? _resolvedZuraffaCore(String directory) {
    var current = p.normalize(directory);
    final rootPath = p.normalize(root);
    while (true) {
      final lock = File(p.join(current, 'pubspec.lock'));
      if (lock.existsSync()) {
        return _lockVersions.putIfAbsent(
            lock.path, () => _zuraffaCoreVersion(lock));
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

  /// zuraffa_core's resolved version in [lock], or null when the lock does not
  /// carry it.
  String? _zuraffaCoreVersion(File lock) {
    final doc = _readYaml(lock);
    final packages = doc?['packages'];
    if (packages is! YamlMap) return null;
    final core = packages['zuraffa_core'];
    if (core is! YamlMap) return null;
    final version = core['version'];
    return version is String ? version : null;
  }

  /// One read per lock file, keyed by its path: a package tree may hold many
  /// nested packages sharing the workspace root's lock.
  final Map<String, String?> _lockVersions = <String, String?>{};

  static bool _sameVersion(String a, String b) {
    try {
      return Version.parse(a) == Version.parse(b);
    } on FormatException {
      return a == b;
    }
  }

  static Iterable<File> _dartFiles(String directory) sync* {
    // bin/ and test/ are hand-written sources too: a banned symbol or a
    // proof header there is the same violation as one in lib/.
    for (final tree in const <String>['lib', 'bin', 'test']) {
      final sourceTree = Directory(p.join(directory, tree));
      if (!sourceTree.existsSync()) continue;
      for (final file in _walk(sourceTree)) {
        if (file.path.endsWith('.dart')) yield file;
      }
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
    final doc = _readYamlValue(file);
    return doc is YamlMap ? doc : null;
  }

  /// A YAML document (list or map), or null when [file] cannot be read as one.
  static Object? _readYamlValue(File file) {
    try {
      return loadYaml(file.readAsStringSync());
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

  /// The package name, or null when the pubspec does not declare one.
  String? get name {
    final value = doc['name'];
    return value is String ? value : null;
  }
}

/// One manifest document and the path it is reported under.
class _ManifestDocument {
  _ManifestDocument(this.path, this.doc);

  final String path;
  final YamlMap doc;
}
