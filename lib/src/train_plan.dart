/// The pure half of `zci train`: what the fleet contains, how each repo
/// publishes, and what version each one is asked to reach.
///
/// Nothing here touches the disk on its own — every fact arrives through
/// [TrainFs] — so the fleet can be described in a test without a checkout, and
/// the version plan can be printed before a single file is written.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// The filesystem facts the plan needs, and nothing more.
abstract class TrainFs {
  /// Whether a file exists at [path].
  bool fileExists(String path);

  /// Whether a directory exists at [path].
  bool directoryExists(String path);

  /// The contents of the file at [path]; throws when it is absent.
  String readFile(String path);

  /// Whether [path] is an executable file.
  bool isExecutable(String path);

  /// The entry names of [directory], absent when it does not exist.
  List<String> listDirectory(String directory);
}

/// The real filesystem.
class LocalTrainFs implements TrainFs {
  const LocalTrainFs();

  @override
  bool fileExists(String path) => File(path).existsSync();

  @override
  bool directoryExists(String path) => Directory(path).existsSync();

  @override
  String readFile(String path) => File(path).readAsStringSync();

  @override
  bool isExecutable(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      return false;
    }
    final mode = file.statSync().mode;
    // Any of the user/group/other execute bits.
    return mode & 0x49 != 0;
  }

  @override
  List<String> listDirectory(String directory) {
    final dir = Directory(directory);
    if (!dir.existsSync()) {
      return const <String>[];
    }
    return dir.listSync().map((entity) => p.basename(entity.path)).toList()
      ..sort();
  }
}

/// How a repo reaches the registry.
enum ReleaseKind {
  /// `scripts/publish.sh <version> [notes] [--skip]`.
  publishScript,

  /// `scripts/release.sh <environment> --version <v> [--skip]`.
  releaseScript,

  /// More than one publishable member, published one at a time.
  workspace,

  /// A single publishable package, published with `dart pub publish`.
  pub,

  /// Nothing to publish and no release script.
  none,
}

/// One publishable package of a repo.
class TrainPackage {
  const TrainPackage({
    required this.name,
    required this.directory,
    this.version,
  });

  /// The package name from its pubspec.
  final String name;

  /// The package directory.
  final String directory;

  /// The version line of its pubspec, when it has one.
  final String? version;
}

/// One repo the train stops at.
class TrainStop {
  const TrainStop({
    required this.repo,
    required this.directory,
    required this.tier,
    required this.kind,
    required this.packages,
  });

  /// The repo directory name.
  final String repo;

  /// The repo directory.
  final String directory;

  /// The dependency tier: 1 publishes first, 7 last.
  final int tier;

  /// How this repo reaches the registry.
  final ReleaseKind kind;

  /// Its publishable packages, in directory order.
  final List<TrainPackage> packages;

  /// The first publishable package, the one whose name and version the train
  /// reports.
  TrainPackage? get head => packages.isEmpty ? null : packages.first;

  /// The repo's current version, from its first publishable package.
  String? get version => head?.version;
}

/// A candidate the train deliberately left out, and why.
class TrainLeft {
  const TrainLeft({required this.repo, required this.reason});

  /// The directory name.
  final String repo;

  /// Why it is not in the train.
  final String reason;
}

/// What one repo is asked to reach.
class TrainTarget {
  const TrainTarget({required this.stop, this.version, required this.reason});

  /// The repo.
  final TrainStop stop;

  /// The version to write, or null to leave the repo's version alone.
  final String? version;

  /// Why, in one line, so a dry run explains itself.
  final String reason;
}

/// Repos the train never touches, with the reason it does not.
const Map<String, String> trainExclusions = <String, String>{
  'zorphy': 'own 3.9.x line and its own release process',
  'zuraffa_ci': 'own semver (1.x), tooling rather than a published plugin',
  'zuraffa_mutation_gate': 'own semver (0.x), tooling rather than a plugin',
  'zuraffa_browser': 'private app',
  'zuraffa_browser_core': 'private library',
  'zuraffa_flutter': 'published by zuraffa/scripts/publish.sh in the same run',
  'zuraffa-zed': 'a Zed extension, shipped as a PR to the extensions repo',
  'zuraffa-demo': 'not a published package',
  'zuraffa-speckit': 'not a published package',
};

