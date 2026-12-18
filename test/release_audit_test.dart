/// Tests for `release_audit.dart` — the `zci release-audit` subcommand.
library;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/release_audit.dart';

/// A git that answers from a table keyed by the joined arguments.
GitStep scriptedGit(Map<String, String> answers, {Map<String, int>? failures}) {
  return (String path, List<String> args) async {
    final key = args.join(' ');
    final code = failures?[key] ?? 0;
    return ProcessResult(0, code, answers[key] ?? '', '');
  };
}

/// A registry that lists `<package>: [versions]`.
http.Client registry(Map<String, List<String>> versions) {
  return MockClient((request) async {
    final name = request.url.pathSegments.last;
    final listed = versions[name];
    if (listed == null) {
      return http.Response('{"error":"package_not_found"}', 404);
    }
    return http.Response(
      '{"versions":[${listed.map((v) => '{"version":"$v"}').join(',')}]}',
      200,
    );
  });
}

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('release_audit_test');
    for (final repo in ['zuraffa_a', 'zuraffa_b']) {
      Directory(p.join(root.path, repo, '.git')).createSync(recursive: true);
    }
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  ReleaseAudit auditFor(
    Map<String, String> answers, {
    Map<String, int>? failures,
    Map<String, List<String>> versions = const {},
    List<String> registries = const ['https://pub.zuzu.dev'],
    void Function(String)? emit,
  }) {
    return ReleaseAudit(
      root: root.path,
      git: scriptedGit(answers, failures: failures),
      client: registry(versions),
      registries: registries,
      emit: emit ?? (_) {},
    );
  }

  test('a published version whose tag is on the branch is ok', () async {
    final audit = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 1.0.0\n',
        'rev-list --count origin/master..HEAD': '0',
        'rev-list --count HEAD..origin/master': '0',
        'rev-list -n 1 v1.0.0': 'deadbeef',
        'merge-base --is-ancestor deadbeef origin/master': '',
      },
      versions: {'zuraffa_a': ['1.0.0']},
    );

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.ok);
    expect(finding.package, 'zuraffa_a');
    expect(finding.version, '1.0.0');
    expect(finding.registries, ['https://pub.zuzu.dev']);
    expect(finding.isFailure, isFalse);
  });

  test('a published version whose commit is on no branch is offBranch', () async {
    // The zuraffa_ci 1.3.0 shape: the registry has it, the branch never did.
    final audit = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 1.0.0\n',
        'rev-list -n 1 v1.0.0': 'd720b60',
      },
      failures: {'merge-base --is-ancestor d720b60 origin/master': 1},
      versions: {'zuraffa_a': ['1.0.0']},
    );

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.offBranch);
    expect(finding.detail, contains('cannot see the release'));
    expect(finding.isFailure, isTrue);
  });

  test('an untagged release audits HEAD against the branch', () async {
    final audit = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 2.0.0\n',
        'rev-list -n 1 v2.0.0': '',
        'rev-parse HEAD': 'f00dfeed',
      },
      failures: {'merge-base --is-ancestor f00dfeed origin/master': 1},
      versions: {'zuraffa_a': ['2.0.0']},
    );

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.offBranch);
    expect(finding.releaseCommit, 'f00dfeed');
  });

  test('a version no registry lists is unpublished', () async {
    final audit = auditFor(<String, String>{
      'rev-parse --abbrev-ref HEAD': 'master',
      'rev-parse --verify origin/master': 'abc123',
      'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 3.0.0\n',
      'rev-list -n 1 v3.0.0': 'cafe',
      'merge-base --is-ancestor cafe origin/master': '',
    });

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.unpublished);
    expect(finding.registries, isEmpty);
  });

  test('a federated repo is audited through its first publishable member', () async {
    final audit = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml':
            'name: zuraffa_a_workspace\npublish_to: none\nversion: 9.9.9\n',
        'ls-tree -r --name-only origin/master -- packages':
            'packages/zuraffa_a/pubspec.yaml\n'
                'packages/zuraffa_a_workspace/pubspec.yaml\n'
                'packages/zuraffa_a/example/pubspec.yaml\n',
        'show origin/master:packages/zuraffa_a/pubspec.yaml':
            'name: zuraffa_a\nversion: 4.0.0\n',
        'show origin/master:packages/zuraffa_a_workspace/pubspec.yaml':
            'name: zuraffa_a_workspace\npublish_to: none\nversion: 9.9.9\n',
        'rev-list -n 1 v4.0.0': 'beef',
        'merge-base --is-ancestor beef origin/master': '',
      },
      versions: {'zuraffa_a': ['4.0.0']},
    );

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.ok);
    expect(finding.package, 'zuraffa_a');
    expect(finding.version, '4.0.0');
  });

  test('a repo with no publishable pubspec is not a package', () async {
    final audit = auditFor(<String, String>{
      'rev-parse --abbrev-ref HEAD': 'master',
      'rev-parse --verify origin/master': 'abc123',
      'show origin/master:pubspec.yaml': 'name: zuraffa_a\ndescription: none\n',
      'ls-tree -r --name-only origin/master -- packages': '',
    });

    final finding = await audit.auditRepo('zuraffa_a', fetch: false);

    expect(finding.verdict, ReleaseVerdict.notAPackage);
    expect(finding.isFailure, isFalse);
  });

  test('run exits 1 and names the failing repo, 0 when every repo is ok', () async {
    final lines = <String>[];
    final failing = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 5.0.0\n',
        'rev-list -n 1 v5.0.0': 'aaa',
      },
      failures: {'merge-base --is-ancestor aaa origin/master': 1},
      versions: {'zuraffa_a': ['5.0.0'], 'zuraffa_b': ['5.0.0']},
      emit: lines.add,
    );

    expect(await failing.run(<String>['--no-fetch', '--only', 'zuraffa_a']), 1);
    expect(lines.join('\n'), contains('offBranch'));
    expect(lines.join('\n'), contains('zuraffa_a'));

    final healthy = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 5.0.0\n',
        'rev-list -n 1 v5.0.0': 'aaa',
        'merge-base --is-ancestor aaa origin/master': '',
      },
      versions: {'zuraffa_a': ['5.0.0']},
      emit: lines.add,
    );

    expect(await healthy.run(<String>['--no-fetch', '--only', 'zuraffa_a']), 0);
  });

  test('--json prints one object per repo and the failure count', () async {
    final lines = <String>[];
    final audit = auditFor(
      <String, String>{
        'rev-parse --abbrev-ref HEAD': 'master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml': 'name: zuraffa_a\nversion: 6.0.0\n',
        'rev-list -n 1 v6.0.0': 'bbb',
      },
      failures: {'merge-base --is-ancestor bbb origin/master': 1},
      versions: {'zuraffa_a': ['6.0.0']},
      emit: lines.add,
    );

    await audit.run(<String>['--no-fetch', '--json', '--only', 'zuraffa_a']);

    final json = lines.join('\n');
    expect(json, contains('"repo":"zuraffa_a"'));
    expect(json, contains('"verdict":"offBranch"'));
    expect(json, contains('"failures":1'));
  });

  test('splitPrefixes trims and drops empties', () {
    expect(splitPrefixes(' a, b ,,'), ['a', 'b']);
    expect(splitPrefixes(null), isEmpty);
    expect(splitPrefixes('   '), isEmpty);
  });

  test('pubspec helpers read the fields the audit keys on', () {
    const pubspec = 'name: zuraffa_a\npublish_to: none\nversion: 7.0.0\n';
    expect(pubspecField(pubspec, 'name'), 'zuraffa_a');
    expect(pubspecField(pubspec, 'version'), '7.0.0');
    expect(pubspecField(pubspec, 'missing'), isNull);
    expect(unpublishable(pubspec), isTrue);
    expect(unpublishable('name: x\nversion: 1.0.0\n'), isFalse);
    expect(isMemberPubspec('packages/a/pubspec.yaml'), isTrue);
    expect(isMemberPubspec('packages/a/example/pubspec.yaml'), isFalse);
    expect(isMemberPubspec('pubspec.yaml'), isFalse);
  });
}
