/// Tests for `release_audit.dart` — the `zci release-audit` subcommand.
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/release_audit.dart';

/// A git that answers from a table keyed by the joined arguments.
GitStep scriptedGit(
  Map<String, String> answers, {
  Map<String, int>? failures,
  List<String>? calls,
}) {
  return (String path, List<String> args) async {
    final key = args.join(' ');
    calls?.add('$path::$key');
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

  /// The scripted answers of a healthy checkout whose clone gets `master`.
  Map<String, String> masterAnswers({
    String name = 'zuraffa_a',
    String version = '1.0.0',
    String tagCommit = 'deadbeef',
  }) => <String, String>{
    'rev-parse --abbrev-ref origin/HEAD': 'origin/master',
    'rev-parse --verify origin/master': 'abc123',
    'show origin/master:pubspec.yaml': 'name: $name\nversion: $version\n',
    'rev-list --count origin/master..HEAD': '0',
    'rev-list --count HEAD..origin/master': '0',
    'rev-list -n 1 v$version': tagCommit,
    'merge-base --is-ancestor $tagCommit origin/master': '',
  };

  ReleaseAudit auditFor(
    Map<String, String> answers, {
    Map<String, int>? failures,
    http.Client? client,
    Map<String, List<String>> versions = const {},
    List<String> registries = const ['https://pub.zuzu.dev'],
    Duration registryTimeout = const Duration(seconds: 10),
    void Function(String)? emit,
    List<String>? calls,
  }) {
    return ReleaseAudit(
      root: root.path,
      git: scriptedGit(answers, failures: failures, calls: calls),
      client: client ?? registry(versions),
      registries: registries,
      registryTimeout: registryTimeout,
      emit: emit ?? (_) {},
    );
  }

  group('auditRepo', () {
    test('a published version whose tag is on the branch is ok', () async {
      final audit = auditFor(
        masterAnswers(),
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.ok);
      expect(finding.branch, 'master');
      expect(finding.package, 'zuraffa_a');
      expect(finding.version, '1.0.0');
      expect(finding.registries, ['https://pub.zuzu.dev']);
      expect(finding.ahead, 0);
      expect(finding.behind, 0);
      expect(finding.releaseCommit, 'deadbeef');
      expect(finding.isFailure, isFalse);
    });

    test('a published version whose commit is on no branch is offBranch', () async {
      // The zuraffa_ci 1.3.0 shape: the registry has it, the branch never did.
      final audit = auditFor(
        masterAnswers(tagCommit: 'd720b60'),
        failures: {'merge-base --is-ancestor d720b60 origin/master': 1},
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.offBranch);
      expect(finding.detail, contains('cannot see the release'));
      expect(finding.detail, contains('v1.0.0'));
      expect(finding.isFailure, isTrue);
    });

    test('an untagged release audits HEAD against the branch', () async {
      final audit = auditFor(
        <String, String>{
          ...masterAnswers(tagCommit: ''),
          'rev-parse HEAD': 'f00dfeed',
        },
        failures: {'merge-base --is-ancestor f00dfeed origin/master': 1},
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.offBranch);
      expect(finding.releaseCommit, 'f00dfeed');
      expect(finding.detail, contains('f00dfeed'));
    });

    test('a version no registry lists is unpublished', () async {
      final audit = auditFor(masterAnswers());

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unpublished);
      expect(finding.registries, isEmpty);
      expect(finding.detail, contains('on no audited registry'));
    });

    test(
      'a registry that lists other versions does not count as published',
      () async {
        final audit = auditFor(
          masterAnswers(),
          versions: {
            'zuraffa_a': ['0.9.0'],
          },
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.verdict, ReleaseVerdict.unpublished);
      },
    );

    test(
      'a federated repo is audited through its first publishable member',
      () async {
        final audit = auditFor(
          <String, String>{
            'rev-parse --abbrev-ref origin/HEAD': 'origin/master',
            'rev-parse --verify origin/master': 'abc123',
            'show origin/master:pubspec.yaml':
                'name: zuraffa_a_workspace\npublish_to: none\nversion: 9.9.9\n',
            'ls-tree -r --name-only origin/master -- packages':
                'packages/zuraffa_0missing/pubspec.yaml\n'
                'packages/zuraffa_0private/pubspec.yaml\n'
                'packages/zuraffa_a/pubspec.yaml\n'
                'packages/zuraffa_a/example/pubspec.yaml\n',
            'show origin/master:packages/zuraffa_0private/pubspec.yaml':
                'name: zuraffa_private\npublish_to: none\nversion: 9.9.9\n',
            'show origin/master:packages/zuraffa_a/pubspec.yaml':
                'name: zuraffa_a\nversion: 4.0.0\n',
            'rev-list -n 1 v4.0.0': 'beef',
            'merge-base --is-ancestor beef origin/master': '',
          },
          versions: {
            'zuraffa_a': ['4.0.0'],
          },
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.verdict, ReleaseVerdict.ok);
        expect(finding.package, 'zuraffa_a');
        expect(finding.version, '4.0.0');
      },
    );

    test('a repo with no publishable pubspec is not a package', () async {
      final audit = auditFor(<String, String>{
        'rev-parse --abbrev-ref origin/HEAD': 'origin/master',
        'rev-parse --verify origin/master': 'abc123',
        'show origin/master:pubspec.yaml':
            'name: zuraffa_a\ndescription: none\n',
        'ls-tree -r --name-only origin/master -- packages': '',
      });

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.notAPackage);
      expect(finding.detail, contains('no publishable pubspec'));
      expect(finding.isFailure, isFalse);
    });

    test('a checkout with no branch is unreadable', () async {
      final audit = auditFor(const <String, String>{});

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
      expect(finding.branch, '?');
      expect(finding.detail, 'no branch checked out');
    });

    test('a branch with no origin ref is unreadable', () async {
      final audit = auditFor(<String, String>{
        'rev-parse --abbrev-ref origin/HEAD': 'origin/master',
      });

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
      expect(finding.detail, 'no origin/master');
    });

    test('origin/HEAD names the branch, with HEAD as the fallback', () async {
      final audit = auditFor(
        <String, String>{
          'rev-parse --abbrev-ref origin/HEAD': 'HEAD',
          'rev-parse --abbrev-ref HEAD': 'feature',
          'rev-parse --verify origin/feature': 'abc123',
          'show origin/feature:pubspec.yaml':
              'name: zuraffa_a\nversion: 1.0.0\n',
          'rev-list -n 1 v1.0.0': 'deadbeef',
          'merge-base --is-ancestor deadbeef origin/feature': '',
        },
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.branch, 'feature');
      expect(finding.verdict, ReleaseVerdict.ok);
    });

    test('an explicit branch is audited instead of origin/HEAD', () async {
      final audit = auditFor(
        <String, String>{
          'rev-parse --verify origin/develop': 'abc123',
          'show origin/develop:pubspec.yaml':
              'name: zuraffa_a\nversion: 1.0.0\n',
          'rev-list -n 1 v1.0.0': 'deadbeef',
          'merge-base --is-ancestor deadbeef origin/develop': '',
        },
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo(
        'zuraffa_a',
        branch: 'develop',
        fetch: false,
      );

      expect(finding.branch, 'develop');
      expect(finding.verdict, ReleaseVerdict.ok);
    });

    test('a default audit fetches origin tags first', () async {
      final calls = <String>[];
      final audit = auditFor(
        masterAnswers(),
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
        calls: calls,
      );

      await audit.auditRepo('zuraffa_a');

      expect(calls.first, '${root.path}/zuraffa_a::fetch -q --tags origin');
    });

    test('ahead and behind fall back to 0 when git answers garbage', () async {
      final audit = auditFor(
        <String, String>{
          ...masterAnswers(),
          'rev-list --count origin/master..HEAD': '12',
          'rev-list --count HEAD..origin/master': 'nope',
        },
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.ahead, 12);
      expect(finding.behind, 0);
    });

    test('a registry outage is unreadable, never unpublished', () async {
      final audit = auditFor(
        masterAnswers(),
        client: MockClient((_) async => throw http.ClientException('offline')),
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
      expect(finding.detail, contains('could not ask'));
    });

    test('a registry that answers 500 is unreadable', () async {
      final audit = auditFor(
        masterAnswers(),
        client: MockClient((_) async => http.Response('boom', 500)),
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
    });

    test('a 200 body that is no package listing is unreadable', () async {
      final audit = auditFor(
        masterAnswers(),
        client: MockClient((_) async => http.Response('[1,2,3]', 200)),
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
    });

    test(
      'a listing without a versions array does not count as published',
      () async {
        final audit = auditFor(
          masterAnswers(),
          client: MockClient(
            (_) async => http.Response('{"versions":"x"}', 200),
          ),
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.verdict, ReleaseVerdict.unpublished);
      },
    );

    test('non-map entries and non-string versions are ignored', () async {
      final audit = auditFor(
        masterAnswers(),
        client: MockClient(
          (_) async => http.Response(
            '{"versions":[1,{"version":2},{"version":"1.0.0"}]}',
            200,
          ),
        ),
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.ok);
    });

    test('a registry that never answers times out as unreadable', () async {
      final audit = auditFor(
        masterAnswers(),
        registryTimeout: const Duration(milliseconds: 5),
        client: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return http.Response('{"versions":[{"version":"1.0.0"}]}', 200);
        }),
      );

      final finding = await audit.auditRepo('zuraffa_a', fetch: false);

      expect(finding.verdict, ReleaseVerdict.unreadable);
    });

    test(
      'a registry that lists the version wins over one that errored',
      () async {
        final audit = auditFor(
          masterAnswers(),
          registries: const ['https://down.example', 'https://pub.zuzu.dev'],
          client: MockClient((request) async {
            if (request.url.host == 'down.example') {
              throw http.ClientException('offline');
            }
            return http.Response('{"versions":[{"version":"1.0.0"}]}', 200);
          }),
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.verdict, ReleaseVerdict.ok);
        expect(finding.registries, ['https://pub.zuzu.dev']);
      },
    );
  });

  group('run', () {
    test(
      'exits 1 and names the failing repo, 0 when every repo is ok',
      () async {
        final lines = <String>[];
        final failing = auditFor(
          masterAnswers(version: '5.0.0', tagCommit: 'aaa'),
          failures: {'merge-base --is-ancestor aaa origin/master': 1},
          versions: {
            'zuraffa_a': ['5.0.0'],
            'zuraffa_b': ['5.0.0'],
          },
          emit: lines.add,
        );

        expect(
          await failing.run(<String>['--no-fetch', '--only', 'zuraffa_a']),
          1,
        );
        expect(lines.join('\n'), contains('offBranch'));
        expect(lines.join('\n'), contains('zuraffa_a'));
        expect(lines.join('\n'), contains('zuzu.dev'));

        final healthy = auditFor(
          masterAnswers(version: '5.0.0', tagCommit: 'aaa'),
          versions: {
            'zuraffa_a': ['5.0.0'],
          },
          emit: lines.add,
        );

        expect(
          await healthy.run(<String>['--no-fetch', '--only', 'zuraffa_a']),
          0,
        );
        expect(
          lines.join('\n'),
          contains('every published version is on its branch'),
        );
      },
    );

    test('--json prints one object per repo and the failure count', () async {
      final lines = <String>[];
      final audit = auditFor(
        masterAnswers(version: '6.0.0', tagCommit: 'bbb'),
        failures: {'merge-base --is-ancestor bbb origin/master': 1},
        versions: {
          'zuraffa_a': ['6.0.0'],
        },
        emit: lines.add,
      );

      await audit.run(<String>['--no-fetch', '--json', '--only', 'zuraffa_a']);

      final json = lines.join('\n');
      expect(json, contains('"repo":"zuraffa_a"'));
      expect(json, contains('"verdict":"offBranch"'));
      expect(json, contains('"failures":1'));
    });

    test('a usage error exits 2 and prints the parser usage', () async {
      final err = _CapturedStdout();
      addTearDown(err.close);
      final audit = auditFor(const <String, String>{});

      final code = await IOOverrides.runZoned(
        () => audit.run(<String>['--bogus']),
        stderr: () => err,
      );

      expect(code, 2);
      expect(err.text, contains('release-audit:'));
      expect(err.text, contains('--root'));
    });

    test('--help exits 0 through the default emit', () async {
      final out = _CapturedStdout();
      addTearDown(out.close);

      final code = await IOOverrides.runZoned(() async {
        final audit = ReleaseAudit(root: root.path);
        try {
          return await audit.run(<String>['--help']);
        } finally {
          audit.close();
        }
      }, stdout: () => out);

      expect(code, 0);
      expect(out.text, contains('--root'));
    });

    test('a --root that does not exist is a configuration error', () async {
      final err = _CapturedStdout();
      addTearDown(err.close);
      final audit = auditFor(const <String, String>{});

      final code = await IOOverrides.runZoned(
        () => audit.run(<String>['--root', p.join(root.path, 'missing')]),
        stderr: () => err,
      );

      expect(code, 2);
      expect(err.text, contains('no such directory'));
    });

    test('--only and --skip can filter every checkout away', () async {
      final lines = <String>[];
      final audit = auditFor(const <String, String>{}, emit: lines.add);

      final code = await audit.run(<String>[
        '--no-fetch',
        '--only',
        'zuraffa_a',
        '--skip',
        'zuraffa_a',
      ]);

      expect(code, 0);
      expect(lines.join('\n'), contains('(0 repos)'));
    });
  });

  group('defaults', () {
    test(
      'the default git is a real git; a non-repo reads as unreadable',
      () async {
        final audit = ReleaseAudit(root: root.path);
        try {
          final finding = await audit.auditRepo('zuraffa_a', fetch: false);
          expect(finding.verdict, ReleaseVerdict.unreadable);
        } finally {
          audit.close();
        }
      },
    );

    test('close releases only the client the audit created', () {
      final injected = _TrackingClient(
        MockClient((_) async => http.Response('{}', 200)),
      );
      final audit = ReleaseAudit(
        root: root.path,
        client: injected,
        git: scriptedGit(const <String, String>{}),
        emit: (_) {},
      );

      audit.close();
      expect(injected.closed, isFalse);

      final owned = ReleaseAudit(root: root.path);
      owned.close();
    });
  });

  group('helpers', () {
    test('splitPrefixes trims and drops empties', () {
      expect(splitPrefixes(' a, b ,,'), ['a', 'b']);
      expect(splitPrefixes(null), isEmpty);
      expect(splitPrefixes('   '), isEmpty);
    });

    test('pubspec helpers read YAML the way a pubspec is written', () {
      expect(pubspecField('version: "1.2.3"\n', 'version'), '1.2.3');
      expect(pubspecField('version: 1.2.3 # shipped\n', 'version'), '1.2.3');
      expect(pubspecField('name: x\n', 'missing'), isNull);
      expect(pubspecField('not: [valid', 'name'), isNull);
      expect(pubspecField('just a scalar', 'name'), isNull);
      expect(unpublishable('publish_to: "none"\n'), isTrue);
      expect(unpublishable('publish_to: none\n'), isTrue);
      expect(unpublishable('name: x\nversion: 1.0.0\n'), isFalse);
      expect(isMemberPubspec('packages/a/pubspec.yaml'), isTrue);
      expect(isMemberPubspec('packages/a/example/pubspec.yaml'), isFalse);
      expect(isMemberPubspec('pubspec.yaml'), isFalse);
    });

    test('registryLabel keeps pub.dev readable', () {
      expect(registryLabel('https://pub.zuzu.dev'), 'zuzu.dev');
      expect(registryLabel('https://pub.dev'), 'pub.dev');
      expect(registryLabel('https://example.com'), 'example.com');
    });
  });

  group('issue 302 fixes', () {
    test('candidateRepos discovers a git worktree whose .git is a file', () {
      Directory(p.join(root.path, 'zuraffa_wt')).createSync();
      File(p.join(root.path, 'zuraffa_wt', '.git')).createSync();
      Directory(p.join(root.path, 'zuraffa_nogit')).createSync();

      final audit = auditFor(const <String, String>{});
      final repos = audit.candidateRepos(root.path);

      expect(repos, contains('zuraffa_wt'));
      expect(repos, isNot(contains('zuraffa_nogit')));
    });

    test('a failed git fetch is unreadable, not a stale audit', () async {
      final audit = auditFor(
        masterAnswers(),
        failures: {'fetch -q --tags origin': 1},
        versions: {
          'zuraffa_a': ['1.0.0'],
        },
      );

      final finding = await audit.auditRepo('zuraffa_a');

      expect(finding.verdict, ReleaseVerdict.unreadable);
      expect(finding.detail, contains('git fetch failed (exit 1)'));
    });

    test(
      'a federated repo fails and names the member that is not published',
      () async {
        final audit = auditFor(
          <String, String>{
            'rev-parse --abbrev-ref origin/HEAD': 'origin/master',
            'rev-parse --verify origin/master': 'abc123',
            'show origin/master:pubspec.yaml':
                'name: zuraffa_ws\npublish_to: none\nversion: 0.0.1\n',
            'ls-tree -r --name-only origin/master -- packages':
                'packages/a/pubspec.yaml\npackages/b/pubspec.yaml\n',
            'show origin/master:packages/a/pubspec.yaml':
                'name: zuraffa_a\nversion: 1.0.0\n',
            'show origin/master:packages/b/pubspec.yaml':
                'name: zuraffa_b\nversion: 2.0.0\n',
            'rev-list -n 1 v1.0.0': 'aaa',
            'merge-base --is-ancestor aaa origin/master': '',
            'rev-list -n 1 v2.0.0': 'bbb',
            'merge-base --is-ancestor bbb origin/master': '',
          },
          versions: {
            'zuraffa_a': ['1.0.0'],
          },
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.isFailure, isTrue);
        expect(finding.detail, contains('packages/b'));
        // The aggregate finding's identity fields must describe the failing
        // member, not the OK first member (review finding on #395).
        expect(finding.package, 'zuraffa_b');
        expect(finding.version, '2.0.0');
        expect(finding.registries, isEmpty);
      },
    );

    test(
      'an untagged published version on the branch is not reported ok',
      () async {
        final audit = auditFor(
          <String, String>{
            ...masterAnswers(tagCommit: ''),
            'rev-parse HEAD': 'f00dfeed',
            'merge-base --is-ancestor f00dfeed origin/master': '',
          },
          versions: {
            'zuraffa_a': ['1.0.0'],
          },
        );

        final finding = await audit.auditRepo('zuraffa_a', fetch: false);

        expect(finding.verdict, ReleaseVerdict.unreadable);
        expect(finding.detail, contains('missing tag'));
        expect(
          finding.detail,
          contains('cannot confirm which commit was published'),
        );
      },
    );
  });
}

/// A [Stdout] that records what the CLI writes, so a test can assert on
/// stderr without spawning a subprocess.
class _CapturedStdout implements Stdout {
  final StringBuffer _buffer = StringBuffer();

  String get text => _buffer.toString();

  @override
  Encoding encoding = utf8;

  @override
  String lineTerminator = '\n';

  @override
  Future<void> get done => Future<void>.value();

  @override
  void add(List<int> data) => _buffer.write(utf8.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.forEach((chunk) => _buffer.write(utf8.decode(chunk)));
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> flush() async {}

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  bool get hasTerminal => false;

  @override
  int get terminalColumns => throw StdoutException('not a terminal');

  @override
  int get terminalLines => throw StdoutException('not a terminal');

  @override
  bool get supportsAnsiEscapes => false;

  @override
  IOSink get nonBlocking => throw UnsupportedError('not needed in a test');
}

/// A client that records whether the audit closed it.
class _TrackingClient extends http.BaseClient {
  _TrackingClient(this._inner);

  final http.Client _inner;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() => closed = true;
}
