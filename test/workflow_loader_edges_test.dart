import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// Edge cases of the workflow loader that the fixture-driven suite does not
/// reach: counters, truncation, advisory/if combination and the reusable
/// caller's rewritten needs.
void main() {
  late Directory repo;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_wfe_');
    Directory(p.join(repo.path, '.github', 'workflows'))
        .createSync(recursive: true);
    Process.runSync('git', <String>['-C', repo.path, 'init', '-q']);
  });

  tearDown(() => repo.deleteSync(recursive: true));

  void write(String name, String contents) =>
      File(p.join(repo.path, '.github', 'workflows', name))
          .writeAsStringSync(contents);

  CiWorkflow load([String file = 'w.yaml']) =>
      WorkflowLoader(repo.path)
          .loadAll()
          .firstWhere((workflow) => workflow.file == file);

  Future<ProcessResult> runCli() => Process.run(
    Platform.resolvedExecutable,
    <String>['run', 'bin/local_ci.dart', '--repo', repo.path, '--quiet'],
  );

  test('a reusable workflow path cannot escape the repository', () {
    write('w.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/../../outside.yaml
''');

    expect(() => load(), throwsA(isA<CiConfigError>()));
  });

  test('step indexes count every entry, including unnamed ones', () {
    write('w.yaml', '''
on: [pull_request]
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - {}
      - {}
      - {}
''');

    expect(load().jobs['a']!.steps.map((step) => step.name), <String>[
      'step 1',
      'step 2',
      'step 3',
    ]);
  });

  test('a long first command line is truncated to 60 chars for the name', () {
    final line = 'echo ${'x' * 80}';
    write('w.yaml', '''
on: [pull_request]
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - run: $line
''');

    final name = load().jobs['a']!.steps.single.name;
    expect(name, '${line.substring(0, 60)}…');
    expect(name.length, 61);
  });

  test('job timeout-minutes is read', () {
    write('w.yaml', '''
on: [pull_request]
jobs:
  a:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - run: echo hi
''');

    expect(load().jobs['a']!.timeoutMinutes, 15);
  });

  test('job-level continue-on-error is kept verbatim', () {
    write('w.yaml', '''
on: [pull_request]
jobs:
  a:
    runs-on: ubuntu-latest
    continue-on-error: true
    steps:
      - run: echo hi
''');

    expect(load().jobs['a']!.continueOnError, 'true');
  });

  test('a reusable caller keeps its if and advisory, combined', () {
    write('caller.yaml', r'''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    if: ${{ always() }}
    continue-on-error: true
''');
    write('callee.yml', r'''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    if: ${{ success() }}
    continue-on-error: false
    steps:
      - run: echo hi
''');

    final job = load('caller.yaml').jobs['call__inner']!;
    expect(job.ifCondition, r'${{ always() && success() }}');
    expect(job.continueOnError, r'${{ true || false }}');
  });

  test('a job needing a reusable caller depends on every inlined job', () {
    write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
  after:
    needs: [call]
    runs-on: ubuntu-latest
    steps:
      - run: echo after
''');
    write('callee.yml', '''
on: [workflow_call]
jobs:
  a:
    runs-on: ubuntu-latest
    steps: [{run: echo a}]
  b:
    needs: [a]
    runs-on: ubuntu-latest
    steps: [{run: echo b}]
''');

    final jobs = load('caller.yaml').jobs;
    expect(jobs['after']!.needs, containsAll(<String>['call__a', 'call__b']));
    expect(jobs['after']!.needs, isNot(contains('call')));
  });

  test('an unsupported local uses: path is named', () async {
    write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./actions/checkout
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  test('a local uses: outside .github/workflows is refused, even if it exists', () {
    // The prefix check is on the exact `.github/workflows/` spelling: a sibling
    // directory whose name merely looks like it must not be accepted.
    File(p.join(repo.path, '.github*workflows', 'callee.yml'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps: [{run: echo hi}]
''');
    write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github*workflows/callee.yml
''');

    expect(
      () => load('caller.yaml'),
      throwsA(
        isA<CiConfigError>().having(
          (error) => error.message,
          'message',
          contains('only supported for .github/workflows'),
        ),
      ),
    );
  });

  test('reusable workflow nesting is bounded at five and names the chain', () {
    write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/c1.yml
''');
    for (var i = 1; i <= 5; i++) {
      write('c$i.yml', '''
on: [workflow_call]
jobs:
  call:
    uses: ./.github/workflows/c${i + 1}.yml
''');
    }
    write('c6.yml', '''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps: [{run: echo hi}]
''');

    expect(
      () => load('caller.yaml'),
      throwsA(
        isA<CiConfigError>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('nesting exceeds 5'),
            contains(' -> '),
            contains('c6.yml'),
          ),
        ),
      ),
    );
  });

  test(
    'a reusable caller matrix expands one inlined set per combination',
    () async {
      write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: [3.5, 3.6]
    with:
      who: \${{ matrix.sdk }}
''');
      write('callee.yml', '''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
''');

      final workflow = load('caller.yaml');
      expect(
        workflow.jobs.keys,
        containsAll(<String>['call__sdk-3.5__inner', 'call__sdk-3.6__inner']),
      );
      expect(workflow.jobs['call__sdk-3.5__inner']!.inputs['who'], '3.5');
      expect(workflow.jobs['call__sdk-3.6__inner']!.inputs['who'], '3.6');

      final result = await runCli();
      expect(result.stderr, isNot(contains('GAP-REUSABLE-CALLER-STRATEGY')));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a caller matrix dimension that is not a list warns and runs once',
    () async {
      write('caller.yaml', """
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: 3.5
""");
      write('callee.yml', """
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
""");

      final workflow = load('caller.yaml');
      expect(workflow.jobs.keys, contains('call__inner'));

      final result = await runCli();
      expect(result.stderr, contains('GAP-REUSABLE-CALLER-STRATEGY'));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('a caller matrix expression value warns and runs once', () async {
    write('caller.yaml', """
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: ['\${{ env.SDK }}']
""");
    write('callee.yml', """
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
""");

    final workflow = load('caller.yaml');
    expect(workflow.jobs.keys, contains('call__inner'));

    final result = await runCli();
    expect(result.stderr, contains('GAP-REUSABLE-CALLER-STRATEGY'));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test(
    'a matrix combination slug folds unsafe characters and joins with dashes',
    () async {
      write('caller.yaml', """
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: ['3.5+meta']
        os: [linux]
""");
      write('callee.yml', """
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
""");

      final workflow = load('caller.yaml');
      expect(
        workflow.jobs.keys,
        contains('call__sdk-3.5_meta-os-linux__inner'),
      );
    },
  );

  test(
    'a non-list caller matrix dimension names the exact gap marker',
    () async {
      // The marker is a stable operator-facing token: a one-character drift in
      // it (the `-` separators) is invisible to a `contains` on a substring
      // that never spans one, so the whole token is asserted.
      write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: 3.5
''');
      write('callee.yml', '''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
''');

      final result = await runCli();
      expect(result.stderr, contains('GAP-REUSABLE-CALLER-STRATEGY'));
      expect(result.stderr, contains('matrix.sdk is not a list'));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'an expression caller matrix value names the exact gap marker',
    () async {
      write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        sdk: ['\${{ github.event.number }}']
''');
      write('callee.yml', '''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
''');

      final result = await runCli();
      expect(result.stderr, contains('GAP-REUSABLE-CALLER-STRATEGY'));
      expect(result.stderr, contains('an expression matrix value'));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('a matrix combination keeps its punctuation in the job id', () {
    // The slug is the id suffix: every allowed character must survive
    // verbatim, and the entries must be joined by one `-`. 'Linux' carries an
    // uppercase letter that is not A/Z and 'beta' a lowercase one that is
    // not a/z, so a narrowed character class renames the job.
    write('caller.yaml', '''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    strategy:
      matrix:
        os: [Linux]
        sdk: [beta]
''');
    write('callee.yml', '''
on: [workflow_call]
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
''');

    expect(
      load('caller.yaml').jobs.keys,
      contains('call__os-Linux-sdk-beta__inner'),
    );
  });
}
