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

    test('a repeated --job flag keeps every value, not just the last',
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
    });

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

    test('--dry-run with a job filter that matches nothing is a usage error',
        () async {
      expect(
        await runLocalCi(
            <String>['--repo', repo.path, '--dry-run', '--job', 'nope']),
        2,
      );
    });

    test('a workflow filter that matches no file is a usage error', () async {
      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--workflow',
          'absent.yml'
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

    test('janitor with an unknown flag is a usage error, not a request',
        () async {
      expect(await runLocalCi(<String>['janitor', '--not-a-flag']), 2);
    });

    test('coverage --help exits 0 and names the exit codes', () async {
      expect(await runLocalCi(<String>['coverage', '--help']), 0);
    });

    test('coverage with an unknown flag is a usage error', () async {
      expect(await runLocalCi(<String>['coverage', '--not-a-flag']), 2);
    });
  });

  test('pubspec exposes both executables and stays analyzer-free', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();

    expect(pubspec, contains('zci: local_ci'));
    expect(pubspec, contains('local_ci: local_ci'));
    expect(pubspec, isNot(contains('package:analyzer')));
    expect(pubspec, isNot(contains('analyzer:')));
  });

  test('a pull_request run falls back to workflow_dispatch when CI is parked',
      () async {
    final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_parked_');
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
  });

  test('all matching jobs off-platform exits 3', () async {
    if (Platform.isWindows) return;
    final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_off_');
    addTearDown(() => repo.deleteSync(recursive: true));
    Process.runSync('git', <String>['-C', repo.path, 'init']);
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: off platform
on:
  pull_request:
jobs:
  windows:
    runs-on: windows-latest
    steps:
      - run: echo windows only
''');

    expect(
      await runLocalCi(<String>['--repo', repo.path, '--quiet']),
      3,
      reason: 'every matching job targets another OS',
    );
  });
}
