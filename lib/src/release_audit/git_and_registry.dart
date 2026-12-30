part of '../release_audit.dart';

/// One publishable member of a federated branch: its pubspec path on the
/// remote ref, its name and version.
class _Member {
  const _Member(this.path, this.name, this.version);

  /// `packages/<name>/pubspec.yaml`, or `pubspec.yaml` for a root package.
  final String path;

  /// The `name:` field.
  final String name;

  /// The `version:` field.
  final String version;
}

/// The outcome of auditing one member: its verdict, the registries that
/// carry its version, the release commit and the failure detail.
class _MemberResult {
  _MemberResult({
    required this.name,
    required this.version,
    required this.path,
    required this.verdict,
    required this.registries,
    required this.releaseCommit,
    required this.detail,
  });

  final String name;
  final String version;
  final String path;
  final ReleaseVerdict verdict;
  final List<String> registries;
  final String? releaseCommit;
  final String? detail;

  bool get isOk => verdict == ReleaseVerdict.ok;
}

/// The git and registry half of the audit: reads a branch tree through
/// git and asks the registries whether a version is listed.
extension on ReleaseAudit {
  /// Every publishable member of `origin/<branch>`: the root pubspec when it
  /// is publishable, else every `packages/*/pubspec.yaml` member in sorted
  /// order. A federated repository has no publishable root, so all of its
  /// publishable members are returned — never just the first.
  Future<List<_Member>> _branchPackages(String path, String remoteRef) async {
    final rootPubspec = await _remoteFile(path, remoteRef, 'pubspec.yaml');
    if (rootPubspec != null && !unpublishable(rootPubspec)) {
      final name = pubspecField(rootPubspec, 'name');
      final version = pubspecField(rootPubspec, 'version');
      if (name != null && version != null) {
        return [_Member('pubspec.yaml', name, version)];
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
    final result = <_Member>[];
    for (final member in members) {
      final text = await _remoteFile(path, remoteRef, member);
      if (text == null || unpublishable(text)) {
        continue;
      }
      final name = pubspecField(text, 'name');
      final version = pubspecField(text, 'version');
      if (name != null && version != null) {
        result.add(_Member(member, name, version));
      }
    }
    return result;
  }

  /// Audits one member: whether its version is on a registry and whether its
  /// release commit is on the branch. An untagged version that is published
  /// and on the branch is `unreadable` — local `HEAD` cannot say which commit
  /// was published, so it must never claim `ok`.
  Future<_MemberResult> _auditMember(
    String path,
    String remoteRef,
    _Member member,
  ) async {
    final onRegistries = <String>[];
    final unreadable = <String>[];
    for (final registry in registries) {
      final lists = await _listsVersion(registry, member.name, member.version);
      if (lists == true) {
        onRegistries.add(registry);
      } else if (lists == null) {
        unreadable.add(registry);
      }
    }

    // The release tag: `v$version`, or `<name>-v$version` when the member
    // uses that convention.
    var tag = 'v${member.version}';
    var tagCommit = await _text(path, <String>['rev-list', '-n', '1', tag]);
    if (tagCommit.isEmpty) {
      final alternate = '${member.name}-v${member.version}';
      final altCommit = await _text(path, <String>[
        'rev-list',
        '-n',
        '1',
        alternate,
      ]);
      if (altCommit.isNotEmpty) {
        tag = alternate;
        tagCommit = altCommit;
      }
    }
    final releaseCommit = tagCommit.isNotEmpty
        ? tagCommit
        : await _text(path, <String>['rev-parse', 'HEAD']);

    var onBranch = true;
    if (releaseCommit.isNotEmpty) {
      final result = await git(path, <String>[
        'merge-base',
        '--is-ancestor',
        releaseCommit,
        remoteRef,
      ]);
      onBranch = result.exitCode == 0;
    }

    var verdict = ReleaseVerdict.ok;
    String? detail;
    if (onRegistries.isEmpty && unreadable.isNotEmpty) {
      verdict = ReleaseVerdict.unreadable;
      detail =
          'could not ask ${unreadable.join(', ')} about '
          '${member.name} ${member.version}';
    } else if (onRegistries.isEmpty) {
      verdict = ReleaseVerdict.unpublished;
      detail = '${member.name} ${member.version} is on no audited registry';
    } else if (!onBranch) {
      final what = tagCommit.isNotEmpty ? tag : releaseCommit.substring(0, 8);
      verdict = ReleaseVerdict.offBranch;
      detail =
          '$what is not an ancestor of $remoteRef — a clone of the '
          'branch cannot see the release '
          '(${onRegistries.join(', ')} has ${member.version})';
    } else if (tagCommit.isEmpty) {
      verdict = ReleaseVerdict.unreadable;
      detail =
          'missing tag $tag; HEAD is on $remoteRef but cannot confirm '
          'which commit was published';
    }

    return _MemberResult(
      name: member.name,
      version: member.version,
      path: member.path,
      verdict: verdict,
      registries: onRegistries,
      releaseCommit: releaseCommit.isEmpty ? null : releaseCommit,
      detail: detail,
    );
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
