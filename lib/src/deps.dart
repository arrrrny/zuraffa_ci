/// The `zci deps` subcommand: the fleet's follow-latest dependency gate.
///
/// The zuraffa fleet is on a rapid dev-prerelease train (`8.0.0-dev.N`, one
/// or two releases a day). A caret over a prerelease admits every later
/// `dev.N`, so a consumer's declared `zuraffa_core: ^8.0.0-dev.51` resolves
/// to whatever kernel published last on a fresh checkout. `check` turns
/// "references the latest" into a verified invariant; `latest` moves the
/// carets there, idempotently, for the scheduled sweep.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

/// A fleet dependency that differs from the registry's latest.
typedef DepsFinding = ({String package, String current, String latest});

/// One `zuraffa*` pubspec dependency as it is declared.
class FleetDependency {
  const FleetDependency({
    required this.package,
    required this.section,
    required this.declared,
    required this.lineIndex,
  });

  /// The pubspec key, e.g. `zuraffa_core`.
  final String package;

  /// `dependencies` or `dev_dependencies`.
  final String section;

  /// The version the constraint names, without the caret, e.g. `8.0.0-dev.72`.
  final String declared;

  /// The zero-based line the dependency is declared on.
  final int lineIndex;
}

final RegExp _fleetLine = RegExp(r'^  (zuraffa(?:_[a-z0-9_]+)?): (.+)$');
final RegExp _fleetBlockKey = RegExp(r'^  (zuraffa(?:_[a-z0-9_]+)?):\s*$');
final RegExp _caret = RegExp(r'^\^(\S+)$');

/// True when [name] is a fleet package: `zuraffa` itself and every
/// `zuraffa_*` key follow the mono-version train.
bool isFleetPackage(String name) =>
    name == 'zuraffa' || name.startsWith('zuraffa_');

/// Reads every fleet dependency out of [pubspec] without touching anything
/// else: comments, key order and non-fleet entries are left exactly as they
/// are, because `latest` rewrites the file in place.
List<FleetDependency> parseFleetDependencies(String pubspec) {
  final lines = pubspec.split('\n');
  final found = <FleetDependency>[];
  var section = '';
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('dependencies:')) {
      section = 'dependencies';
      continue;
    }
    if (line.startsWith('dev_dependencies:')) {
      section = 'dev_dependencies';
      continue;
    }
    if (line.startsWith('dependency_overrides:')) section = '';
    if (!line.startsWith(' ')) {
      if (!line.startsWith('dependencies:') &&
          !line.startsWith('dev_dependencies:')) {
        section = '';
      }
      continue;
    }
    if (section.isEmpty) continue;
    final match = _fleetLine.firstMatch(line);
    if (match == null) continue;
    final declared = match.group(2)!.trim();
    final caret = _caret.firstMatch(declared);
    if (caret == null) continue;
    found.add(
      FleetDependency(
        package: match.group(1)!,
        section: section,
        declared: caret.group(1)!,
        lineIndex: i,
      ),
    );
  }
  return found;
}

/// The fleet dependencies declared as anything other than a plain caret — an
/// exact pin (`8.0.0-dev.72`), a range, a path or a git block. `deps latest`
/// reports each one and exits `1` instead of silently leaving it behind: a
/// hand pin is a deliberate decision the sweep must not override.
List<FleetDependency> handPinnedFleetEntries(String pubspec) {
  final found = <FleetDependency>[];
  var section = '';
  final lines = pubspec.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (!line.startsWith(' ')) {
      final key = line.trim().split(':').first;
      section = (key == 'dependencies' || key == 'dev_dependencies') ? key : '';
      continue;
    }
    if (section.isEmpty) continue;
    final blockKey = _fleetBlockKey.firstMatch(line);
    if (blockKey != null) {
      // A fleet key with a nested block (path:/git:) is a hand pin: report it
      // with its block so `deps latest` never silently leaves it behind.
      final indent = line.length - line.trimLeft().length;
      final block = <String>[];
      for (var j = i + 1; j < lines.length; j++) {
        final next = lines[j];
        if (next.trim().isEmpty) break;
        final nextIndent = next.length - next.trimLeft().length;
        if (nextIndent <= indent) break; // a sibling key ends the block
        block.add(next.trim());
      }
      found.add(
        FleetDependency(
          package: blockKey.group(1)!,
          section: section,
          declared: block.join(', '),
          lineIndex: i,
        ),
      );
      continue;
    }
    final match = _fleetLine.firstMatch(line);
    if (match == null) continue;
    final declared = match.group(2)!.trim();
    if (_caret.hasMatch(declared)) continue;
    found.add(
      FleetDependency(
        package: match.group(1)!,
        section: section,
        declared: declared,
        lineIndex: i,
      ),
    );
  }
  return found;
}