/// Sorts [stops] by tier, and inside a tier by what depends on what.
///
/// A tier is not an order: `zuraffa_purchase_macos` runtime-depends on
/// `zuraffa_subscriptions`, and both sit in tier 5. Sorting that tier
/// alphabetically publishes the dependent first, which cannot resolve — its
/// constraint names a version nothing serves yet — and the train reports a
/// repo red for a publish that is only waiting its turn. Within a tier the
/// edge wins; name order breaks the remaining ties, so the order stays
/// deterministic.
List<TrainStop> _orderWithinTiers(List<TrainStop> stops, TrainFs fs) {
  final owner = <String, String>{
    for (final stop in stops)
      for (final package in stop.packages) package.name: stop.repo,
  };
  final deps = <String, Set<String>>{};
  for (final stop in stops) {
    final needs = <String>{};
    for (final package in stop.packages) {
      final spec = p.join(package.directory, 'pubspec.yaml');
      if (!fs.fileExists(spec)) continue;
      for (final dep in _declaredDependencies(fs.readFile(spec))) {
        final owner_ = owner[dep];
        if (owner_ != null && owner_ != stop.repo) needs.add(owner_);
      }
    }
    deps[stop.repo] = needs;
  }

  final byTier = <int, List<TrainStop>>{};
  for (final stop in stops) {
    byTier.putIfAbsent(stop.tier, () => <TrainStop>[]).add(stop);
  }

  final ordered = <TrainStop>[];
  for (final tier in byTier.keys.toList()..sort()) {
    final tierStops = byTier[tier]!..sort((a, b) => a.repo.compareTo(b.repo));
    final placed = <String>{};
    final queue = <TrainStop>[];
    // Repeatedly take the stops whose same-tier dependencies are already
    // placed. A cycle (or a shared mutual dependency) falls back to name order
    // for what is left, so this can never drop a stop.
    while (queue.length < tierStops.length) {
      var progressed = false;
      for (final stop in tierStops) {
        if (placed.contains(stop.repo)) continue;
        final needs = deps[stop.repo] ?? const <String>{};
        final blocked = needs.any(
          (dep) =>
              !placed.contains(dep) &&
              tierStops.any((candidate) => candidate.repo == dep),
        );
        if (blocked) continue;
        placed.add(stop.repo);
        queue.add(stop);
        progressed = true;
      }
      if (!progressed) {
        for (final stop in tierStops) {
          if (placed.contains(stop.repo)) continue;
          placed.add(stop.repo);
          queue.add(stop);
        }
      }
    }
    ordered.addAll(queue);
  }
  return ordered;
}

/// The package names a pubspec declares under `dependencies`.
Set<String> _declaredDependencies(String pubspec) {
  final names = <String>{};
  var inside = false;
  for (final line in const LineSplitter().convert(pubspec)) {
    if (RegExp(r'^dependencies:').hasMatch(line)) {
      inside = true;
      continue;
    }
    if (RegExp(r'^\S').hasMatch(line)) {
      inside = false;
      continue;
    }
    if (!inside) continue;
    final match = RegExp(r'^\s{2}([a-z0-9_]+):').firstMatch(line);
    if (match != null) names.add(match.group(1)!);
  }
  return names;
}

/// The dependency tier of [repo]: 1 is published first.
int tierOf(String repo) {
  const tiers = <int, List<String>>{
    1: <String>['zuraffa_core'],
    2: <String>['zuraffa_codegen', 'zuraffa_ci', 'zuraffa_mutation_gate'],
    3: <String>['zuraffa'],
    4: <String>['zuraffa_flutter', 'zuraffa_ui'],
    5: <String>[
      'zuraffa_graphql',
      'zuraffa_vendure',
      'zuraffa_storage',
      'zuraffa_session',
      'zuraffa_permissions',
      'zuraffa_notifications',
      'zuraffa_intents',
      'zuraffa_observability',
      'zuraffa_purchase',
      'zuraffa_subscriptions',
      'zuraffa_auth',
      'zuraffa_markdown',
      'zuraffa_minio',
      'zuraffa_tui',
      'zuraffa_messaging',
    ],
    6: <String>[
      'zuraffa_wasm',
      'zuraffa_ffi',
      'zuraffa_tesseract',
      'zuraffa_ocr',
      'zuraffa_inappwebview',
      'zuraffa_webview',
      'zuraffa_file_picker',
      'zuraffa_commerce',
      'zuraffa_agent',
      'zuraffa_dashboard',
      'zuraffa_html_to_markdown_ffi',
      'zuraffa_code_editor',
      'zuraffa_widgets',
    ],
  };
  for (final entry in tiers.entries) {
    if (entry.value.contains(repo)) {
      return entry.key;
    }
  }
  return 7;
}

/// A scratch checkout of a repo — `foo-pr7`, `foo-master`, `foo-shard2`,
/// `foo-fix3` — never a release candidate.
bool isScratchCheckout(String repo) =>
    RegExp(r'-(pr\d+|master|shard\d*|fix\d+)$').hasMatch(repo);

