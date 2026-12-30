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

part 'release_audit/models.dart';
part 'release_audit/git_and_registry.dart';

/// Runs git in one working directory. The audit needs only this shape, so a
/// test supplies scripted results instead of spawning processes.
typedef GitStep = Future<ProcessResult> Function(
  String workingDirectory,
  List<String> args,
);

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
}
