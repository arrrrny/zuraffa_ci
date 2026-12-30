part of '../release_audit.dart';

enum ReleaseVerdict {
  /// The branch's version is published, and its release commit is on the branch.
  ok,

  /// The branch carries a version no audited registry has.
  unpublished,

  /// The version is published, but the commit it was published from is on no
  /// remote branch: a plain clone of the branch cannot see the release.
  offBranch,

  /// The repository publishes no package (a monorepo, a demo, an editor
  /// extension): nothing to audit, and not a failure.
  notAPackage,

  /// The repository could not be read (no checkout, no origin branch).
  unreadable,
}

class ReleaseFinding {
  ReleaseFinding({
    required this.repo,
    required this.branch,
    required this.verdict,
    this.package,
    this.version,
    this.registries = const <String>[],
    this.ahead = 0,
    this.behind = 0,
    this.releaseCommit,
    this.detail,
  });

  /// The directory name the repository is checked out under.
  final String repo;

  /// The branch that was audited.
  final String branch;

  /// The verdict.
  final ReleaseVerdict verdict;

  /// The package name the version was read from.
  final String? package;

  /// The version the branch carries.
  final String? version;

  /// The registries that already carry [version].
  final List<String> registries;

  /// Commits the local branch has that origin does not.
  final int ahead;

  /// Commits origin has that the local branch does not.
  final int behind;

  /// The commit the release was published from (tag target, else `HEAD`).
  final String? releaseCommit;

  /// Human detail for a non-`ok` verdict.
  final String? detail;

  /// Whether this finding fails the audit.
  bool get isFailure =>
      verdict == ReleaseVerdict.unpublished ||
      verdict == ReleaseVerdict.offBranch ||
      verdict == ReleaseVerdict.unreadable;

  /// The wire form, one object per repository.
  Map<String, Object?> toJson() => <String, Object?>{
    'repo': repo,
    'branch': branch,
    'verdict': verdict.name,
    'package': package,
    'version': version,
    'registries': registries,
    'ahead': ahead,
    'behind': behind,
    'releaseCommit': releaseCommit,
    'detail': detail,
  };
}

/// Splits `--only a,b` into prefixes.
List<String> splitPrefixes(String? value) {
  if (value == null || value.trim().isEmpty) {
    return const <String>[];
  }
  return value
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
}

/// Whether [path] is `<package>/pubspec.yaml` one level under `packages/`.
bool isMemberPubspec(String path) {
  final parts = p.posix.split(path);
  return parts.length == 3 &&
      parts[0] == 'packages' &&
      parts[1].isNotEmpty &&
      parts[2] == 'pubspec.yaml';
}

/// Whether a pubspec opts out of publication.
bool unpublishable(String pubspec) =>
    pubspecField(pubspec, 'publish_to') == 'none';

/// A `field: value` from a pubspec body.
String? pubspecField(String pubspec, String field) {
  final value = _pubspecMap(pubspec)?[field];
  return value == null ? null : '$value';
}

/// The pubspec parsed as YAML, or null when it is absent or not a map.
Map<Object?, Object?>? _pubspecMap(String pubspec) {
  try {
    final parsed = loadYaml(pubspec);
    return parsed is Map ? parsed : null;
  } on YamlException {
    return null;
  }
}

/// The short registry label the report's table shows.
String registryLabel(String registry) {
  final host = Uri.parse(registry).host;
  return _registryLabels[host] ?? host;
}

const Map<String, String> _registryLabels = <String, String>{
  'pub.zuzu.dev': 'zuzu.dev',
};
