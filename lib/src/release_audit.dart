/// The `zci release-audit` subcommand: every version the fleet publishes must be
/// reachable from its repository's default branch.
///
/// A release is not finished when the registry has the artifact. `zuraffa_ci`
/// 1.3.0 shipped from a release commit that sat on no remote branch: `master`
/// stayed at 1.2.0, `git pull` said "Already up to date", and the tag stayed
/// invisible until somebody fetched tags by hand. The registry gate passed, the
/// tree was healthy, and the branch was stale — two independent facts, and only
/// a check that joins them catches it.
///
/// The join is the point of this command:
///
///  * the version in `origin/<branch>:pubspec.yaml` (a federated repo's first
///    publishable member) is the version the branch claims;
///  * a registry listing says whether that version exists at all;
///  * `git merge-base --is-ancestor <release commit> origin/<branch>` says
///    whether the commit the tag names — or `HEAD` when the release is untagged
///    — is on the branch a clone would get.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'process.dart';

/// Runs git in one working directory. The audit needs only this shape, so a
/// test supplies scripted results instead of spawning processes.
typedef GitStep = Future<ProcessResult> Function(
  String workingDirectory,
  List<String> args,
);

/// What the audit concluded about one repository.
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

/// One repository's audit result.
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

/// Audits a fleet of checkouts: a published version must live on its branch.
class ReleaseAudit {
  ReleaseAudit({
    required this.root,
    http.Client? client,
    GitStep? git,
    void Function(String)? emit,
    this.registries = const <String>['https://pub.zuzu.dev', 'https://pub.dev'],
    this.registryTimeout = const Duration(seconds: 10),
  }) : client = client ?? http.Client(),
       _ownsClient = client == null,
       git = git ?? ((path, args) => processRun('git', args, path)),
       emit = emit ?? stdout.writeln;

  /// The directory holding the repository checkouts.
  final String root;

  /// The HTTP client the registry listings use; tests substitute a mock.
  final http.Client client;

  /// Runs a git command in a repository, ignoring its failure.
  final GitStep git;

  /// Where the report goes.
  final void Function(String) emit;

  /// The registries a version may live on, in lookup order.
  final List<String> registries;

  /// How long one registry listing may take before it counts as unreadable.
  final Duration registryTimeout;

  final bool _ownsClient;