/// The default registry, as `zci train` resolves it: `PUB_HOSTED_URL` when
/// set, pub.dev otherwise.
String defaultRegistry(Map<String, String> environment) {
  final hosted = environment['PUB_HOSTED_URL'];
  if (hosted == null || hosted.trim().isEmpty) return 'https://pub.dev';
  return hosted.trim().replaceAll(RegExp(r'/+$'), '');
}

/// What the registry said about one package: either its latest version, or
/// the reason the listing could not be read.
typedef RegistryListing = ({String? latest, String? error});

/// Reads the registry's latest published version of [package].
Future<RegistryListing> fetchLatestVersion(
  http.Client client,
  String registry,
  String package,
) async {
  try {
    final response = await client.get(
      Uri.parse('$registry/api/packages/$package'),
    );
    if (response.statusCode != 200) {
      return (
        latest: null,
        error: response.statusCode == 404
            ? '$package is not on the registry'
            : 'registry returned ${response.statusCode}',
      );
    }
    final document = jsonDecode(response.body);
    if (document is! Map<String, Object?>) {
      return (latest: null, error: 'registry listing is not an object');
    }
    final latest = document['latest'];
    if (latest is! Map<String, Object?>) {
      return (latest: null, error: 'registry listing has no latest.version');
    }
    final version = latest['version'];
    if (version is! String) {
      return (latest: null, error: 'registry listing has no latest.version');
    }
    return (latest: version, error: null);
  } on FormatException {
    return (latest: null, error: 'registry listing is not JSON');
  } on IOException {
    return (latest: null, error: 'registry unreachable');
  } on http.ClientException {
    return (latest: null, error: 'registry unreachable');
  } on TimeoutException {
    return (latest: null, error: 'registry unreachable');
  }
}

/// Parses [text] as a pub version, or `null` when it is not one.
Version? tryVersion(String text) {
  try {
    return Version.parse(text);
  } on FormatException {
    return null;
  }
}

/// The version a fleet dependency on a dev line should follow.
///
/// The registry's [latest] is followed only when it is a prerelease on the
/// same `[major, minor, patch]` core as the declared [constraint]; a stable
/// or another prerelease line is never adopted by a dev-line caret (the
/// mono-version train moves `dev.N`, it does not jump lines). A stable
/// declared constraint follows a stable latest only. `null` when the registry
/// latest is not a version at all.
String? latestOnLine({required String latest, required String constraint}) {
  final latestVersion = tryVersion(latest);
  final declared = tryVersion(constraint);
  if (latestVersion == null) return null;
  if (declared == null) return latest;
  final sameCore =
      latestVersion.major == declared.major &&
      latestVersion.minor == declared.minor &&
      latestVersion.patch == declared.patch;
  if (!sameCore) return declared.toString();
  if (declared.isPreRelease != latestVersion.isPreRelease) {
    return declared.toString();
  }
  return latest;
}

/// Rewrites every stale fleet caret in [pubspec] to its target version,
/// preserving every other byte of the file. [updates] maps package name to
/// the version string; only lines `parseFleetDependencies` found are touched.
String rewriteFleetCarets(String pubspec, Map<String, String> updates) {
  final lines = pubspec.split('\n');
  for (final dependency in parseFleetDependencies(pubspec)) {
    final target = updates[dependency.package];
    if (target == null) continue;
    final current = lines[dependency.lineIndex];
    lines[dependency.lineIndex] = current.replaceFirst(
      '^${dependency.declared}',
      '^$target',
    );
  }
  return lines.join('\n');
}

/// The help text for `zci deps --help`, pinned by the help-text test.
const String depsHelp = r'''Usage: zci deps <check|latest> [options]

Reads the repository's pubspec.yaml, finds every zuraffa / zuraffa_* dependency
in `dependencies` and `dev_dependencies`, and holds each declared caret against
the latest version on the registry.

    --registry=<url>            Registry to query for the latest versions
                                (https://pub.zuzu.dev included).
                                (defaults to "https://pub.dev" or PUB_HOSTED_URL)
    --package, -p=<name>       Only look at this package (repeatable).
    --dry-run                  Print what would change, write nothing.
    --json                     Emit a machine-readable document.
-h, --help                     Show this help.''';

