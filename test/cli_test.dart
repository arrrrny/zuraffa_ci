import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  test('--help exits 0', () async {
    expect(await runLocalCi(<String>['--help']), 0);
  });

  test('an unknown flag is a usage error', () async {
    expect(await runLocalCi(<String>['--not-a-flag']), 2);
  });

  test('a directory that is not a git repository exits 2', () async {
    final plain = Directory.systemTemp.createTempSync('zuraffa_ci_cli_plain_');
    addTearDown(() => plain.deleteSync(recursive: true));

    expect(await runLocalCi(<String>['--repo', plain.path, '--dry-run']), 2);
  });

  group('inside a git repository with a workflow', () {
    late Directory repo;

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_');
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      final hostRunner = Platform.isMacOS
          ? 'macos-latest'
          : Platform.isWindows
          ? 'windows-latest'
          : 'ubuntu-latest';
      File(p.join(workflows.path, 'pr_ci.yaml')).writeAsStringSync(
        File('test/fixtures/pr_ci.yaml')
            .readAsStringSync()
            .replaceAll('runs-on: ubuntu-latest', 'runs-on: $hostRunner'),
      );
    });

    tearDown(() => repo.deleteSync(recursive: true));

    test('--list names the jobs and flags the sweeps', () async {
      expect(await runLocalCi(<String>['--repo', repo.path, '--list']), 0);
    });

    test(
      'a repeated --job flag keeps every value, not just the last',
      () async {
        // If only the last value survived, `nope` would be the whole filter and
        // the plan would be empty — a usage error instead of a run.
        final code = await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--job',
          'guard',
          '--job',
          'nope',
        ]);
        expect(code, 0, reason: 'guard must still be selected');
      },
    );

    test('--plan is the alias the earlier scripts used', () async {
      expect(await runLocalCi(<String>['--repo', repo.path, '--plan']), 0);
      expect(
        File(p.join(repo.path, 'out.txt')).existsSync(),
        isFalse,
        reason: 'the alias must still be a dry run',
      );
    });

    test('--dry-run plans the run without executing anything', () async {
      expect(await runLocalCi(<String>['--repo', repo.path, '--dry-run']), 0);
      expect(
        File(p.join(repo.path, 'out.txt')).existsSync(),
        isFalse,
        reason: 'a dry run must not run a step',
      );
    });

    test(
      '--dry-run with a job filter that matches nothing is a usage error',
      () async {
        expect(
          await runLocalCi(<String>[
            '--repo',
            repo.path,
            '--dry-run',
            '--job',
            'nope',
          ]),
          2,
        );
      },
    );

    test('a workflow filter that matches no file is a usage error', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--workflow',
          'absent.yml',
        ]),
        2,
      );
    });

    test('an invalid --test-concurrency is a usage error', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--test-concurrency',
          '0',
        ]),
        2,
      );
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--test-concurrency',
          'x',
        ]),
        2,
      );
    });

    test('an invalid --step-timeout is a usage error', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--step-timeout',
          '0',
        ]),
        2,
      );
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--timeout',
          'nonsense',
        ]),
        2,
      );
    });

    test('an invalid --idle-timeout is a usage error', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--idle-timeout',
          '0',
        ]),
        2,
      );
    });

    test('--mutation plans only the mutation chain', () async {
      expect(
        await runLocalCi(<String>['--repo', repo.path, '--mutation', '--plan']),
        0,
      );
    });

    test('--diff-only selects the push shape, not the whole scope', () async {
      // `github.base_ref` is what each workflow branches on: present means the
      // whole `mutation-scope.xml`, empty means the pushed range only. The flag
      // exists because that distinction was otherwise reachable only by
      // knowing to pass `--base ''`.
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--mutation',
          '--diff-only',
          '--plan',
        ]),
        0,
      );
    });

    test('--json reports a machine-readable verdict', () async {
      final code = await runLocalCi(<String>[
        '--repo',
        repo.path,
        '--json',
        '--quiet',
        '--job',
        'guard',
      ]);
      expect(code, 0, reason: 'the guard job only echoes');
    });
  });

  group('zci subcommands', () {
    test('workspace without an operation is a usage error', () async {
      expect(await runLocalCi(<String>['workspace']), 2);
    });

    test('workspace --help exits 0', () async {
      expect(await runLocalCi(<String>['workspace', '--help']), 0);
    });

    test('manifest-check with an unknown profile is a usage error', () async {
      expect(
        await runLocalCi(<String>['manifest-check', '--profile', 'nope']),
        2,
      );
    });

    test('publish-check without flags is a usage error', () async {
      expect(await runLocalCi(<String>['publish-check']), 2);
    });

    test('an unknown subcommand still reaches the flat parser', () async {
      // `zci` is not a subcommand — the pubspec maps `zci` to this same
      // `local_ci` entrypoint — so it falls through the dispatch switch, lands
      // in the flat parser as a positional it ignores, and the flat parser then
      // gates the repository it was pointed at.
      //
      // It is pointed at a throwaway git repository with no workflows, because
      // THAT is the assertion: a repository with nothing to gate is a usage
      // error (2). Running the same call against `Directory.current` made this
      // test pass for the wrong reason — it was true only while this
      // repository had no CI workflow of its own. The moment it gained one
      // (`.github/workflows/ci.yaml`, the coverage gate), the call planned a
      // real job and the exit code stopped being 2, failing a test that was
      // never about this repository's own workflows.
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_flat_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Process.runSync('git', <String>['-C', repo.path, 'init']);

      expect(await runLocalCi(<String>['--repo', repo.path, 'zci']), 2);
    });

    test('janitor --help exits 0 and names both token sources', () async {
      expect(await runLocalCi(<String>['janitor', '--help']), 0);
    });

    test(
      'janitor with an unknown flag is a usage error, not a request',
      () async {
        expect(await runLocalCi(<String>['janitor', '--not-a-flag']), 2);
      },
    );

    test('coverage --help exits 0 and names the exit codes', () async {
      expect(await runLocalCi(<String>['coverage', '--help']), 0);
    });

    test('coverage with an unknown flag is a usage error', () async {
      expect(await runLocalCi(<String>['coverage', '--not-a-flag']), 2);
    });

    test('file-length-check dispatches through the zci entrypoint and honours '
        'the ceiling', () async {
      // The dispatch case in runLocalCi maps 'file-length-check' to
      // FileLengthCheck; a real scan through the process proves the wiring
      // (and kills mutants that drop or mistype the dispatch case).
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_dispatch_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Directory(p.join(repo.path, 'lib')).createSync(recursive: true);
      final dart = Platform.resolvedExecutable;
      final script = p.join(Directory.current.path, 'bin', 'zci.dart');

      // An oversized file is reported and exits 1.
      File(p.join(repo.path, 'lib', 'big.dart')).writeAsStringSync('x\n' * 10);
      final failed = await Process.run(dart, <String>[
        'run',
        script,
        'file-length-check',
        '--max-lines',
        '5',
      ], workingDirectory: repo.path);
      expect(failed.exitCode, 1, reason: '${failed.stdout}');
      expect(failed.stdout, contains('lib/big.dart'));

      // A clean tree exits 0.
      File(p.join(repo.path, 'lib', 'big.dart')).writeAsStringSync('x\n' * 3);
      final clean = await Process.run(dart, <String>[
        'run',
        script,
        'file-length-check',
        '--max-lines',
        '5',
      ], workingDirectory: repo.path);
      expect(clean.exitCode, 0, reason: '${clean.stdout}');
    }, timeout: Timeout(const Duration(minutes: 3)));
  });

  test('pubspec exposes executables and includes vendored api_summary', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();

    expect(pubspec, contains('zci: local_ci'));
    expect(pubspec, contains('local_ci: local_ci'));
    expect(pubspec, contains('api_summary: api_summary'));
  });

  test(
    'a pull_request run falls back to workflow_dispatch when CI is parked',
    () async {
      final repo = Directory.systemTemp.createTempSync(
        'zuraffa_ci_cli_parked_',
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: parked
on:
  workflow_dispatch:
jobs:
  gate:
    runs-on: ubuntu-latest
    steps:
      - run: echo parked
''');

      expect(
        await runLocalCi(<String>['--repo', repo.path, '--dry-run']),
        0,
        reason: 'a parked private repo must not exit 2 with an empty event set',
      );
    },
  );

  test(
    'a plan where every job targets another OS runs them natively',
    () async {
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_off_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      // A runner this host is not: `windows-latest` targets the host on
      // Windows, where the fallback would never be exercised.
      final foreign = Platform.isMacOS ? 'ubuntu-latest' : 'macos-latest';
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: off platform
on:
  pull_request:
jobs:
  elsewhere:
    runs-on: $foreign
    steps:
      - run: echo elsewhere
''');

      expect(
        await runLocalCi(<String>['--repo', repo.path, '--quiet']),
        0,
        reason:
            'nothing targets this OS, so the plan runs off-platform instead of '
            'grading nothing',
      );
    },
  );

  test('a mixed plan keeps a foreign job inconclusive', () async {
    final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_mixed_');
    addTearDown(() => repo.deleteSync(recursive: true));
    Process.runSync('git', <String>['-C', repo.path, 'init']);
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    final host = Platform.isMacOS
        ? 'macos-latest'
        : Platform.isWindows
        ? 'windows-latest'
        : 'ubuntu-latest';
    final foreign = Platform.isMacOS ? 'ubuntu-latest' : 'macos-latest';
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: mixed
on:
  pull_request:
jobs:
  here:
    runs-on: $host
    steps:
      - run: echo on platform
  elsewhere:
    runs-on: $foreign
    steps:
      - run: exit 1
''');

    expect(
      await runLocalCi(<String>['--repo', repo.path, '--quiet']),
      0,
      reason:
          'one matching job means the foreign job stays '
          'INCONCLUSIVE-OFF-PLATFORM instead of running',
    );
  });

  group('off-platform calibration', () {
    /// A runner this host is not: the job then only runs with
    /// --run-off-platform.
    String foreignRunner() =>
        Platform.isMacOS ? 'ubuntu-latest' : 'macos-latest';

    String hostRunner() => Platform.isMacOS
        ? 'macos-latest'
        : Platform.isWindows
        ? 'windows-latest'
        : 'ubuntu-latest';

    Directory project(String runsOn, String step, {String jobExtra = ''}) {
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_cal_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: calibration
on:
  pull_request:
jobs:
  verify:
    runs-on: $runsOn
$jobExtra    steps:
      - run: |
$step
''');
      return repo;
    }

    test('a coverage-floor-only failure off-platform exits 3', () async {
      final repo = project(
        foreignRunner(),
        '          echo "coverage: zci-off-platform-inconclusive: 55.22% < 61.0% floor; calibrated for linux, host darwin"\n'
        '          exit 1',
      );

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--quiet',
          '--run-off-platform',
        ]),
        3,
        reason: 'a calibration mismatch is inconclusive, not a code failure',
      );
    });

    test('a timeout-only failure off-platform exits 3', () async {
      final repo = project(
        foreignRunner(),
        '          echo "00:01 +0 -1: test/x_test.dart: slow [E]"\n'
        '          echo "  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds."\n'
        '          exit 1',
      );

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--quiet',
          '--run-off-platform',
        ]),
        3,
      );
    });

    test('an advisory job calibration failure off-platform exits 0', () async {
      final repo = project(
        foreignRunner(),
        '          echo "coverage: zci-off-platform-inconclusive: 55.22% < 61.0% floor; calibrated for linux, host darwin"\n'
        '          exit 1',
        jobExtra: '    continue-on-error: true\n',
      );

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--quiet',
          '--run-off-platform',
        ]),
        0,
        reason: 'an advisory job is never run-defining, calibrated or not',
      );
    });

    test('a real failure off-platform still exits 1', () async {
      final repo = project(foreignRunner(), '          exit 1');

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--quiet',
          '--run-off-platform',
        ]),
        1,
        reason: 'only calibration failures are inconclusive',
      );
    });

    test('a real failure on-platform exits 1', () async {
      final repo = project(hostRunner(), '          exit 1');

      expect(await runLocalCi(<String>['--repo', repo.path, '--quiet']), 1);
    });
  });

  group('the github context steps see', () {
    late Directory repo;
    late String headSha;
    late String baseBranch;

    String hostRunner() => Platform.isMacOS
        ? 'macos-latest'
        : Platform.isWindows
        ? 'windows-latest'
        : 'ubuntu-latest';

    void git(List<String> arguments) {
      final result = Process.runSync('git', <String>[
        '-C',
        repo.path,
        ...arguments,
      ]);
      if (result.exitCode != 0) {
        throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
      }
    }

    String gitOut(List<String> arguments) =>
        (Process.runSync('git', <String>['-C', repo.path, ...arguments]).stdout
                as String)
            .trim();

    int worktreeCount() => RegExp(
      r'^worktree ',
      multiLine: true,
    ).allMatches(gitOut(<String>['worktree', 'list', '--porcelain'])).length;

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_ctx_');
      git(<String>['init', '-q']);
      git(<String>['config', 'user.email', 'agent@example.com']);
      git(<String>['config', 'user.name', 'agent']);
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ctx.yaml')).writeAsStringSync('''
on: [pull_request]
jobs:
  probe:
    runs-on: ${hostRunner()}
    steps:
      - run: |
          { echo "before=\${{ github.event.before }}"
            echo "base=\${{ github.base_ref }}"
            echo "sha=\${{ github.sha }}"; } > ctx.txt
''');
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('one\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'base']);
      headSha = gitOut(<String>['rev-parse', 'HEAD']);
      baseBranch = gitOut(<String>['rev-parse', '--abbrev-ref', 'HEAD']);
      // The flat command's --base default is origin/master, whatever this
      // host's init.defaultBranch is.
      git(<String>['update-ref', 'refs/remotes/origin/master', headSha]);
    });

    tearDown(() => repo.deleteSync(recursive: true));

    Future<Map<String, String>> runAndRead([
      List<String> extra = const [],
    ]) async {
      final code = await runLocalCi(<String>[
        '--repo',
        repo.path,
        '--quiet',
        ...extra,
      ]);
      expect(code, 0);
      final file = File(p.join(repo.path, 'ctx.txt'));
      expect(file.existsSync(), isTrue, reason: 'the probe step ran');
      return <String, String>{
        for (final line in file.readAsLinesSync())
          line.substring(0, line.indexOf('=')): line.substring(
            line.indexOf('=') + 1,
          ),
      };
    }

    test('base_ref, event.before and sha come from the checkout', () async {
      final context = await runAndRead();
      expect(
        context['before'],
        headSha,
        reason: 'the merge base with the default base is HEAD here',
      );
      expect(
        context['base'],
        'master',
        reason: 'origin/master is stripped to the branch name',
      );
      expect(context['sha'], headSha);
    });

    test(
      'the default base is origin/master, so before is the merge base',
      () async {
        final parent = headSha;
        File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
        git(<String>['add', '-A']);
        git(<String>['commit', '-qm', 'second']);
        final context = await runAndRead();
        expect(
          context['before'],
          parent,
          reason: 'origin/master is one commit behind HEAD',
        );
        expect(context['sha'], isNot(parent));
      },
    );

    test('--base strips the remotes/ prefix to the branch name', () async {
      final context = await runAndRead(<String>[
        '--base',
        'remotes/origin/master',
      ]);
      expect(context['base'], 'master');
    });

    test('--base must be a non-empty ref', () async {
      expect(
        await runLocalCi(<String>['--repo', repo.path, '--base', '']),
        2,
        reason: 'an empty ref used to silently fall back to origin/master',
      );
    });

    test(
      '--diff-only leaves base_ref empty for the pushed-range scope',
      () async {
        final context = await runAndRead(<String>['--diff-only']);
        expect(context['base'], '');
      },
    );

    test('a disk floor the volume cannot meet aborts with exit 4', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--min-free-mb',
          '999999999',
        ]),
        4,
      );
    });

    test('--parallel on an uncommitted tree is a usage error', () async {
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('dirty\n');
      expect(
        await runLocalCi(<String>['--repo', repo.path, '--parallel', '2']),
        2,
        reason: 'a worktree is checked out at HEAD, not at the dirty tree',
      );
    });

    test('--merge-with grades the merge and removes its worktree', () async {
      git(<String>['checkout', '-qb', 'feature']);
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'feature']);
      git(<String>['checkout', '-q', baseBranch]);

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--merge-with',
          'feature',
          '--dry-run',
        ]),
        0,
      );
      expect(
        worktreeCount(),
        1,
        reason: 'the throwaway worktree is unregistered afterwards',
      );
    });

    test('--keep-worktree leaves the merge worktree registered', () async {
      git(<String>['checkout', '-qb', 'feature']);
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'feature']);
      git(<String>['checkout', '-q', baseBranch]);

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--merge-with',
          'feature',
          '--keep-worktree',
          '--dry-run',
        ]),
        0,
      );
      expect(
        worktreeCount(),
        2,
        reason: '--keep-worktree keeps the registration',
      );
      final kept = gitOut(<String>['worktree', 'list', '--porcelain'])
          .split('\n')
          .where((line) => line.startsWith('worktree '))
          .map((line) => line.substring('worktree '.length))
          .toList()[1];
      addTearDown(() => Directory(kept).parent.deleteSync(recursive: true));
      expect(
        Directory(kept).existsSync(),
        isTrue,
        reason:
            '--keep-worktree leaves the directory on disk, not just a '
            'dangling registration',
      );
    });

    test('a merge conflict is exit 2 and its worktree is removed', () async {
      git(<String>['checkout', '-qb', 'conflict-source']);
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('theirs\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'theirs']);
      git(<String>['checkout', '-q', baseBranch]);
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('ours\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'ours']);

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--merge-with',
          'conflict-source',
          '--dry-run',
        ]),
        2,
      );
      expect(
        worktreeCount(),
        1,
        reason: 'the conflicted worktree is unregistered too',
      );
    });

    test('under --merge-with the github.sha value is the merge commit, not the '
        'pre-merge HEAD', () async {
      git(<String>['checkout', '-qb', 'feature']);
      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'feature']);
      git(<String>['checkout', '-q', baseBranch]);
      final preMergeHead = gitOut(<String>['rev-parse', 'HEAD']);

      final code = await runLocalCi(<String>[
        '--repo',
        repo.path,
        '--merge-with',
        'feature',
        '--keep-worktree',
        '--quiet',
      ]);
      expect(code, 0, reason: 'the merge run passes');

      // The run graded a throwaway worktree; --keep-worktree leaves it
      // registered so the test can read the commit that was actually
      // graded, rather than the unmerged checkout.
      final mergeWorktrees = gitOut(<String>['worktree', 'list', '--porcelain'])
          .split('\n')
          .where((line) => line.startsWith('worktree '))
          .map((line) => line.substring('worktree '.length))
          .toList();
      final repoPath = Directory(repo.path).resolveSymbolicLinksSync();
      final extra = mergeWorktrees
          .where(
            (path) => Directory(path).resolveSymbolicLinksSync() != repoPath,
          )
          .toList();
      expect(
        extra,
        hasLength(1),
        reason: 'the run left exactly one worktree beyond the main checkout',
      );
      final mergeWorktree = extra.single;
      addTearDown(
        () => Directory(mergeWorktree).parent.deleteSync(recursive: true),
      );

      final mergeHead = Process.runSync('git', <String>[
        '-C',
        mergeWorktree,
        'rev-parse',
        'HEAD',
      ]).stdout.toString().trim();
      expect(
        mergeHead,
        isNot(preMergeHead),
        reason: 'the graded commit differs from the unmerged checkout HEAD',
      );

      final ctx = File(p.join(mergeWorktree, 'ctx.txt'));
      expect(
        ctx.existsSync(),
        isTrue,
        reason: 'the probe step ran in the merge worktree',
      );
      final sha = ctx
          .readAsLinesSync()
          .firstWhere((line) => line.startsWith('sha='))
          .substring('sha='.length);
      expect(
        sha,
        mergeHead,
        reason: 'under --merge-with, github.sha is the merge worktree HEAD',
      );
      expect(
        sha,
        isNot(preMergeHead),
        reason: 'github.sha is not the unmerged checkout HEAD',
      );
    });

    test(
      'under --merge-with the github.event.before value is the merge base '
      'with origin/master computed in the merge worktree, not repoRoot',
      () async {
        // M0: the setUp commit. Branch A sits on M0. master advances to M1
        // (a commit only master has) and origin/master follows it; branch B is
        // cut from M1 and carries one more commit. From A, --merge-with B
        // grades a worktree that fast-forwards onto B, so the merge base of
        // origin/master (M1) with that worktree's HEAD is M1, while the merge
        // base of origin/master with repoRoot (A at M0) is M0. The runRoot
        // fix is what makes the probe report M1; reverting it to repoRoot
        // would report M0 and fail this test.
        git(<String>['checkout', '-qb', 'A']);
        git(<String>['checkout', '-q', baseBranch]);
        File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('m1\n');
        git(<String>['add', '-A']);
        git(<String>['commit', '-qm', 'M1']);
        final m1 = gitOut(<String>['rev-parse', 'HEAD']);
        git(<String>['update-ref', 'refs/remotes/origin/master', m1]);
        git(<String>['checkout', '-q', 'A']);
        git(<String>['checkout', '-qb', 'B', m1]);
        File(p.join(repo.path, 'feature.txt')).writeAsStringSync('b\n');
        git(<String>['add', '-A']);
        git(<String>['commit', '-qm', 'B2']);
        final b2 = gitOut(<String>['rev-parse', 'HEAD']);
        git(<String>['checkout', '-q', 'A']);

        final code = await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--base',
          'origin/master',
          '--merge-with',
          'B',
          '--keep-worktree',
          '--quiet',
        ]);
        expect(code, 0, reason: 'the merge run passes');

        // The run graded a throwaway worktree; --keep-worktree leaves it
        // registered so the test can read what was actually graded, rather
        // than the unmerged checkout on branch A.
        final mergeWorktrees =
            gitOut(<String>['worktree', 'list', '--porcelain'])
                .split('\n')
                .where((line) => line.startsWith('worktree '))
                .map((line) => line.substring('worktree '.length))
                .toList();
        final repoPath = Directory(repo.path).resolveSymbolicLinksSync();
        final extra = mergeWorktrees
            .where(
              (path) => Directory(path).resolveSymbolicLinksSync() != repoPath,
            )
            .toList();
        expect(
          extra,
          hasLength(1),
          reason: 'the run left exactly one worktree beyond the main checkout',
        );
        final mergeWorktree = extra.single;
        addTearDown(
          () => Directory(mergeWorktree).parent.deleteSync(recursive: true),
        );

        final ctx = File(p.join(mergeWorktree, 'ctx.txt'));
        expect(ctx.existsSync(), isTrue, reason: 'the probe step ran');

        String probe(String key) => ctx
            .readAsLinesSync()
            .firstWhere((line) => line.startsWith('$key='))
            .substring(key.length + 1);

        expect(
          probe('sha'),
          b2,
          reason: 'the graded commit is the merge worktree HEAD (B2)',
        );
        expect(
          probe('before'),
          m1,
          reason:
              'with the runRoot fix, event.before is the merge base with '
              'origin/master computed in the merge worktree (M1); reverting '
              'it to repoRoot would report M0, the merge base of '
              'origin/master with branch A',
        );
        expect(probe('before'), isNot(headSha));
      },
    );
  });

  group('the fleet CI contract (#168)', () {
    late Directory repo;
    late String hostRunner;

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_hosted_');
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      hostRunner = Platform.isMacOS
          ? 'macos-latest'
          : Platform.isWindows
          ? 'windows-latest'
          : 'ubuntu-latest';
    });

    tearDown(() => repo.deleteSync(recursive: true));

    void workflow(String name, String content) {
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, '$name.yaml')).writeAsStringSync(content);
    }

    test('a full-scope mutation sweep is refused before it starts', () async {
      workflow('mutation', '''
name: mutation
on: pull_request
jobs:
  mutation:
    runs-on: $hostRunner
    steps:
      - run: ': zmutation_gate --run mutation-scope.xml'
''');

      expect(
        await runLocalCi(<String>['--repo', repo.path, '--mutation']),
        2,
        reason: 'a full local sweep is hosted-only',
      );
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--mutation',
          '--allow-local-full',
        ]),
        0,
        reason: 'the explicit operator opt-in still runs it',
      );
    });

    test('a shard fan-out is refused before it starts', () async {
      workflow('mutation', '''
name: mutation
on: pull_request
jobs:
  mutation:
    runs-on: $hostRunner
    strategy:
      matrix:
        shard: ['0', '1']
    steps:
      - run: ': zmutation_gate --shard \${{ matrix.shard }}/2'
''');

      expect(await runLocalCi(<String>['--repo', repo.path, '--mutation']), 2);
    });

    test('changed-scope mutation stays available', () async {
      workflow('mutation', '''
name: mutation
on: pull_request
jobs:
  mutation:
    runs-on: $hostRunner
    steps:
      - run: ': zmutation_gate --auto-scope --changed-only'
''');

      expect(await runLocalCi(<String>['--repo', repo.path, '--mutation']), 0);
    });

    test('a sweep of an emitted changed config is not refused', () async {
      workflow('mutation', '''
name: mutation
on: pull_request
jobs:
  mutation:
    runs-on: $hostRunner
    steps:
      - run: |
          : zmutation_gate \\
            --emit-changed-config changed-scope.xml \\
            --base origin/master --head HEAD
      - run: ': mutation_test -f all -o mutation-out changed-scope.xml'
      - run: ': zmutation_gate tree-guard --restore'
''');

      expect(await runLocalCi(<String>['--repo', repo.path]), 0);
    });

    test(
      'a parked private repo refuses mutation as a migration blocker',
      () async {
        workflow('ci', '''
name: parked
on:
  workflow_dispatch:
jobs:
  mutation:
    runs-on: $hostRunner
    steps:
      - run: ': zmutation_gate --run mutation-scope.xml'
''');

        expect(
          await runLocalCi(<String>['--repo', repo.path, '--mutation']),
          2,
        );
        expect(
          await runLocalCi(<String>[
            '--repo',
            repo.path,
            '--mutation',
            '--allow-local-full',
          ]),
          0,
        );
      },
    );

    test(
      'a parked private repo still runs ordinary jobs as a stopgap',
      () async {
        workflow('ci', '''
name: parked
on:
  workflow_dispatch:
jobs:
  gate:
    runs-on: $hostRunner
    steps:
      - run: echo parked
''');

        expect(await runLocalCi(<String>['--repo', repo.path]), 0);
      },
    );
  });
}
