part of '../train_plan.dart';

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
