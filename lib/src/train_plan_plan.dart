part of 'train_plan.dart';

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
        final gitPath = p.join(directory, '.git');
        // A git worktree keeps `.git` as a regular file, not a directory.
        if (!fs.directoryExists(gitPath) && !fs.fileExists(gitPath)) {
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
    after = _rewriteDependencyConstraints(after, version, names);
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

/// Rewrites `<name>: ^...` constraints only inside `dependencies:`,
/// `dev_dependencies:` and `dependency_overrides:`.
///
/// The active top-level YAML section is tracked line by line, so a key with
/// the same name under `executables:`, `flutter:` or any other section is
/// left exactly as it is, and only caret constraints are rewritten — a
/// non-caret constraint such as `1.0.0` is left alone. Comments, blank lines
/// and every other byte are preserved verbatim.
String _rewriteDependencyConstraints(
  String content,
  String version,
  Iterable<String> names,
) {
  final targets = names.toSet();
  final lines = content.split('\n');
  final headerRe = RegExp(r'^([A-Za-z0-9_.-]+):');
  final constraintRe = RegExp(r'^([ \t]*)([A-Za-z0-9_.-]+):[ \t]+\^\S+[ \t]*$');
  var section = '';
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final indented = line.isNotEmpty && (line[0] == ' ' || line[0] == '\t');
    if (indented) {
      if (section != 'dependencies' &&
          section != 'dev_dependencies' &&
          section != 'dependency_overrides') {
        continue;
      }
      final match = constraintRe.firstMatch(line);
      if (match != null && targets.contains(match.group(2))) {
        lines[i] = '${match.group(1)}${match.group(2)}: ^$version';
      }
      continue;
    }
    final header = headerRe.firstMatch(line);
    if (header != null) section = header.group(1)!;
  }
  return lines.join('\n');
}