/// The `zci deps` subcommand.
class Deps {
  Deps({
    required this.root,
    http.Client? client,
    void Function(String)? emit,
    void Function(String)? emitError,
    Map<String, String>? environment,
    this.registry,
  }) : client = client ?? http.Client(),
       _ownsClient = client == null,
       environment = environment ?? Platform.environment,
       emit = emit ?? stdout.writeln,
       emitError = emitError ?? stderr.writeln;

  /// The repository root the pubspec is read from.
  final String root;

  /// The HTTP client the registry queries use; tests substitute a mock.
  final http.Client client;

  final bool _ownsClient;

  /// The environment `PUB_HOSTED_URL` is read from.
  final Map<String, String> environment;

  /// The registry the listing is read from when `--registry` is absent.
  final String? registry;

  /// How the verdict is reported; tests capture the lines.
  final void Function(String) emit;

  /// How usage errors and per-package drift lines are reported.
  final void Function(String) emitError;

  void close() {
    if (_ownsClient) client.close();
  }

  String _resolveRegistry(String? flag) {
    final chosen = flag ?? registry ?? defaultRegistry(environment);
    final uri = Uri.tryParse(chosen);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      throw const FormatException('--registry needs an http(s) URL');
    }
    return chosen.replaceAll(RegExp(r'/+$'), '');
  }

  /// The pubspec at [root], or `null` (with a usage error emitted) when the
  /// root is not a package.
  String? _readPubspec() {
    final file = File(p.join(root, 'pubspec.yaml'));
    if (!file.existsSync()) {
      emitError('deps: no pubspec.yaml in $root');
      return null;
    }
    return file.readAsStringSync();
  }

  /// Holds every fleet caret against the registry's latest. Returns the
  /// per-package verdicts and the exit code (`0` current, `1` stale, `2`
  /// usage or registry error).
  Future<({List<DepsFinding> findings, int exitCode})> _collect({
    List<String>? packages,
    String? registryFlag,
  }) async {
    final pubspec = _readPubspec();
    if (pubspec == null) return (findings: <DepsFinding>[], exitCode: 2);
    final String registryUrl;
    try {
      registryUrl = _resolveRegistry(registryFlag);
    } on FormatException catch (error) {
      emitError('deps: ${error.message}');
      return (findings: <DepsFinding>[], exitCode: 2);
    }
    final selected = parseFleetDependencies(pubspec)
        .where((d) => packages == null || packages.contains(d.package))
        .toList();
    if (packages != null && packages.isNotEmpty && selected.isEmpty) {
      // An explicit non-empty --package that matches nothing would otherwise
      // pass as "0 dependencies at latest" — a fail-open on a gate tool.
      // An empty selection (packages: []) is distinct — it checks nothing by
      // design — so only a non-empty, unmatched selection is a fail-open.
      emitError('deps: --package matches nothing: ${packages.join(', ')}');
      return (findings: <DepsFinding>[], exitCode: 2);
    }
    final findings = <DepsFinding>[];
    var failed = false;
    for (final dependency in selected) {
      final listing = await fetchLatestVersion(
        client,
        registryUrl,
        dependency.package,
      );
      if (listing.latest == null) {
        emitError('deps: ${dependency.package}: ${listing.error}');
        failed = true;
        continue;
      }
      final latest = latestOnLine(
        latest: listing.latest!,
        constraint: dependency.declared,
      );
      if (latest == null) {
        emitError(
          'deps: ${dependency.package}: registry latest.version '
          '"${listing.latest}" is not semver',
        );
        failed = true;
        continue;
      }
      if (latest != dependency.declared) {
        findings.add((
          package: dependency.package,
          current: dependency.declared,
          latest: latest,
        ));
      }
    }
    if (failed) return (findings: findings, exitCode: 2);
    return (findings: findings, exitCode: findings.isEmpty ? 0 : 1);
  }

  /// `zci deps check`: exit `0` when every fleet caret equals the registry's
  /// latest, `1` naming each stale dependency, `2` on a usage or registry
  /// error.
  Future<int> check({List<String>? packages, String? registry}) async {
    final result = await _collect(packages: packages, registryFlag: registry);
    final findings = result.findings;
    if (result.exitCode == 2) return 2;
    for (final finding in findings) {
      emitError(
        'deps check: ${finding.package} ${finding.current} -> ${finding.latest}',
      );
    }
    if (findings.isNotEmpty) return 1;
    final count = parseFleetDependencies(_readPubspec() ?? '')
        .where((d) => packages == null || packages.contains(d.package))
        .length;
    emit(
      'deps check: $count fleet '
      '${count == 1 ? 'dependency' : 'dependencies'} at latest',
    );
    return 0;
  }

  /// `zci deps latest`: rewrite every stale fleet caret to the registry's
  /// latest, idempotently. Exit `0` when nothing is stale (or the rewrite
  /// landed), `1` when [dryRun] and something would change, `2` on a usage
  /// or registry error.
  Future<int> latest({
    bool dryRun = false,
    List<String>? packages,
    String? registry,
  }) async {
    final pubspec = _readPubspec();
    if (pubspec == null) return 2;
    final result = await _collect(packages: packages, registryFlag: registry);
    if (result.exitCode == 2) return 2;
    final byPackage = {for (final f in result.findings) f.package: f};
    var needsHandEdit = false;
    for (final pinned in handPinnedFleetEntries(pubspec)) {
      if (packages != null && !packages.contains(pinned.package)) continue;
      emitError(
        'deps latest: ${pinned.package} uses "${pinned.declared}", '
        'not a caret; rewrite it by hand',
      );
      needsHandEdit = true;
    }
    var wouldChange = false;
    for (final dependency in parseFleetDependencies(pubspec)) {
      if (packages != null && !packages.contains(dependency.package)) continue;
      final finding = byPackage[dependency.package];
      if (finding == null) continue;
      emit(
        'deps latest: ${dryRun ? 'would rewrite' : 'rewrote'} '
        '${dependency.package} ^${finding.current} -> ^${finding.latest}',
      );
      wouldChange = true;
    }
    // A hand pin never blocks the carets: they are brought to latest all the
    // same, and the exit code still says a human has a decision to make.
    if (!wouldChange) {
      if (!needsHandEdit) emit('deps latest: fleet carets already at latest');
      return needsHandEdit ? 1 : 0;
    }
    if (dryRun) return 1;
    final updates = {for (final f in result.findings) f.package: f.latest};
    final rewritten = rewriteFleetCarets(pubspec, updates);
    File(p.join(root, 'pubspec.yaml')).writeAsStringSync(rewritten);
    return needsHandEdit ? 1 : 0;
  }

  /// Parses the command line and runs the requested mode.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'registry',
        help: 'Registry to query for the latest versions.',
      )
      ..addMultiOption(
        'package',
        abbr: 'p',
        valueHelp: 'name',
        help: 'Only look at this fleet package (repeatable).',
      )
      ..addFlag('dry-run', help: 'Print what would change, write nothing.')
      ..addFlag('json', help: 'Emit a machine-readable document.');
    final rest = arguments.skip(1).toList();
    final mode = arguments.isEmpty ? '' : arguments.first;
    if (mode == '--help' || mode == '-h' || arguments.isEmpty) {
      if (arguments.isEmpty) {
        emitError(depsHelp);
        return 2;
      }
      emit(depsHelp);
      return 0;
    }
    if (mode != 'check' && mode != 'latest') {
      emitError('deps: unknown mode "$mode"\n$depsHelp');
      return 2;
    }
    final ArgResults args;
    try {
      args = parser.parse(rest);
    } on FormatException catch (error) {
      emitError('deps: ${error.message}\n$depsHelp');
      return 2;
    }
    final packages = args['package'] as List<String>;
    final registryFlag = args['registry'] as String?;
    final json = args['json'] as bool;
    final dryRun = args['dry-run'] as bool;
    final result = await _collect(
      packages: packages.isEmpty ? null : packages,
      registryFlag: registryFlag,
    );
    if (result.exitCode == 2) return 2;
    if (json) {
      emit(
        jsonEncode({
          'stale': result.findings.isNotEmpty,
          'findings': [
            for (final f in result.findings)
              {'package': f.package, 'current': f.current, 'latest': f.latest},
          ],
        }),
      );
    }
    if (mode == 'check') {
      if (!json) {
        for (final finding in result.findings) {
          emitError(
            'deps check: ${finding.package} ${finding.current} -> ${finding.latest}',
          );
        }
        if (result.findings.isEmpty) {
          final count = parseFleetDependencies(_readPubspec() ?? '')
              .where((d) => packages.isEmpty || packages.contains(d.package))
              .length;
          emit(
            'deps check: $count fleet ${count == 1 ? 'dependency' : 'dependencies'} at latest',
          );
        }
      }
      return result.findings.isEmpty ? 0 : 1;
    }
    return latest(
      dryRun: dryRun,
      packages: packages.isEmpty ? null : packages,
      registry: registryFlag,
    );
  }
}
