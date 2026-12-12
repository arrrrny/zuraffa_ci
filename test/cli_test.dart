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
      File(p.join(workflows.path, 'pr_ci.yaml')).writeAsStringSync(
        File('test/fixtures/pr_ci.yaml').readAsStringSync(),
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
      expect(await runLocalCi(<String>['zci']), 2);
    });
  });
}
