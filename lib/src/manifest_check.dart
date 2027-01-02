/// The `zci manifest-check` subcommand: a pure YAML + file-content scanner.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

import 'workspace_command.dart';
import 'coverage/exemptions.dart';

part 'manifest/federated.dart';
part 'manifest/lockstep.dart';
part 'manifest/pubspec_rules.dart';
part 'manifest/registry.dart';
part 'manifest/scan.dart';
part 'manifest/sources.dart';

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
/// * `federated-plugin` - the above plus the federated contract: every
///   `flutter.plugin.platforms` endorsement names a real package and every
///   platform package is endorsed, the app-facing package, its
///   `*_platform_interface` and its OS implementations share one version, the
///   platform interface stays `zuraffa_core`-only (no Flutter widgets), and
///   both barrels carry an `api.txt` golden and the shared
///   `ZfaPlatformConformanceSuite`.
/// * `app` - an application may depend on `zuraffa` itself, and may pin or
///   override dependencies while it resolves its own lockfile, so the
///   source-level guards and the lockstep/header checks apply, and the
///   registry law still runs: app is exempt from the blanket
///   `dependency_overrides` ban and the `zorphy_annotation` floor, not from
///   the single-registry rules. A v8 app is held to its own strict set: the
///   legacy v7 dependencies (`go_router`, `get_it`, `provider`,
///   `hive_ce_generator`, `json_serializable`, `zuraffa_inappwebview`) and
///   private `src/` imports of `zuraffa` / `zuraffa_core` are rejected.
class ManifestCheck {
  ManifestCheck({
    required this.root,
    http.Client? client,
    void Function(String)? emit,
    this.liveProbeTimeout = const Duration(seconds: 10),
  }) : client = client ?? http.Client(),
       _ownsClient = client == null,
       emit = emit ?? stdout.writeln;

  /// The profiles a check may run under.
  static const List<String> profiles = <String>[
    'kernel',
    'ecosystem-dart',
    'ecosystem-flutter',
    'federated-plugin',
    'app',
  ];

  /// The public registry every fleet package resolves from by default.
  static const String pubDevHost = 'https://pub.dev';

  /// The fleet's private registry, for proprietary packages only.
  static const String pubZuzuDevHost = 'https://pub.zuzu.dev';

  /// Named public packages outside the [isPubDevExclusive] prefix families.
  ///
  /// Empty since the registry ruling (issue #25): the private proprietary
  /// `dws_contract`, `dart_web_scraper` and `dws_testing` packages are hosted
  /// on pub.zuzu.dev, never pub.dev-only. The set stays as the extension point
  /// for a future named public package.
  static const Set<String> pubDevExclusiveNames = <String>{};

  /// Private packages explicitly allowed to publish to pub.zuzu.dev as well.
  ///
  /// They are dual-hosted by ruling (issue #25): publishing to the private
  /// registry is sanctioned, and they are private proprietary packages (not
  /// pub.dev-only), but they must still consume `zorphy*`/`zuraffa*` from
  /// pub.dev exclusively.
  static const Set<String> dualHostAllowedNames = <String>{
    'dart_web_scraper',
    'dws_contract',
    'dws_testing',
    'zuraffa_browser_core',
    'zuraffa_browser_agent',
    'dart_curl',
    'dart_curl_flutter',
  };

  /// Whether [name] may publish to both registries by explicit ruling.
  static bool isDualHostAllowed(String name) =>
      dualHostAllowedNames.contains(name);

  /// Whether [name] belongs to a family that may only ever live on pub.dev.
  ///
  /// `zorphy*` and `zuraffa*` are the open-source Zuraffa families; the named
  /// set covers any remaining public package. A package in this family that
  /// declares `publish_to: https://pub.zuzu.dev`, or whose dependency is
  /// hosted there, is the split-brain the registry law rejects - except for
  /// the [dualHostAllowedNames] the ruling exempts from the publish side.
  static bool isPubDevExclusive(String name) =>
      name.startsWith('zorphy') ||
      name.startsWith('zuraffa') ||
      pubDevExclusiveNames.contains(name);

  /// Production dependencies no ecosystem package may carry.
  static const Map<String, String> bannedDependencies = <String, String>{
    'zuraffa': "use 'zuraffa_core' instead of 'zuraffa'",
    'get_it': 'get_it is banned; wire dependencies via compile-time AppCompositionFactory and ZfaModule',
    'provider': "provider is banned; use zuraffa_core's state",
    'flutter_test': 'flutter_test belongs in dev_dependencies, not production',
  };

  /// A source file carrying this marker is skipped by the source scan.
  ///
  /// The scanner's own tests and fixtures must hold banned symbols and proof
  /// headers as data; the marker keeps that data readable instead of splitting
  /// every literal that would otherwise match itself.
  static const String ignoreMarker = '// zci-manifest-check: ignore-file';

