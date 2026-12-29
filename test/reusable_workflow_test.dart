import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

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
    file.writeAsStringSync(
      contents.replaceAll('runs-on: ubuntu-latest', 'runs-on: ${hostRunner()}'),
    );
  }

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_reuse_');
    Process.runSync('git', <String>['-C', repo.path, 'init']);
  });

  tearDown(() => repo.deleteSync(recursive: true));

  test(
    'a local reusable workflow runs with inputs and blocks its caller',
    () async {
      write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    with:
      who: world
  after:
    needs: call
    runs-on: ubuntu-latest
    steps:
      - run: test -f callee-ran.txt && touch after-ran.txt
''');
      write('.github/workflows/callee.yml', r'''
name: callee
on:
  workflow_call:
    inputs:
      who:
        type: string
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo "hello ${{ inputs.who }}" > callee-ran.txt
''');

      expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
      expect(
        File(p.join(repo.path, 'callee-ran.txt')).readAsStringSync().trim(),
        'hello world',
      );
      expect(
        File(p.join(repo.path, 'after-ran.txt')).existsSync(),
        isTrue,
        reason: 'the caller job must wait for the reusable workflow',
      );
    },
  );

  test(
    'a workflow_call input default applies when the caller omits it',
    () async {
      write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
''');
      write('.github/workflows/callee.yml', r'''
name: callee
on:
  workflow_call:
    inputs:
      manifest-profile:
        type: string
        default: ecosystem-flutter
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: test -n "${{ inputs.manifest-profile }}" && echo "${{ inputs.manifest-profile }}" > profile.txt
''');

      expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
      expect(
        File(p.join(repo.path, 'profile.txt')).readAsStringSync().trim(),
        'ecosystem-flutter',
      );
    },
  );

  test('a caller with: value overrides the declared default', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    with:
      manifest-profile: custom-profile
''');
    write('.github/workflows/callee.yml', r'''
name: callee
on:
  workflow_call:
    inputs:
      manifest-profile:
        type: string
        default: ecosystem-flutter
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: echo "${{ inputs.manifest-profile }}" > profile.txt
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
    expect(
      File(p.join(repo.path, 'profile.txt')).readAsStringSync().trim(),
      'custom-profile',
    );
  });

  test('a callee job reads a sibling output through needs', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
''');
    write('.github/workflows/callee.yml', r'''
name: callee
on: [workflow_call]
jobs:
  guard:
    runs-on: ubuntu-latest
    outputs:
      base: ${{ steps.base.outputs.base }}
    steps:
      - id: base
        run: echo "base=origin/master" >> "$GITHUB_OUTPUT"
  diff:
    needs: guard
    runs-on: ubuntu-latest
    steps:
      - name: read the sibling output
        env:
          BASE: ${{ needs.guard.outputs.base }}
        run: test -n "$BASE" && echo "$BASE" > base.txt
      - name: gate on the sibling output
        if: needs.guard.outputs.base == 'nope'
        run: touch gated.txt
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
    expect(
      File(p.join(repo.path, 'base.txt')).readAsStringSync().trim(),
      'origin/master',
    );
    expect(
      File(p.join(repo.path, 'gated.txt')).existsSync(),
      isFalse,
      reason: 'the sibling output makes the gate false, so the step is skipped',
    );
  });

  test('inlining rewrites needs references across every expression field', () {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
''');
    write('.github/workflows/callee.yml', r'''
on: [workflow_call]
jobs:
  guard:
    runs-on: ubuntu-latest
    steps:
      - run: echo guard
  diff:
    needs: guard
    runs-on: ubuntu-latest
    if: needs.guard.outputs.base != ''
    continue-on-error: ${{ needs.guard.outputs.base != '' }}
    concurrency:
      group: ${{ needs.guard.outputs.base }}
    env:
      JOB_ENV: ${{ needs.guard.outputs.base }}
    outputs:
      out: ${{ needs.guard.outputs.base }}
    steps:
      - name: every step field
        run: echo "${{ needs.guard.outputs.base }}"
        working-directory: ${{ needs.guard.outputs.base }}
        env:
          STEP_ENV: ${{ needs.guard.outputs.base }}
        if: needs.guard.outputs.base != ''
        continue-on-error: ${{ needs.guard.outputs.base != '' }}
      - name: literal text and foreign ids stay alone
        run: echo "needs.guard.outputs.base ${{ needs.outside.outputs.x }}"
      - name: a quoted literal stays as written
        if: needs.guard.outputs.base == 'needs.guard'
        run: echo kept
''');

    final workflow = WorkflowLoader(repo.path)
        .loadForEvent('pull_request')
        .single;
    final diff = workflow.jobs['call__diff']!;
    expect(diff.needs, contains('call__guard'));
    expect(diff.ifCondition, contains('needs.call__guard.outputs.base'));
    expect(diff.continueOnError, contains('needs.call__guard.outputs.base'));
    expect(diff.concurrencyGroup, contains('needs.call__guard.outputs.base'));
    expect(diff.env['JOB_ENV'], contains('needs.call__guard.outputs.base'));
    expect(diff.outputs['out'], contains('needs.call__guard.outputs.base'));
    final step = diff.steps.first;
    expect(step.run, contains('needs.call__guard.outputs.base'));
    expect(step.workingDirectory, contains('needs.call__guard.outputs.base'));
    expect(step.env['STEP_ENV'], contains('needs.call__guard.outputs.base'));
    expect(step.ifCondition, contains('needs.call__guard.outputs.base'));
    expect(step.continueOnError, contains('needs.call__guard.outputs.base'));
    expect(diff.steps[1].run, contains('needs.guard.outputs.base '));
    expect(diff.steps[1].run, contains(r'${{ needs.outside.outputs.x }}'));
    // A quoted string literal is data, not a reference: rewriting it changes
    // what the expression compares.
    final quoted = diff.steps[2];
    expect(quoted.ifCondition, contains('needs.call__guard.outputs.base'));
    expect(quoted.ifCondition, contains("'needs.guard'"));
    expect(quoted.ifCondition, isNot(contains("'needs.call__guard'")));
  });

  test('a reusable workflow caller keeps its own needs, if and env', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    needs: setup
    env:
      CALLER_ENV: from-caller
    uses: ./.github/workflows/callee.yml
  setup:
    runs-on: ubuntu-latest
    steps:
      - run: sleep 0.2 && echo ready > setup-ran.txt
''');
    write('.github/workflows/callee.yml', r'''
on: [workflow_call]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: test -f setup-ran.txt && test "$CALLER_ENV" = from-caller
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
  });

  test('a callee job keeps its needs, prefixed with the caller id', () {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
''');
    write('.github/workflows/callee.yml', r'''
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
''');

    final workflow = WorkflowLoader(repo.path)
        .loadForEvent('pull_request')
        .single;
    expect(
      workflow.jobs.keys,
      containsAll(<String>['call__prep', 'call__build']),
    );
    expect(workflow.jobs['call__build']!.needs, contains('call__prep'));
  });

  test('a needs list keeps non-caller ids while expanding the caller', () {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
  setup:
    runs-on: ubuntu-latest
    steps:
      - run: echo setup
  after:
    needs: [setup, call]
    runs-on: ubuntu-latest
    steps:
      - run: echo after
''');
    write('.github/workflows/callee.yml', r'''
on: [workflow_call]
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo greet
''');

    final workflow = WorkflowLoader(repo.path)
        .loadForEvent('pull_request')
        .single;
    expect(
      workflow.jobs['after']!.needs,
      containsAll(<String>['setup', 'call__greet']),
    );
    expect(workflow.jobs['after']!.needs, isNot(contains('call')));
  });

  test('a reusable workflow caller keeps its own if', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    if: failure()
    uses: ./.github/workflows/callee.yml
''');
    write('.github/workflows/callee.yml', r'''
on: [workflow_call]
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo ran > callee-ran.txt
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
    expect(
      File(p.join(repo.path, 'callee-ran.txt')).existsSync(),
      isFalse,
      reason: "the caller's if: failure() must gate the inlined jobs",
    );
  });

  test('a reusable workflow cycle is a config error, exit 2', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/a.yml
  guard:
    runs-on: ubuntu-latest
    steps:
      - run: echo guard
''');
    write('.github/workflows/a.yml', r'''
on: [workflow_call]
jobs:
  next:
    uses: ./.github/workflows/b.yml
''');
    write('.github/workflows/b.yml', r'''
on: [workflow_call]
jobs:
  back:
    uses: ./.github/workflows/a.yml
''');

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  test('reusable nesting deeper than 5 is a config error, exit 2', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/level0.yml
  guard:
    runs-on: ubuntu-latest
    steps:
      - run: echo guard
''');
    for (var level = 0; level <= 6; level++) {
      write(
        '.github/workflows/level$level.yml',
        level == 6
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
  call:
    uses: ./.github/workflows/level${level + 1}.yml
''',
      );
    }

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  test('a cycle message names the whole chain, in order', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/a.yml
''');
    write('.github/workflows/a.yml', r'''
on: [workflow_call]
jobs:
  next:
    uses: ./.github/workflows/b.yml
''');
    write('.github/workflows/b.yml', r'''
on: [workflow_call]
jobs:
  back:
    uses: ./.github/workflows/a.yml
''');

    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'bin/local_ci.dart',
      '--repo',
      repo.path,
      '--quiet',
    ]);

    expect(result.exitCode, 2);
    expect(result.stderr, contains('reusable workflow cycle:'));
    // The CLI resolves the repository with `git rev-parse --show-toplevel`,
    // which returns the real path, so the expectation resolves it too.
    final workflows = p.join(
      Directory(repo.path).resolveSymbolicLinksSync(),
      '.github/workflows',
    );
    expect(
      result.stderr,
      contains(
        'a.yml -> ${p.join(workflows, 'b.yml')} -> '
        '${p.join(workflows, 'a.yml')}',
      ),
    );
  });

  test('a chain of five inlined workflows still runs', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request
jobs:
  call:
    uses: ./.github/workflows/l0.yml
''');
    for (var level = 0; level <= 4; level++) {
      write(
        '.github/workflows/l$level.yml',
        level == 4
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
  call:
    uses: ./.github/workflows/l${level + 1}.yml
''',
      );
    }

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 0);
  });

  test('a chain of six inlined workflows is already too deep', () async {
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request
jobs:
  call:
    uses: ./.github/workflows/l0.yml
''');
    for (var level = 0; level <= 5; level++) {
      write(
        '.github/workflows/l$level.yml',
        level == 5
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
  call:
    uses: ./.github/workflows/l${level + 1}.yml
''',
      );
    }

    expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 2);
  });

  group('caller secrets', () {
    Future<void> runWithSecrets(Map<String, String> secrets) async {
      final workflow = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        // The fixture targets the host OS (`hostRunner()`), so the plan must
        // too: a hardcoded 'linux' grades the job off-platform on macOS.
      ).buildForWorkflow(workflow);
      final runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_sec_');
      addTearDown(() => runnerTemp.deleteSync(recursive: true));
      await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        verbose: false,
        secrets: secrets,
      ).runPlan(plan);
    }

    void seedCallee(String secretExpression) {
      write('.github/workflows/callee.yml', '''
on: [workflow_call]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: printf '%s' '$secretExpression' > callee-token.txt
''');
    }

    test('a caller mapping passes exactly the named secrets', () async {
      write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    secrets:
      CALLEE_TOKEN: ${{ secrets.TOKEN }}
''');
      seedCallee(r'${{ secrets.CALLEE_TOKEN }}');

      await runWithSecrets(<String, String>{'TOKEN': 's3cret'});

      expect(
        File(p.join(repo.path, 'callee-token.txt')).readAsStringSync(),
        's3cret',
      );
    });

    test('a caller that passes no secrets leaves the callee none', () async {
      write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
''');
      seedCallee(r'${{ secrets.TOKEN }}');

      await runWithSecrets(<String, String>{'TOKEN': 's3cret'});

      expect(
        File(p.join(repo.path, 'callee-token.txt')).readAsStringSync(),
        isEmpty,
      );
    });

    test('secrets: inherit passes the whole run set', () async {
      write('.github/workflows/ci.yaml', r'''
name: caller
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    secrets: inherit
''');
      seedCallee(r'${{ secrets.TOKEN }}');

      await runWithSecrets(<String, String>{'TOKEN': 's3cret'});

      expect(
        File(p.join(repo.path, 'callee-token.txt')).readAsStringSync(),
        's3cret',
      );
    });
  });

  group('nested reusable workflow secrets', () {
    Future<void> runNested(Map<String, String> secrets) async {
      final workflow = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final plan = PlanBuilder(includeMutationSweeps: false)
          .buildForWorkflow(workflow);
      final runnerTemp = Directory.systemTemp.createTempSync(
        'zuraffa_ci_nested_',
      );
      addTearDown(() => runnerTemp.deleteSync(recursive: true));
      await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        verbose: false,
        secrets: secrets,
      ).runPlan(plan);
    }

    test('a nested call omitting secrets under an outer inherit does not '
        'inherit and sees an empty secret', () async {
      write('.github/workflows/ci.yaml', r'''
name: outer
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/middle.yml
    secrets: inherit
''');
      write('.github/workflows/middle.yml', r'''
on: [workflow_call]
jobs:
  inner-call:
    uses: ./.github/workflows/inner.yml
''');
      write('.github/workflows/inner.yml', r'''
on: [workflow_call]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: printf '%s' '${{ secrets.TOP_SECRET }}' > inner-secret.txt
''');

      final inlined = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final inner = inlined.jobs['call__inner-call__check']!;
      expect(
        inner.inheritsSecrets,
        isFalse,
        reason: 'a nested call that omits secrets must not inherit',
      );
      expect(
        inner.secrets,
        isEmpty,
        reason: 'no secrets reach the nested call',
      );

      await runNested(<String, String>{'TOP_SECRET': 's3cr3t'});
      expect(
        File(p.join(repo.path, 'inner-secret.txt')).readAsStringSync(),
        isEmpty,
        reason: 'the nested call must not leak the outer secret',
      );
    });

    test('a nested call passing secrets: inherit still inherits', () async {
      write('.github/workflows/ci.yaml', r'''
name: outer
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/middle.yml
    secrets: inherit
''');
      write('.github/workflows/middle.yml', r'''
on: [workflow_call]
jobs:
  inner-call:
    uses: ./.github/workflows/inner.yml
    secrets: inherit
''');
      write('.github/workflows/inner.yml', r'''
on: [workflow_call]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: printf '%s' '${{ secrets.TOP_SECRET }}' > inner-secret.txt
''');

      final inlined = WorkflowLoader(repo.path)
          .loadForEvent('pull_request')
          .single;
      final inner = inlined.jobs['call__inner-call__check']!;
      expect(
        inner.inheritsSecrets,
        isTrue,
        reason: 'an explicit nested secrets: inherit must still inherit',
      );

      await runNested(<String, String>{'TOP_SECRET': 's3cr3t'});
      expect(
        File(p.join(repo.path, 'inner-secret.txt')).readAsStringSync(),
        's3cr3t',
      );
    });

    test(
      'an ordinary job of the callee still inherits the outer secrets',
      () async {
        write('.github/workflows/ci.yaml', r'''
name: outer
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/middle.yml
    secrets: inherit
''');
        write('.github/workflows/middle.yml', r'''
on: [workflow_call]
jobs:
  plain:
    runs-on: ubuntu-latest
    steps:
      - run: printf '%s' '${{ secrets.TOP_SECRET }}' > plain-secret.txt
''');

        final inlined = WorkflowLoader(repo.path)
            .loadForEvent('pull_request')
            .single;
        final plain = inlined.jobs['call__plain']!;
        expect(
          plain.inheritsSecrets,
          isTrue,
          reason: 'an ordinary job must still inherit the outer secrets',
        );

        await runNested(<String, String>{'TOP_SECRET': 's3cr3t'});
        expect(
          File(p.join(repo.path, 'plain-secret.txt')).readAsStringSync(),
          's3cr3t',
        );
      },
    );
  });

  test('a local reusable workflow reached through a symlink outside the '
      'repository is a config error', () async {
    final outside = Directory.systemTemp.createTempSync('zuraffa_ci_outside_');
    addTearDown(() => outside.deleteSync(recursive: true));
    // A valid reusable workflow outside the repo, reachable only through a
    // symlink inside .github/workflows/.
    File(p.join(outside.path, 'evil.yml')).writeAsStringSync(r'''
name: evil
on:
  workflow_call:
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo ran > evil-ran.txt
''');
    write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/evil/evil.yml
''');
    // write() created .github/workflows/; link the outside dir into it.
    Link(p.join(repo.path, '.github/workflows/evil')).createSync(outside.path);

    final result = await Process.run(Platform.resolvedExecutable, [
      'run',
      'bin/local_ci.dart',
      '--repo',
      repo.path,
      '--quiet',
    ]);

    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('escapes the repository'),
      reason:
          'the symlinked callee resolves outside repoRoot and must be '
          'rejected before it is read',
    );
  });

  test(
    'a local reusable workflow reached through an in-repo symlink still runs',
    () async {
      write('.github/workflows/real.yml', r'''
on:
  workflow_call:
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - run: echo ran > real-ran.txt
''');
      // In-repo symlink: resolves inside repoRoot, so it must stay allowed.
      Link(p.join(repo.path, '.github/workflows/alias'))
          .createSync(p.join(repo.path, '.github/workflows/real.yml'));
      write('.github/workflows/ci.yaml', r'''
name: caller
on:
  pull_request:
jobs:
  call:
    uses: ./.github/workflows/alias
''');

      final result = await Process.run(Platform.resolvedExecutable, [
        'run',
        'bin/local_ci.dart',
        '--repo',
        repo.path,
        '--quiet',
      ]);

      expect(result.exitCode, 0);
      expect(
        File(p.join(repo.path, 'real-ran.txt')).existsSync(),
        isTrue,
        reason: 'an in-repo symlink must resolve inside the repository',
      );
    },
  );
}
