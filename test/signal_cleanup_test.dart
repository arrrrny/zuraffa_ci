import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// End-to-end: a real SIGINT to the CLI must not leave the step's process
/// group, its worktrees or its temp tree behind.
void main() {
  test('SIGINT kills the step, removes worktrees and the temp tree', () async {
    final repo = Directory.systemTemp.createTempSync('zuraffa_ci_sig_');
    final tmp = Directory.systemTemp.createTempSync('zuraffa_ci_sigtmp_');
    addTearDown(() {
      if (repo.existsSync()) repo.deleteSync(recursive: true);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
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

    git(<String>['init', '-q']);
    git(<String>['config', 'user.email', 'test@example.com']);
    git(<String>['config', 'user.name', 'Test']);
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    final pidFile = p.join(repo.path, 'step.pid');
    final hostRunner = Platform.isMacOS
        ? 'macos-latest'
        : Platform.isWindows
        ? 'windows-latest'
        : 'ubuntu-latest';
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: signal
on:
  pull_request:
jobs:
  slow:
    runs-on: $hostRunner
    steps:
      - name: hold the step open
        run: |
          echo \$\$ > $pidFile
          sleep 60
''');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'fixture']);

    final process = await Process.start(
      Platform.resolvedExecutable,
      <String>[
        'run',
        'bin/local_ci.dart',
        '--repo',
        repo.path,
        '--quiet',
        '--merge-with',
        'HEAD',
      ],
      environment: <String, String>{
        ...Platform.environment,
        'TMPDIR': tmp.path,
      },
    );
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());

    final file = File(pidFile);
    for (var attempt = 0; attempt < 300 && !file.existsSync(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(file.existsSync(), isTrue, reason: 'the step never started');
    final stepPid = int.parse(file.readAsStringSync().trim());
    bool alive() =>
        Process.runSync('bash', <String>[
          '-c',
          'kill -0 $stepPid 2>/dev/null',
        ]).exitCode ==
        0;

    process.kill(ProcessSignal.sigint);
    expect(await process.exitCode, 130);

    for (var attempt = 0; attempt < 50 && alive(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(alive(), isFalse, reason: 'the step process survived the abort');

    final worktrees = Process.runSync('git', <String>[
      '-C',
      repo.path,
      'worktree',
      'list',
      '--porcelain',
    ]).stdout.toString();
    expect('worktree '.allMatches(worktrees).length, 1);
    final metadata = Directory(p.join(repo.path, '.git', 'worktrees'));
    expect(
      metadata.existsSync() ? metadata.listSync() : <FileSystemEntity>[],
      isEmpty,
      reason: 'stale worktree metadata was not pruned',
    );
    expect(
      tmp.listSync().where(
        (entity) => p.basename(entity.path).startsWith('zuraffa_ci_'),
      ),
      isEmpty,
      reason: 'the runner temp tree survived the abort',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
