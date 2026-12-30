part of '../release_audit.dart';

/// The git and registry half of the audit: reads a branch tree through
/// git and asks the registries whether a version is listed.
extension on ReleaseAudit {
  /// The publishable `(name, version)` an `origin/<branch>` tree carries.
  ///
  /// A federated repository has no publishable root pubspec; its version lives on
  /// the first `packages/*/pubspec.yaml` that is not `publish_to: none`.
  Future<(String, String)?> _branchPackage(
    String path,
    String remoteRef,
  ) async {
    final rootPubspec = await _remoteFile(path, remoteRef, 'pubspec.yaml');
    if (rootPubspec != null && !unpublishable(rootPubspec)) {
      final name = pubspecField(rootPubspec, 'name');
      final version = pubspecField(rootPubspec, 'version');
      if (name != null && version != null) {
        return (name, version);
      }
    }

    final listing = await _text(path, <String>[
      'ls-tree',
      '-r',
      '--name-only',
      remoteRef,
      '--',
      'packages',
    ]);
    final members =
        listing
            .split('\n')
            .map((line) => line.trim())
            .where(isMemberPubspec)
            .toList()
          ..sort();
    for (final member in members) {
      final text = await _remoteFile(path, remoteRef, member);
      if (text == null || unpublishable(text)) {
        continue;
      }
      final name = pubspecField(text, 'name');
      final version = pubspecField(text, 'version');
      if (name != null && version != null) {
        return (name, version);
      }
    }
    return null;
  }

  /// The contents of [file] as [remoteRef] has it, or null when it is absent.
  Future<String?> _remoteFile(
    String path,
    String remoteRef,
    String file,
  ) async {
    final text = await _text(path, <String>['show', '$remoteRef:$file']);
    return text.isEmpty ? null : text;
  }

  /// Whether [registry] lists `name@version`.
  ///
  /// `true`/`false` when the registry answered (a `404`, or a `200` listing
  /// without the version, means "not listed"); `null` when it could not be
  /// asked at all, so an outage is never read as "not published".
  Future<bool?> _listsVersion(
    String registry,
    String name,
    String version,
  ) async {
    try {
      final response = await client
          .get(Uri.parse('$registry/api/packages/$name'))
          .timeout(registryTimeout);
      if (response.statusCode == 404) {
        return false;
      }
      if (response.statusCode != 200) {
        return null;
      }
      final body = jsonDecode(response.body);
      final versions = _listedVersions(body);
      if (versions == null) {
        return null;
      }
      return versions.contains(version);
    } on Object {
      return null;
    }
  }

  /// The versions a package-listing body carries, or null when it is no listing.
  List<String>? _listedVersions(Object? body) {
    if (body is! Map<String, Object?>) {
      return null;
    }
    final versions = body['versions'];
    if (versions is! List<Object?>) {
      return const <String>[];
    }
    return versions
        .whereType<Map<String, Object?>>()
        .map((entry) => entry['version'])
        .whereType<String>()
        .toList();
  }

  /// The branch a clone gets: `origin/HEAD`, else the checked-out branch.
  Future<String> _defaultBranch(String path) async {
    final remote = await _text(path, <String>[
      'rev-parse',
      '--abbrev-ref',
      'origin/HEAD',
    ]);
    const prefix = 'origin/';
    if (remote.startsWith(prefix)) {
      return remote.substring(prefix.length);
    }
    return _text(path, <String>['rev-parse', '--abbrev-ref', 'HEAD']);
  }

  /// Runs git and returns its trimmed stdout, or `''` when it fails.
  Future<String> _text(String path, List<String> args) async {
    final result = await git(path, args);
    if (result.exitCode != 0) {
      return '';
    }
    final out = result.stdout;
    return '$out'.trim();
  }
}
