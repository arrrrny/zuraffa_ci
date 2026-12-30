import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/reusable_workflows.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

const String sha = '5f934294b1b84426e102887a5ddad921f7cb7c99';
const String remoteUses =
    'arrrrny/zuraffa_ci/.github/workflows/reusable-flutter.yml@$sha';

void main() {
  late Directory repo;

  String hostRunner() => Platform.isMacOS
      ? 'macos-latest'
      : Platform.isWindows
      ? 'windows-latest'
      : 'ubuntu-latest';

  void write(String relative, String contents) {
    final file = File(p.join(repo.path, relative));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
  }

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_remote_');
    Process.runSync('git', <String>['-C', repo.path, 'init']);
  });

  tearDown(() => repo.deleteSync(recursive: true));

  group('ReusableWorkflowRef', () {
    test('parses owner/repo/path@ref into its parts', () {
      final ref = ReusableWorkflowRef.parse(remoteUses)!;
      expect(ref.owner, 'arrrrny');
      expect(ref.repo, 'zuraffa_ci');
      expect(ref.path, '.github/workflows/reusable-flutter.yml');
      expect(ref.ref, sha);
      expect(ref.key, remoteUses);
      expect(
        ref.rawUri.toString(),
        'https://raw.githubusercontent.com/arrrrny/zuraffa_ci/$sha/'
        '.github/workflows/reusable-flutter.yml',
      );
      expect(
        ref.apiUri.toString(),
        'https://api.github.com/repos/arrrrny/zuraffa_ci/contents/'
        '.github/workflows/reusable-flutter.yml?ref=$sha',
      );
    });

    test('a local path is not a remote reference', () {
      expect(ReusableWorkflowRef.parse('./.github/workflows/ci.yml'), isNull);
    });

    test('a two-segment action reference is not a reusable workflow', () {
      expect(ReusableWorkflowRef.parse('actions/checkout@v4'), isNull);
    });

    test('a reference without @ref is not a remote workflow call', () {
      expect(
        ReusableWorkflowRef.parse(
          'arrrrny/zuraffa_ci/.github/workflows/reusable-dart.yml',
        ),
        isNull,
      );
    });

    test('an empty ref is rejected', () {
      expect(
        ReusableWorkflowRef.parse(
          'arrrrny/zuraffa_ci/.github/workflows/reusable-dart.yml@',
        ),
        isNull,
      );
    });

    test('an empty owner or repo is rejected', () {
      expect(
        ReusableWorkflowRef.parse('/zuraffa_ci/.github/w.yml@$sha'),
        isNull,
      );
      expect(ReusableWorkflowRef.parse('arrrrny//.github/w.yml@$sha'), isNull);
    });

    test('a path traversal or empty/dot path segment is rejected', () {
      expect(ReusableWorkflowRef.parse('owner/repo/../secret@sha'), isNull);
      expect(
        ReusableWorkflowRef.parse(
          'owner/repo/.github/workflows/../../x.yml@sha',
        ),
        isNull,
      );
      expect(ReusableWorkflowRef.parse('owner/repo/a/../b.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('owner/repo/./x.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('owner/repo//x.yml@sha'), isNull);
    });

    test('a traversal or whitespace in owner, repo or ref is rejected', () {
      expect(ReusableWorkflowRef.parse('owner/./repo/x.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('owner/../repo/x.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('own er/repo/x.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('owner/re po/x.yml@sha'), isNull);
      expect(ReusableWorkflowRef.parse('owner/repo/x.yml@..'), isNull);
      expect(ReusableWorkflowRef.parse('owner/repo/x.yml@main branch'), isNull);
    });

    test('a deeper local path is still local, not a remote reference', () {
      expect(ReusableWorkflowRef.parse('./lib/src/x@ref'), isNull);
    });
  });

  group('WorkflowLoader remote expansion', () {
    const String callee = '''
on: [workflow_call]
jobs:
  analyze:
    runs-on: ubuntu-latest
    steps:
      - run: echo analyze
''';

    test('a SHA-pinned call is inlined into namespaced jobs', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      final workflow = WorkflowLoader(
        repo.path,
        remoteWorkflows: <String, String>{remoteUses: callee},
      ).loadForEvent('pull_request').single;
      expect(workflow.jobs.keys, <String>['ci__analyze']);
    });

    test('caller with: reaches the callee inputs', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
    with:
      who: world
''');
      const String calleeWithInput = r'''
on: [workflow_call]
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo "hello ${{ inputs.who }}"
''';
      final workflow = WorkflowLoader(
        repo.path,
        remoteWorkflows: <String, String>{remoteUses: calleeWithInput},
      ).loadForEvent('pull_request').single;
      expect(workflow.jobs['ci__greet']!.inputs['who'], 'world');
    });

    test('a callee needs chain is namespaced and the caller rewritten', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
  after:
    needs: ci
    runs-on: ubuntu-latest
    steps:
      - run: echo after
''');
      const String chained = '''
on: [workflow_call]
jobs:
  prep:
    runs-on: ubuntu-latest
    steps:
      - run: echo prep
  build:
    needs: prep
    runs-on: ubuntu-latest
    steps:
      - run: echo build
''';
      final workflow = WorkflowLoader(
        repo.path,
        remoteWorkflows: <String, String>{remoteUses: chained},
      ).loadForEvent('pull_request').single;
      expect(workflow.jobs['ci__build']!.needs, contains('ci__prep'));
      expect(
        workflow.jobs['after']!.needs,
        containsAll(<String>['ci__prep', 'ci__build']),
      );
      expect(workflow.jobs['after']!.needs, isNot(contains('ci')));
    });

    test('a remote cycle is a config error', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      const String selfCalling =
          '''
on: [workflow_call]
jobs:
  again:
    uses: $remoteUses
''';
      expect(
        () => WorkflowLoader(
          repo.path,
          remoteWorkflows: <String, String>{remoteUses: selfCalling},
        ).loadForEvent('pull_request'),
        throwsA(isA<CiConfigError>()),
      );
    });

    test('a remote chain deeper than five is a config error', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: arrrrny/zuraffa_ci/.github/workflows/level0.yml@$sha
''');
      final sources = <String, String>{};
      for (var level = 0; level < 6; level++) {
        final key = 'arrrrny/zuraffa_ci/.github/workflows/level$level.yml@$sha';
        sources[key] = level == 5
            ? '''
on: [workflow_call]
jobs:
  bottom:
    runs-on: ubuntu-latest
    steps:
      - run: echo bottom
'''
            : '''
on: [workflow_call]
jobs:
  next:
    uses: arrrrny/zuraffa_ci/.github/workflows/level${level + 1}.yml@$sha
''';
      }
      expect(
        () => WorkflowLoader(
          repo.path,
          remoteWorkflows: sources,
        ).loadForEvent('pull_request'),
        throwsA(isA<CiConfigError>()),
      );
    });

    test('an unfetched call is kept, named, and skipped by the plan', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      final workflow = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final job = workflow.jobs['ci']!;
      expect(job.unresolvedReusableWorkflow, remoteUses);
      final plan = PlanBuilder(includeMutationSweeps: false)
          .buildForWorkflow(workflow);
      expect(plan.jobs, isEmpty);
      expect(plan.notes.single, contains(remoteUses));
      expect(plan.notes.single, contains('not fetched'));
    });

    test('the plan builder keeps every skipped-workflow note', () {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      final workflow = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final builder = PlanBuilder(includeMutationSweeps: false);
      expect(builder.build(<CiWorkflow>[workflow]), isEmpty);
      expect(builder.notes.join('\n'), contains('ci.yml'));
      expect(builder.notes.join('\n'), contains(remoteUses));
    });

    test('a relative call inside a fetched remote workflow is named', () {
      // A relative reference inside a remote document belongs to the remote
      // repository, not to the caller's checkout: inlining the caller's file
      // of that name would run the wrong workflow.
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      write('.github/workflows/helper.yml', '''
on: [workflow_call]
jobs:
  wrong:
    runs-on: ubuntu-latest
    steps:
      - run: echo the caller's helper
''');
      const String remoteCaller = '''
on: [workflow_call]
jobs:
  nested:
    uses: ./.github/workflows/helper.yml
''';
      expect(
        () => WorkflowLoader(
          repo.path,
          remoteWorkflows: <String, String>{remoteUses: remoteCaller},
        ).loadForEvent('pull_request'),
        throwsA(
          isA<CiConfigError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('./.github/workflows/helper.yml'),
              contains(remoteUses),
            ),
          ),
        ),
      );
    });
  });

  group('resolveRemoteReusableWorkflows', () {
    const String refA = 'arrrrny/zuraffa_ci/.github/workflows/a.yml@$sha';
    const String refB = 'arrrrny/zuraffa_ci/.github/workflows/b.yml@$sha';
    const String refC = 'arrrrny/zuraffa_ci/.github/workflows/c.yml@$sha';

    String calls(String uses) =>
        'on: [workflow_call]\njobs:\n  call:\n    uses: $uses\n';

    test(
      'fetches each referenced workflow once and follows nested calls',
      () async {
        write('.github/workflows/ci.yaml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refA
''');
        final fetched = <String>[];
        final resolved = await resolveRemoteReusableWorkflows(
          repoRoot: repo.path,
          fetch: (ref) async {
            fetched.add(ref.key);
            return ref.key == refA ? calls(refB) : calls('actions/checkout@v4');
          },
        );
        expect(fetched, <String>[refA, refB]);
        expect(resolved.keys, unorderedEquals(<String>[refA, refB]));
      },
    );

    test('a remote cycle stops at one fetch per reference', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
''');
      final fetched = <String>[];
      await resolveRemoteReusableWorkflows(
        repoRoot: repo.path,
        fetch: (ref) async {
          fetched.add(ref.key);
          return ref.key == refA ? calls(refB) : calls(refA);
        },
      );
      expect(fetched, <String>[refA, refB]);
    });

    test(
      'a failed fetch is a named gap, and the rest still resolves',
      () async {
        write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refB
''');
        final gaps = <String>[];
        final resolved = await resolveRemoteReusableWorkflows(
          repoRoot: repo.path,
          fetch: (ref) async => ref.key == refA ? null : 'on: [workflow_call]\njobs:\n  ok:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n',
          onGap: gaps.add,
        );
        expect(resolved.keys, <String>[refB]);
        expect(gaps.single, contains(refA));
      },
    );

    test('nesting stops at the cap', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
''');
      final fetched = <String>[];
      await resolveRemoteReusableWorkflows(
        repoRoot: repo.path,
        maxNesting: 2,
        fetch: (ref) async {
          fetched.add(ref.key);
          return ref.key == refA ? calls(refB) : calls(refC);
        },
      );
      expect(fetched, <String>[refA, refB]);
    });

    const String leaf =
        'on: [workflow_call]\njobs:\n  ok:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n';

    test(
      'a non-timeout fetch error is a named gap and the rest still resolves',
      () async {
        write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refB
''');
        final gaps = <String>[];
        final resolved = await resolveRemoteReusableWorkflows(
          repoRoot: repo.path,
          fetch: (ref) async {
            if (ref.key == refA) throw SocketException('boom');
            return leaf;
          },
          onGap: gaps.add,
        );
        expect(resolved.keys, <String>[refB]);
        expect(gaps.single, contains(refA));
      },
    );

    test('fetches a batch concurrently, capped at maxConcurrent', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refB
  third:
    uses: $refC
''');
      var active = 0;
      var peak = 0;
      await resolveRemoteReusableWorkflows(
        repoRoot: repo.path,
        maxConcurrent: 2,
        fetch: (ref) async {
          active += 1;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          active -= 1;
          return leaf;
        },
      );
      expect(peak, 2);
    });

    test(
      'a nested call shared by two in-flight refs is fetched once',
      () async {
        write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refC
''');
        final fetched = <String>[];
        await resolveRemoteReusableWorkflows(
          repoRoot: repo.path,
          fetch: (ref) async {
            fetched.add(ref.key);
            return ref.key == refA ? calls(refC) : leaf;
          },
        );
        expect(fetched.where((key) => key == refC), hasLength(1));
      },
    );

    test('the overall deadline turns the rest into named gaps', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  first:
    uses: $refA
  second:
    uses: $refB
''');
      final gaps = <String>[];
      final stalled = Completer<void>();
      final resolved = await resolveRemoteReusableWorkflows(
        repoRoot: repo.path,
        maxConcurrent: 1,
        deadline: const Duration(milliseconds: 200),
        fetch: (ref) async {
          await stalled.future;
          return leaf;
        },
        onGap: gaps.add,
      );
      expect(resolved, isEmpty);
      expect(gaps, hasLength(2));
      expect(gaps.first, contains(refA));
      expect(gaps.last, contains(refB));
    });
  });

  group('fetchReusableWorkflow', () {
    test('reads the workflow at its pinned ref from raw', () async {
      Uri? requested;
      final client = MockClient((request) async {
        requested = request.url;
        return http.Response('the-yaml', 200);
      });
      final body = await fetchReusableWorkflow(
        ReusableWorkflowRef.parse(remoteUses)!,
        client: client,
        environment: <String, String>{},
        ghToken: () async => null,
      );
      expect(body, 'the-yaml');
      expect(requested, ReusableWorkflowRef.parse(remoteUses)!.rawUri);
    });

    test(
      'a UTF-8 em-dash in the body decodes cleanly without a charset header',
      () async {
        final client = MockClient(
          (request) async => http.Response.bytes(
            utf8.encode('workflow — name'),
            200,
            headers: const {'content-type': 'text/plain'},
          ),
        );
        final body = await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: client,
          environment: <String, String>{},
          ghToken: () async => null,
        );
        expect(body, 'workflow — name');
      },
    );

    test('malformed UTF-8 is replaced rather than throwing', () async {
      final client = MockClient(
        (request) async => http.Response.bytes(
          <int>[0x66, 0x6F, 0x6F, 0xFF, 0x62],
          200,
          headers: const {'content-type': 'text/plain'},
        ),
      );
      final body = await fetchReusableWorkflow(
        ReusableWorkflowRef.parse(remoteUses)!,
        client: client,
        environment: <String, String>{},
        ghToken: () async => null,
      );
      expect(body, isNotNull);
      expect(body, contains('\uFFFD'));
    });

    test(
      'falls back to the contents API when raw misses and a token exists',
      () async {
        final requests = <Uri>[];
        final client = MockClient((request) async {
          requests.add(request.url);
          if (request.url.host == 'raw.githubusercontent.com') {
            return http.Response('not found', 404);
          }
          expect(request.headers['Authorization'], 'Bearer tok');
          expect(request.headers['Accept'], 'application/vnd.github.raw');
          return http.Response('api-yaml', 200);
        });
        final body = await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: client,
          environment: <String, String>{},
          ghToken: () async => 'tok',
        );
        expect(body, 'api-yaml');
        expect(requests, hasLength(2));
        expect(requests.last.host, 'api.github.com');
      },
    );

    test('without a token a raw miss is null, not an error', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests += 1;
        return http.Response('not found', 404);
      });
      expect(
        await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: client,
          environment: <String, String>{},
          ghToken: () async => null,
        ),
        isNull,
      );
      expect(requests, 1);
    });

    test('a transport error is a null, not a crash', () async {
      final client = MockClient(
        (request) async => throw http.ClientException('offline'),
      );
      expect(
        await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: client,
          environment: <String, String>{},
        ),
        isNull,
      );
    });

    test('a caller-provided client is left open', () async {
      final tracking = _TrackingClient(
        MockClient((request) async => http.Response('the-yaml', 200)),
      );
      expect(
        await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: tracking,
          environment: <String, String>{},
        ),
        'the-yaml',
      );
      expect(tracking.closed, isFalse);
    });

    test('a slow answer inside the timeout still resolves', () async {
      final client = MockClient((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return http.Response('slow-yaml', 200);
      });
      expect(
        await fetchReusableWorkflow(
          ReusableWorkflowRef.parse(remoteUses)!,
          client: client,
          environment: <String, String>{},
        ),
        'slow-yaml',
      );
    });
  });

  group('local_ci end to end', () {
    test('a SHA-pinned caller runs the workflow fetched at its ref', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      final callee =
          '''
on: [workflow_call]
jobs:
  greet:
    runs-on: ${hostRunner()}
    steps:
      - run: echo expanded > remote-ran.txt
''';
      final rawUri = ReusableWorkflowRef.parse(remoteUses)!.rawUri;
      final code = await http.runWithClient(
        () => runLocalCi(<String>['--repo', repo.path, '--quiet']),
        () => MockClient((request) async {
          if (request.url == rawUri) return http.Response(callee, 200);
          return http.Response('not found', 404);
        }),
      );
      expect(code, 0);
      expect(
        File(p.join(repo.path, 'remote-ran.txt')).readAsStringSync().trim(),
        'expanded',
      );
    });

    test('--list never fetches a remote workflow', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      var requests = 0;
      final code = await http.runWithClient(
        () => runLocalCi(<String>['--repo', repo.path, '--list']),
        () => MockClient((request) async {
          requests += 1;
          return http.Response('not found', 404);
        }),
      );
      expect(code, 0);
      expect(requests, 0);
    });

    test('a fetch gap reaches stderr while the local job still runs', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  local:
    runs-on: ${hostRunner()}
    steps:
      - run: echo local > local-ran.txt
  ci:
    uses: $remoteUses
''');
      final captured = _CapturedStdout();
      addTearDown(captured.close);
      final code = await IOOverrides.runZoned(
        () => http.runWithClient(
          () => runLocalCi(<String>['--repo', repo.path, '--quiet']),
          () => MockClient(
            (request) async => throw http.ClientException('offline'),
          ),
        ),
        stderr: () => captured,
      );
      expect(code, 0);
      expect(captured.text, contains('reusable workflow could not be fetched'));
      expect(captured.text, contains(remoteUses));
      expect(File(p.join(repo.path, 'local-ran.txt')).existsSync(), isTrue);
    });

    test('the empty-plan error names the workflow file and the ref', () async {
      write('.github/workflows/ci.yml', '''
on: [pull_request]
jobs:
  ci:
    uses: $remoteUses
''');
      final captured = _CapturedStdout();
      addTearDown(captured.close);
      final code = await IOOverrides.runZoned(
        () => http.runWithClient(
          () => runLocalCi(<String>['--repo', repo.path, '--quiet']),
          () => MockClient(
            (request) async => throw http.ClientException('offline'),
          ),
        ),
        stderr: () => captured,
      );
      expect(code, 2);
      expect(captured.text, contains('the plan is empty'));
      expect(captured.text, contains('ci.yml'));
      expect(captured.text, contains(remoteUses));
    });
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

/// A client that records whether the engine closed it.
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