  /// Legacy v7 dependencies a v8 app may not carry, in either dependency
  /// section: the codegen entries are dev dependencies, and a generator that
  /// emits the v7 shapes is the same regression as importing them.
  static const Map<String, String> appBannedDependencies = <String, String>{
    'go_router':
        'go_router is the v7 router; use the generated Zuraffa navigation',
    'get_it': 'get_it is banned; wire dependencies via compile-time AppCompositionFactory and ZfaModule',
    'provider': "provider is banned; use zuraffa_core's state",
    'hive_ce_generator':
        'hive_ce_generator is banned; zorphy owns the persistence types',
    'json_serializable':
        'json_serializable is banned; zorphy owns the JSON codecs',
    'zuraffa_inappwebview':
        'zuraffa_inappwebview is banned; use the platform browser port',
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
      stderr.writeln('manifest-check: ${error.message}\n\n${parser.usage}');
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
      final snapshot = _registry(root, registryPath);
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
    final packages = _packages(root, violations);
    if (args['live'] as bool) {
      final probe = await _probeZuzuRegistry(
        client,
        liveProbeTimeout,
        packages,
      );
      pubZuzuDevPackages.addAll(probe.hosted);
      // Fail closed: a package whose pub.zuzu.dev probe errored (timeout,
      // non-200/404) is not "absent" — it is unknown, and the registry laws
      // must not silently skip it.
      for (final name in probe.unreachable) {
        violations.add(
          ManifestViolation(
            path: 'pubspec.yaml',
            message:
                'registry probe unreachable for $name on '
                '${ManifestCheck.pubZuzuDevHost}',
          ),
        );
      }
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
    final packages = _packages(root, violations);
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
    if (profile == 'ecosystem-dart' ||
        profile == 'ecosystem-flutter' ||
        profile == 'federated-plugin') {
      _checkBannedDependencies(packages, violations);
    }
    if (profile == 'app') {
      _checkAppLegacyDependencies(packages, violations);
      _checkPrivateSrcImports(root, packages, violations);
    }
    if (profile == 'federated-plugin') {
      _checkFederatedPlugin(root, packages, violations);
    }
    if (profile != 'app') {
      _checkPinnedDependencies(root, packages, violations);
    }
    _checkVersionLockstep(root, violations);
    _checkRegistryLaw(root, packages, violations, pubZuzuDevPackages);
    _checkSources(root, packages, violations);
    return violations;
  }

  String _usage(ArgParser parser) =>
      '''
Usage: zci manifest-check --profile <${profiles.join('|')}>

Scans every pubspec.yaml and lib/ source under the current directory with pure
YAML + text matching (no package:analyzer).

  kernel             lockstep, zorphy/.g.dart, v7 symbols, proof.v2 skew,
                     zorphy_annotation >=3.8.0, no dependency_overrides
  ecosystem-dart     kernel + banned production dependencies
  ecosystem-flutter  kernel + banned production dependencies
  federated-plugin   ecosystem-dart + endorsements, family lockstep, a
                     zuraffa_core-only platform interface, api.txt goldens
                     and the ZfaPlatformConformanceSuite
  app                lockstep, v7 symbols, proof.v2 skew, legacy v7
                     dependencies and private zuraffa*/src imports

Every profile except app rejects a zorphy_annotation constraint that permits
versions below 3.8.0 (a stale emergency pin) and any committed non-empty
dependency_overrides: block. app is exempt from both.

A pubspec_overrides.yaml that git does not track (untracked or git-ignored) is
a machine-local resolution aid and is skipped; a committed or staged one is
held to every rule above.

Registry law (every profile) - one package, one registry:
  dual-host-drift              a package that exists on pub.zuzu.dev must
                               declare publish_to: https://pub.zuzu.dev, and
                               a pub.dev-only package (zorphy*, zuraffa*)
                               must never target pub.zuzu.dev
  zuzu-override-of-pubdev-package
                               no dependency_overrides entry, and no
                               hosted: https://pub.zuzu.dev dependency, may
                               target a pub.dev-only package
  reverse-registry-leakage     a pub.dev package must not depend on a
                               package hosted on pub.zuzu.dev

The dual-host ruling exempts dart_web_scraper, dws_contract, dws_testing,
zuraffa_browser_core, zuraffa_browser_agent, dart_curl and dart_curl_flutter from the publish side:
they may declare publish_to: https://pub.zuzu.dev, but must still consume
zorphy*/zuraffa* from pub.dev.

--registry <file> supplies the offline pub.zuzu.dev catalogue (a YAML list of
package names, or a map with that list under pub_zuzu_dev: or packages:).
--live probes https://pub.zuzu.dev/api/packages/<name> for every scanned
package name instead.

${parser.usage}''';
}