/// Why [repo] is out of the train, or null when it is in it.
String? exclusionReason(String repo) {
  final declared = trainExclusions[repo];
  if (declared != null) {
    return declared;
  }
  if (isScratchCheckout(repo)) {
    return 'scratch checkout, not a release candidate';
  }
  return null;
}

/// A discovery result: the stops, in publish order, and the candidates left out.
class TrainPlan {
  const TrainPlan({required this.stops, required this.left});

  /// The stops, in dependency order.
  final List<TrainStop> stops;

  /// The candidates that were left out, sorted by repo.
  final List<TrainLeft> left;

  /// Discovers the fleet under [roots].
  ///
  /// A candidate is a git checkout whose directory name starts `zuraffa` or
  /// `zorphy` and which carries either a root pubspec or `packages/*/pubspec.yaml`.
  static TrainPlan discover({
    required List<String> roots,
    required TrainFs fs,
  }) {
    final stops = <TrainStop>[];
    final left = <TrainLeft>[];
    final seen = <String>{};
    final kept = <String, String>{};

    for (final root in roots) {
      for (final name in fs.listDirectory(root)) {
        if (!name.startsWith('zuraffa') && !name.startsWith('zorphy')) {
          continue;
        }
        final directory = p.join(root, name);
        if (!seen.add(name)) {
          final first = kept[name];
          if (first != null) {
            left.add(
              TrainLeft(
                repo: name,
                reason:
                    'duplicate checkout at $directory '
                    '(already training $first)',
              ),
            );
          }
          continue;
        }
        final reason = exclusionReason(name);
        if (reason != null) {
          left.add(TrainLeft(repo: name, reason: reason));
          continue;
        }
        if (!fs.directoryExists(directory)) {
          continue;
        }
        final hasRootPubspec = fs.fileExists(p.join(directory, 'pubspec.yaml'));
        final members = _memberDirectories(directory, fs);
        if (!hasRootPubspec && members.isEmpty) {
          continue;
        }
        if (!fs.directoryExists(p.join(directory, '.git'))) {
          left.add(TrainLeft(repo: name, reason: 'not a git checkout'));
          continue;
        }
        final packages = <TrainPackage>[
          if (hasRootPubspec) ..._packageAt(directory, fs),
          for (final member in members) ..._packageAt(member, fs),
        ];
        stops.add(
          TrainStop(
            repo: name,
            directory: directory,
            tier: tierOf(name),
            kind: _releaseKind(directory, packages, fs),
            packages: packages,
          ),
        );
        kept[name] = directory;
      }
    }

    final ordered = _orderWithinTiers(stops, fs);
    stops
      ..clear()
      ..addAll(ordered);
    left.sort((a, b) => a.repo.compareTo(b.repo));
    return TrainPlan(stops: stops, left: left);
  }

  /// The stops selected by `--only`, a list of names or name prefixes.
  List<TrainStop> selected({List<String> only = const <String>[]}) {
    if (only.isEmpty) {
      return stops;
    }
    return stops
        .where(
          (stop) => only.any(
            (want) => stop.repo == want || stop.repo.startsWith(want),
          ),
        )
        .toList();
  }
}

/// The `packages/*` directories of [repo] that carry a pubspec.
List<String> _memberDirectories(String repo, TrainFs fs) {
  final packages = p.join(repo, 'packages');
  return <String>[
    for (final name in fs.listDirectory(packages))
      if (fs.fileExists(p.join(packages, name, 'pubspec.yaml')))
        p.join(packages, name),
  ];
}

/// The publishable package at [directory], unless it is `publish_to: none` or
/// carries no name.
Iterable<TrainPackage> _packageAt(String directory, TrainFs fs) sync* {
  final spec = p.join(directory, 'pubspec.yaml');
  if (!fs.fileExists(spec)) {
    return;
  }
  final content = fs.readFile(spec);
  if (RegExp(r'^publish_to:\s*none\s*$', multiLine: true).hasMatch(content)) {
    return;
  }
  final name = _pubspecValue(content, 'name');
  if (name == null) {
    return;
  }
  yield TrainPackage(
    name: name,
    directory: directory,
    version: _pubspecValue(content, 'version'),
  );
}