  /// Parses and runs `release-audit`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'root',
        help: 'Directory holding the checkouts. Default: cwd.',
      )
      ..addOption(
        'branch',
        help: "The branch a clone gets. Default: each repo's origin/HEAD.",
      )
      ..addOption('only', help: 'Comma-separated repo name prefixes.')
      ..addOption(
        'skip',
        help: 'Comma-separated repo name prefixes outside the fleet.',
      )
      ..addFlag('no-fetch', negatable: false, help: 'Audit what is on disk.')
      ..addFlag('json', negatable: false, help: 'Print the findings as JSON.')
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      stderr.writeln('release-audit: ${error.message}');
      stderr.writeln(parser.usage);
      return 2;
    }
    if (args['help'] as bool) {
      emit(parser.usage);
      return 0;
    }

    final base = (args['root'] as String?) ?? root;
    if (!Directory(base).existsSync()) {
      stderr.writeln('release-audit: no such directory: $base');
      return 2;
    }
    final only = splitPrefixes(args['only'] as String?);
    final skip = splitPrefixes(args['skip'] as String?);
    final branchOption = args['branch'] as String?;
    final findings = <ReleaseFinding>[];

    for (final repo in candidateRepos(base)) {
      if (only.isNotEmpty && !only.any(repo.startsWith)) {
        continue;
      }
      if (skip.any(repo.startsWith)) {
        continue;
      }
      findings.add(
        await auditRepo(
          repo,
          base: base,
          branch: branchOption,
          fetch: !(args['no-fetch'] as bool),
        ),
      );
    }

    findings.sort((a, b) => a.repo.compareTo(b.repo));
    final failures = findings.where((f) => f.isFailure).toList();

    if (args['json'] as bool) {
      emit(
        jsonEncode(<String, Object?>{
          'root': base,
          'repos': findings.map((f) => f.toJson()).toList(),
          'failures': failures.length,
        }),
      );
    } else {
      emit(renderTable(findings));
      emit('');
      if (failures.isEmpty) {
        emit(
          'release-audit: every published version is on its branch '
          '(${findings.length} repos)',
        );
      } else {
        emit(
          'release-audit: ${failures.length} of ${findings.length} repos '
          'disagree with the registry',
        );
        for (final f in failures) {
          emit('  ${f.repo}: ${f.verdict.name} — ${f.detail ?? 'no detail'}');
        }
      }
    }

    return failures.isEmpty ? 0 : 1;
  }

  /// The checkouts under [base] that belong to the fleet.
  List<String> candidateRepos(String base) {
    final directory = Directory(base);
    if (!directory.existsSync()) {
      return const <String>[];
    }
    final names = <String>[];
    for (final entity in directory.listSync()) {
      if (entity is! Directory) {
        continue;
      }
      final name = p.basename(entity.path);
      if (!name.startsWith('zuraffa') && !name.startsWith('zorphy')) {
        continue;
      }
      if (!Directory(p.join(entity.path, '.git')).existsSync()) {
        continue;
      }
      names.add(name);
    }
    return names;
  }

  /// Audits one checkout.
  Future<ReleaseFinding> auditRepo(
    String repo, {
    String? base,
    String? branch,
    bool fetch = true,
  }) async {
    final path = p.join(base ?? root, repo);
    if (fetch) {
      await git(path, <String>['fetch', '-q', '--tags', 'origin']);
    }

    final branchName = branch ?? await _defaultBranch(path);
    if (branchName.isEmpty) {
      return ReleaseFinding(
        repo: repo,
        branch: '?',
        verdict: ReleaseVerdict.unreadable,
        detail: 'no branch checked out',
      );
    }
    final remoteRef = 'origin/$branchName';
    final remoteHead = await _text(path, <String>[
      'rev-parse',
      '--verify',
      remoteRef,
    ]);
    if (remoteHead.isEmpty) {
      return ReleaseFinding(
        repo: repo,
        branch: branchName,
        verdict: ReleaseVerdict.unreadable,
        detail: 'no $remoteRef',
      );
    }

    final described = await _branchPackage(path, remoteRef);
    if (described == null) {
      return ReleaseFinding(
        repo: repo,
        branch: branchName,
        verdict: ReleaseVerdict.notAPackage,
        detail: 'no publishable pubspec with a version on $remoteRef',
      );
    }
    final name = described.$1;
    final version = described.$2;

    final ahead = int.tryParse(
      await _text(path, <String>['rev-list', '--count', '$remoteRef..HEAD']),
    );
    final behind = int.tryParse(
      await _text(path, <String>['rev-list', '--count', 'HEAD..$remoteRef']),
    );

    final onRegistries = <String>[];
    final unreadable = <String>[];
    for (final registry in registries) {
      final lists = await _listsVersion(registry, name, version);
      if (lists == true) {
        onRegistries.add(registry);
      } else if (lists == null) {
        unreadable.add(registry);
      }
    }

    final tag = 'v$version';
    final tagCommit = await _text(path, <String>['rev-list', '-n', '1', tag]);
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

    final ReleaseVerdict verdict;
    String? detail;
    if (onRegistries.isEmpty && unreadable.isNotEmpty) {
      verdict = ReleaseVerdict.unreadable;
      detail = 'could not ask ${unreadable.join(', ')} about $name $version';
    } else if (onRegistries.isEmpty) {
      verdict = ReleaseVerdict.unpublished;
      detail = '$name $version is on no audited registry';
    } else if (!onBranch) {
      final what = tagCommit.isNotEmpty ? tag : releaseCommit.substring(0, 8);
      verdict = ReleaseVerdict.offBranch;
      detail =
          '$what is not an ancestor of $remoteRef — a clone of the branch '
          'cannot see the release (${onRegistries.join(', ')} has $version)';
    } else {
      verdict = ReleaseVerdict.ok;
    }

    return ReleaseFinding(
      repo: repo,
      branch: branchName,
      verdict: verdict,
      package: name,
      version: version,
      registries: onRegistries,
      ahead: ahead ?? 0,
      behind: behind ?? 0,
      releaseCommit: releaseCommit.isEmpty ? null : releaseCommit,
      detail: detail,
    );
  }

  /// Renders the findings as the report's table.
  String renderTable(List<ReleaseFinding> findings) {
    final buffer = StringBuffer()
      ..writeln(
        '${'REPO'.padRight(30)} ${'BRANCH'.padRight(8)} '
        '${'VERSION'.padRight(15)} ${'REGISTRY'.padRight(18)} '
        'AHEAD/BEHIND VERDICT',
      );
    for (final f in findings) {
      final where = f.registries.map(registryLabel).join(',');
      buffer.writeln(
        '${f.repo.padRight(30)} ${f.branch.padRight(8)} '
        '${(f.version ?? '-').padRight(15)} '
        '${(where.isEmpty ? '-' : where).padRight(18)} '
        '${'${f.ahead}/${f.behind}'.padRight(12)} ${f.verdict.name}',
      );
    }
    return buffer.toString().trimRight();
  }

  /// Releases the HTTP client when this instance created it.
  void close() {
    if (_ownsClient) {
      client.close();
    }
  }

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
