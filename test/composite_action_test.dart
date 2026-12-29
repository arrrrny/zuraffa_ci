import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/actions.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory repo;
  late Directory runnerTemp;

  String hostRunner() => Platform.isMacOS
      ? 'macos-latest'
      : Platform.isWindows
      ? 'windows-latest'
      : 'ubuntu-latest';

  void write(String relative, String contents) {
    final file = File(p.join(repo.path, relative));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(
      contents.replaceAll('runs-on: ubuntu-latest', 'runs-on: ${hostRunner()}'),
    );
  }

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_comp_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_compt_');
    Process.runSync('git', <String>['-C', repo.path, 'init', '-q']);
    Directory(p.join(repo.path, 'sub')).createSync(recursive: true);
    write('.github/workflows/ci.yaml', r'''
name: composite
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: sub
    steps:
      - name: greet
        id: greet
        uses: ./.github/actions/greet
        with:
          who: world
      - name: read the composite output
        run: test "${{ steps.greet.outputs.greeted }}" = "hello world"
''');
    write('.github/actions/greet/action.yml', r'''
name: greet
inputs:
  who:
    default: nobody
outputs:
  greeted:
    value: ${{ steps.emit.outputs.value }}
runs:
  using: composite
  steps:
    - name: say hello
      id: emit
      shell: bash
      run: |
        echo "hello ${{ inputs.who }}" > action-output.txt
        echo "${{ github.action_path }}" > action-path.txt
        echo "value=hello ${{ inputs.who }}" >> "$GITHUB_OUTPUT"
''');
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  Future<List<JobResult>> run() async {
    final workflow = WorkflowLoader(repo.path).loadAll().single;
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);
    return LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      baseBranch: 'master',
      verbose: false,
    ).runPlan(plan);
  }

  test('a local action path cannot escape the repository', () {
    expect(
      () => loadCompositeAction(repo.path, './../outside-action'),
      throwsA(isA<CiConfigError>()),
    );
  });

  test('a local composite action runs with inputs and action_path', () async {
    final results = await run();

    expect(
      results.single.status,
      'PASS',
      reason: results.single.steps
          .map((step) => '${step.name}: ${step.exitCode}')
          .join(', '),
    );
    expect(
      File(p.join(repo.path, 'sub', 'action-output.txt'))
          .readAsStringSync()
          .trim(),
      'hello world',
      reason: 'the caller working-directory must be preserved',
    );
    expect(
      File(p.join(repo.path, 'sub', 'action-path.txt'))
          .readAsStringSync()
          .trim(),
      p.join(repo.path, '.github', 'actions', 'greet'),
    );
  });

  test('a composite cycle is a config error, exit 2', () async {
    write('.github/actions/loop/action.yml', r'''
name: loop
runs:
  using: composite
  steps:
    - uses: ./.github/actions/loop
''');
    write('.github/workflows/ci.yaml', r'''
name: composite
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: ./.github/actions/loop
  guard:
    runs-on: ubuntu-latest
    steps:
      - run: echo guard
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  test('nesting deeper than 5 is a config error, exit 2', () async {
    for (var level = 0; level <= 6; level++) {
      final next = level == 6
          ? '      - run: echo bottom\n'
          : '      - uses: ./.github/actions/level${level + 1}\n';
      write('.github/actions/level$level/action.yml', '''
name: level$level
runs:
  using: composite
  steps:
$next''');
    }
    write('.github/workflows/ci.yaml', r'''
name: composite
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: ./.github/actions/level0
  guard:
    runs-on: ubuntu-latest
    steps:
      - run: echo guard
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  test('a composite action invoked with a working-directory symlinked outside '
      'the workspace is a config error', () async {
    final outside = Directory.systemTemp.createTempSync('zuraffa_ci_outside_');
    addTearDown(() => outside.deleteSync(recursive: true));
    Link(p.join(repo.path, 'evil-cwd')).createSync(outside.path);
    write('.github/workflows/escape.yaml', r'''
name: escape
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: ./.github/actions/greet
        working-directory: evil-cwd
''');
    final workflow = WorkflowLoader(repo.path)
        .loadAll()
        .firstWhere((w) => w.name == 'escape');
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);

    await expectLater(
      LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
      ).runPlan(plan),
      throwsA(isA<CiConfigError>()),
      reason:
          'the composite action base working-directory resolves outside '
          'the workspace and must be rejected',
    );
  });

  group('loadCompositeAction', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('zuraffa_ci_action_');
      Directory(p.join(root.path, '.github/actions/x'))
          .createSync(recursive: true);
    });

    void writeAction(String contents) {
      File(p.join(root.path, '.github/actions/x/action.yml'))
          .writeAsStringSync(contents);
    }

    test('a runs node that is not a map is not a composite action', () {
      writeAction('name: x\nruns: not-a-map\n');

      expect(loadCompositeAction(root.path, './.github/actions/x'), isNull);
    });

    test('a scalar outputs entry is skipped, not a crash', () {
      writeAction('''
name: x
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
outputs:
  BAD: not-a-map
  GOOD:
    value: fine
''');

      final action = loadCompositeAction(root.path, './.github/actions/x')!;
      expect(action.outputs, <String, String>{'GOOD': 'fine'});
    });

    test('`uses: ./` loads a root action: the root is inside itself', () {
      // GitHub runs `uses: ./` when action.yml sits at the repository root;
      // `directory` normalizes to the root itself, which must not be read as
      // an escape.
      File(p.join(root.path, 'action.yml')).writeAsStringSync('''
name: root
runs:
  using: composite
  steps:
    - run: echo root
      shell: bash
''');

      final action = loadCompositeAction(root.path, './');

      expect(action, isNotNull);
      expect(p.normalize(action!.directory), p.normalize(root.path));
    });

    test(
      'a composite action reached through a symlink outside the repository is '
      'a config error',
      () {
        final outside = Directory.systemTemp.createTempSync(
          'zuraffa_ci_outside_',
        );
        addTearDown(() => outside.deleteSync(recursive: true));
        File(p.join(outside.path, 'action.yml')).writeAsStringSync('''
name: evil
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');
        Link(p.join(root.path, '.github/actions/evil'))
            .createSync(outside.path);

        expect(
          () => loadCompositeAction(root.path, './.github/actions/evil'),
          throwsA(isA<CiConfigError>()),
          reason:
              'the symlinked action directory resolves outside repoRoot '
              'and must be rejected before it is read',
        );
      },
    );

    test(
      'a composite action reached through an in-repo symlink still loads',
      () {
        Directory(p.join(root.path, '.github/actions/real'))
            .createSync(recursive: true);
        File(p.join(root.path, '.github/actions/real/action.yml'))
            .writeAsStringSync('''
name: real
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');
        Link(p.join(root.path, '.github/actions/alias'))
            .createSync(p.join(root.path, '.github/actions/real'));

        final action = loadCompositeAction(
          root.path,
          './.github/actions/alias',
        );

        expect(action, isNotNull);
        expect(
          action!.steps,
          isNotEmpty,
          reason: 'an in-repo symlink must load the action it points to',
        );
        expect(
          p.isWithin(root.path, action.directory),
          isTrue,
          reason: 'the loaded action directory stays inside the repository',
        );
      },
    );
  });

  group('a composite step env reaches the composite action steps', () {
    late Directory repo;
    late Directory runnerTemp;

    // The file-level `write` substitutes the runner, but it targets the
    // top-level repo; this group's workflow lives in its own repo, so it
    // substitutes here too (review nitpick: hardcoded `runs-on:`).
    void write(String relative, String contents) {
      final file = File(p.join(repo.path, relative));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        contents.replaceAll(
          'runs-on: ubuntu-latest',
          'runs-on: ${hostRunner()}',
        ),
      );
    }

    Future<List<JobResult>> runWorkflow() async {
      final workflow = WorkflowLoader(repo.path).loadAll().single;
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        hostOs: 'linux',
      ).buildForWorkflow(workflow);
      return LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
      ).runPlan(plan);
    }

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_comp_env_');
      runnerTemp = Directory.systemTemp.createTempSync(
        'zuraffa_ci_comp_env_t_',
      );
      Process.runSync('git', <String>['-C', repo.path, 'init', '-q']);
      write('.github/workflows/ci.yaml', r'''
name: composite env
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: run the composite
        id: call
        uses: ./.github/actions/cmp
        env:
          FROM_CALLER: from-caller
      - name: verify the caller env reached the composite
        run: grep -q "saw=from-caller" seen.txt
''');
      write('.github/actions/cmp/action.yml', r'''
name: cmp
runs:
  using: composite
  steps:
    - name: read the caller env
      id: inner
      shell: bash
      run: echo "saw=${{ env.FROM_CALLER }}" > seen.txt
''');
    });

    tearDown(() {
      repo.deleteSync(recursive: true);
      runnerTemp.deleteSync(recursive: true);
    });

    test('env on a uses: ./ step is visible inside the composite', () async {
      final results = await runWorkflow();
      expect(
        results.single.status,
        'PASS',
        reason: results.single.steps
            .map((s) => '${s.name}: ${s.exitCode} ${s.skippedReason ?? ''}')
            .join(' | '),
      );
    });
  });

  group('composite step outputs do not leak into the caller namespace', () {
    late Directory repo;
    late Directory runnerTemp;

    // The file-level `write` substitutes the runner, but it targets the
    // top-level repo; this group's workflow lives in its own repo, so it
    // substitutes here too (review nitpick: hardcoded `runs-on:`).
    void write(String relative, String contents) {
      final file = File(p.join(repo.path, relative));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        contents.replaceAll(
          'runs-on: ubuntu-latest',
          'runs-on: ${hostRunner()}',
        ),
      );
    }

    Future<List<JobResult>> runWorkflow() async {
      final workflow = WorkflowLoader(repo.path).loadAll().single;
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        hostOs: 'linux',
      ).buildForWorkflow(workflow);
      return LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
      ).runPlan(plan);
    }

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_comp_iso_');
      runnerTemp = Directory.systemTemp.createTempSync(
        'zuraffa_ci_comp_iso_t_',
      );
      Process.runSync('git', <String>['-C', repo.path, 'init', '-q']);
      write('.github/workflows/ci.yaml', r'''
name: composite isolation
on:
  pull_request:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: outer build step
        id: build
        run: |
          echo "result=caller-result" >> "$GITHUB_OUTPUT"
          echo "outer=outer-value" >> "$GITHUB_OUTPUT"
      - name: run the composite
        id: call
        uses: ./.github/actions/cmp
      - name: verify both namespaces
        run: |
          test "${{ steps.build.outputs.result }}" = "caller-result"
          test "${{ steps.build.outputs.outer }}" = "outer-value"
          test "${{ steps.call.outputs.result }}" = "internal-result"
''');
      write('.github/actions/cmp/action.yml', r'''
name: cmp
outputs:
  result:
    value: ${{ steps.build.outputs.result }}
runs:
  using: composite
  steps:
    - name: inner build
      id: build
      shell: bash
      run: echo "result=internal-result" >> "$GITHUB_OUTPUT"
''');
    });

    tearDown(() {
      repo.deleteSync(recursive: true);
      runnerTemp.deleteSync(recursive: true);
    });

    test('an internal step id does not overwrite the caller step outputs, '
        'while declared action.outputs still reach the caller', () async {
      final results = await runWorkflow();
      expect(
        results.single.status,
        'PASS',
        reason: results.single.steps
            .map((s) => '${s.name}: ${s.exitCode} ${s.skippedReason ?? ''}')
            .join(' | '),
      );
    });
  });
}