/// The `version` of a repo: the head package's version.
ReleaseKind _releaseKind(
  String directory,
  List<TrainPackage> packages,
  TrainFs fs,
) {
  final publish = p.join(directory, 'scripts', 'publish.sh');
  if (fs.isExecutable(publish) &&
      fs.fileExists(publish) &&
      fs.readFile(publish).contains('--skip')) {
    return ReleaseKind.publishScript;
  }
  final release = p.join(directory, 'scripts', 'release.sh');
  if (fs.isExecutable(release) &&
      fs.fileExists(release) &&
      fs.readFile(release).contains('<environment>')) {
    return ReleaseKind.releaseScript;
  }
  if (packages.length > 1) {
    return ReleaseKind.workspace;
  }
  if (packages.length == 1) {
    return ReleaseKind.pub;
  }
  return ReleaseKind.none;
}

/// One `key: value` line of a pubspec, without a full YAML parse: the train
/// rewrites single lines and must not reformat the rest of the file.
String? _pubspecValue(String content, String key) {
  final match = RegExp(
    '^$key:[ \t]*(\\S+)[ \t]*\$',
    multiLine: true,
  ).firstMatch(content);
  return match?.group(1);
}

/// What every stop of [plan] is asked to reach.
///
/// An explicit `--version-for` always wins. Otherwise the fleet target applies
/// to a workspace or to a repo already on the `8.0.0-` line; a plugin on its
/// own semver keeps its own line.
List<TrainTarget> planVersions(
  TrainPlan plan, {
  String? fleetVersion,
  Map<String, String> versionFor = const <String, String>{},
}) {
  return <TrainTarget>[
    for (final stop in plan.stops) _targetFor(stop, fleetVersion, versionFor),
  ];
}

TrainTarget _targetFor(
  TrainStop stop,
  String? fleetVersion,
  Map<String, String> versionFor,
) {
  final explicit = versionFor[stop.repo];
  if (explicit != null) {
    return TrainTarget(
      stop: stop,
      version: explicit,
      reason: '--version-for ${stop.repo}=$explicit',
    );
  }
  if (fleetVersion == null) {
    return TrainTarget(stop: stop, reason: 'no fleet target given');
  }
  final current = stop.version;
  if (stop.kind == ReleaseKind.workspace) {
    return TrainTarget(
      stop: stop,
      version: fleetVersion,
      reason: 'workspace, fleet target $fleetVersion',
    );
  }
  if (current != null && current.startsWith('8.0.0-')) {
    return TrainTarget(
      stop: stop,
      version: fleetVersion,
      reason: 'on the 8.0.0 line, fleet target $fleetVersion',
    );
  }
  return TrainTarget(
    stop: stop,
    version: null,
    reason: 'own line (${current ?? 'no version'}), left alone',
  );
}

/// The pubspec and version-constant rewrites that take [stop] to [version].
///
/// A federated repo moves together, so every member's version and every member's
/// constraint on another member move too; a constraint on a package outside the
/// repo is left exactly as it is. Returns path → new contents, and only paths
/// whose contents actually change.
Map<String, String> versionRewrites({
  required TrainStop stop,
  required String version,
  required TrainFs fs,
  List<String> otherPaths = const <String>[],
}) {
  final names = <String>{for (final package in stop.packages) package.name};
  final specs = <String>[
    if (fs.fileExists(p.join(stop.directory, 'pubspec.yaml')))
      p.join(stop.directory, 'pubspec.yaml'),
    for (final package in stop.packages)
      p.join(package.directory, 'pubspec.yaml'),
  ];
  final versionFiles = <String>[
    for (final package in stop.packages) ...<String>[
      p.join(package.directory, 'lib', 'src', 'version.dart'),
      p.join(package.directory, 'lib', 'version.dart'),
    ],
    ...otherPaths,
  ];

  final rewrites = <String, String>{};

  for (final spec in specs) {
    final before = fs.readFile(spec);
    var after = before.replaceAllMapped(
      RegExp(r'^version:[ \t]*\S+[ \t]*$', multiLine: true),
      (_) => 'version: $version',
    );
    for (final name in names) {
      after = after.replaceAllMapped(
        RegExp(
          '^([ \t]*${RegExp.escape(name)}:)[ \t]+\\^\\S+[ \t]*\$',
          multiLine: true,
        ),
        (match) => '${match.group(1)} ^$version',
      );
    }
    if (after != before) {
      rewrites[spec] = after;
    }
  }

  for (final file in versionFiles) {
    if (!fs.fileExists(file)) {
      continue;
    }
    final before = fs.readFile(file);
    final after = before.replaceAllMapped(
      RegExp(
        r"^(const String (?:version|packageVersion) = ')[^']*(';)",
        multiLine: true,
      ),
      (match) => '${match.group(1)}$version${match.group(2)}',
    );
    if (after != before) {
      rewrites[file] = after;
    }
  }

  return rewrites;
}
