import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The worktree paths git has registered for [repo].
///
/// A removed directory can outlive its registration: only `git worktree
/// remove` (or prune) clears the entry, so an assertion on the filesystem
/// alone cannot see whether the removal really ran.
List<String> registeredWorktrees(Directory repo) {
  final result = Process.runSync('git', <String>[
    '-C',
    repo.path,
    'worktree',
    'list',
    '--porcelain',
  ]);
  expect(result.exitCode, 0);
  return <String>[
    for (final line in (result.stdout as String).split('\n'))
      if (line.startsWith('worktree ')) line.substring('worktree '.length),
  ];
}

/// A git repository with one commit, so a worktree can be checked out.
Directory gitRepo() {
  final dir = Directory.systemTemp.createTempSync('zuraffa_ci_ws_');
  Process.runSync('git', <String>['-C', dir.path, 'init', '-q']);
  Process.runSync('git', <String>[
    '-C',
    dir.path,
    'config',
    'user.email',
    't@x',
  ]);
  Process.runSync('git', <String>['-C', dir.path, 'config', 'user.name', 't']);
  File(p.join(dir.path, 'tracked.txt')).writeAsStringSync('committed\n');
  Process.runSync('git', <String>['-C', dir.path, 'add', '-A']);
  Process.runSync('git', <String>['-C', dir.path, 'commit', '-qm', 'base']);
  return dir;
}

void main() {
  late Directory repo;
  late Directory temp;

  setUp(() {
    repo = gitRepo();
    temp = Directory.systemTemp.createTempSync('zuraffa_ci_wt_');
  });

  tearDown(() {
    JobWorktrees(repoRoot: repo.path, runnerTemp: temp).dispose();
    for (final dir in <Directory>[repo, temp]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });

  group('JobWorktrees', () {
    test('gives each job a checkout that shares the object database', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final first = worktrees.checkout('job a');
      final second = worktrees.checkout('job b');

      expect(first, isNot(equals(second)));
      expect(
        File(p.join(first!, 'tracked.txt')).readAsStringSync(),
        'committed\n',
      );
      expect(File(p.join(second!, 'tracked.txt')).existsSync(), isTrue);
      // A worktree, not a copy: one `.git` directory, reached by a file.
      expect(File(p.join(first, '.git')).existsSync(), isTrue);
      expect(Directory(p.join(first, '.git')).existsSync(), isFalse);
    });

    test('two jobs cannot see one another\'s working files', () {
      // This is the whole reason the isolation exists: the mutation shards each
      // write `shard-config.xml` and `shard-out/` beside themselves.
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final first = worktrees.checkout('job a')!;
      final second = worktrees.checkout('job b')!;

      File(p.join(first, 'shard-config.xml')).writeAsStringSync('shard a\n');
      File(p.join(second, 'shard-config.xml')).writeAsStringSync('shard b\n');

      expect(
        File(p.join(first, 'shard-config.xml')).readAsStringSync(),
        'shard a\n',
      );
      expect(
        File(p.join(second, 'shard-config.xml')).readAsStringSync(),
        'shard b\n',
      );
      // ... and neither wrote into the repository it came from.
      expect(File(p.join(repo.path, 'shard-config.xml')).existsSync(), isFalse);
    });

    test('dispose removes the worktrees it made', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;
      worktrees.dispose();
      expect(Directory(checkout).existsSync(), isFalse);
    });

    test('keep leaves them for inspection', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;
      worktrees.dispose(keep: true);
      expect(Directory(checkout).existsSync(), isTrue);
    });

    test('an uncommitted tree is reported, because a worktree is at HEAD', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      expect(worktrees.hasUncommittedChanges, isFalse);

      File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('dirty\n');
      expect(worktrees.hasUncommittedChanges, isTrue);

      final checkout = worktrees.checkout('job a')!;
      // The worktree holds HEAD, not the dirty working file: grading it would
      // grade a tree the caller never asked about.
      expect(
        File(p.join(checkout, 'tracked.txt')).readAsStringSync(),
        'committed\n',
      );
    });

    test('slug makes a job label safe for a path', () {
      expect(
        JobWorktrees.slug('mutation_gate_shards [shard=0]'),
        'mutation_gate_shards-shard-0-',
      );
      expect(JobWorktrees.slug('test'), 'test');
      expect(JobWorktrees.slug('a/b:c d'), 'a-b-c-d');
    });

    test('a checkout git refused is null', () {
      final notRepo = Directory.systemTemp.createTempSync('zuraffa_ci_nr_');
      addTearDown(() => notRepo.deleteSync(recursive: true));

      final worktrees = JobWorktrees(repoRoot: notRepo.path, runnerTemp: temp);

      expect(worktrees.checkout('job a'), isNull);
    });

    test('a failed git status is treated as dirty', () {
      final notRepo = Directory.systemTemp.createTempSync('zuraffa_ci_nr2_');
      addTearDown(() => notRepo.deleteSync(recursive: true));

      final worktrees = JobWorktrees(repoRoot: notRepo.path, runnerTemp: temp);

      expect(worktrees.hasUncommittedChanges, isTrue);
    });

    test('a repeated checkout replaces the directory it made before', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final first = worktrees.checkout('job a')!;
      File(p.join(first, 'stale.txt')).writeAsStringSync('x');

      final second = worktrees.checkout('job a')!;

      expect(second, first);
      expect(File(p.join(second, 'stale.txt')).existsSync(), isFalse);
      expect(File(p.join(second, 'tracked.txt')).existsSync(), isTrue);
    });

    test('colliding naive slugs never remove a live sibling worktree', () {
      // `build [target=a/b]` and `build [target=a:b]` both slug to
      // `build-target-a-b-`: a path built from the slug alone makes the second
      // checkout `git worktree remove --force` the first job's in-flight tree.
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final first = worktrees.checkout('build [target=a/b]')!;
      File(p.join(first, 'in-flight.txt')).writeAsStringSync('live');

      final second = worktrees.checkout('build [target=a:b]')!;

      expect(second, isNot(first));
      expect(
        File(p.join(first, 'in-flight.txt')).existsSync(),
        isTrue,
        reason: 'the second job must not remove the first job\'s worktree',
      );
      expect(File(p.join(second, 'tracked.txt')).existsSync(), isTrue);
    });

    test('the same label in two workflows gets distinct worktrees', () {
      // `verify` exists in more than one workflow of a run; scoping by label
      // alone would make the second workflow's checkout remove the first's.
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final first = worktrees.checkout('verify', workflowFile: 'ci.yaml')!;
      File(p.join(first, 'in-flight.txt')).writeAsStringSync('live');

      final second = worktrees.checkout(
        'verify',
        workflowFile: 'mutation.yaml',
      )!;

      expect(second, isNot(first));
      expect(File(p.join(first, 'in-flight.txt')).existsSync(), isTrue);
    });

    test('a job key is deterministic and scoped by workflow', () {
      // The exact key is a golden: the digest is what keeps colliding slugs
      // apart, and a job must keep its path across runs.
      expect(JobWorktrees.jobKey('ci.yaml', 'verify'), 'verify-02ffe3acac66');
      expect(JobWorktrees.jobKey('', 'test'), 'test-dbebd10e61bc');
      expect(
        JobWorktrees.jobKey('ci.yaml', 'build [target=a/b]'),
        isNot(JobWorktrees.jobKey('ci.yaml', 'build [target=a:b]')),
      );
      expect(
        JobWorktrees.jobKey('ci.yaml', 'verify'),
        isNot(JobWorktrees.jobKey('mutation.yaml', 'verify')),
      );
    });

    test('slug keeps every allowed character and folds the rest', () {
      // Every character class in the pattern has a witness: a '+' is folded,
      // and each allowed class ('A', '9', '_', '.', '-') survives.
      expect(JobWorktrees.slug('a+b'), 'a-b');
      expect(JobWorktrees.slug('A9_.-'), 'A9_.-');
    });

    test('dispose deregisters the worktrees it removes', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;

      worktrees.dispose();

      expect(Directory(checkout).existsSync(), isFalse);
      expect(
        registeredWorktrees(repo).where((path) => path.startsWith(temp.path)),
        isEmpty,
      );
    });

    test('dispose prunes a registration whose directory is already gone', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;
      // The directory dies without git noticing: only `worktree prune` can
      // clear the registration, so a disposed runner leaves nothing behind.
      Directory(checkout).deleteSync(recursive: true);

      worktrees.dispose();

      expect(registeredWorktrees(repo), isNot(contains(checkout)));
    });

    test('dispose deletes a directory git no longer owns', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;
      // Deregister behind its back, then put a directory back at the path:
      // git now refuses the removal, so only the fallback delete can clean it.
      final remove = Process.runSync('git', <String>[
        '-C',
        repo.path,
        'worktree',
        'remove',
        '--force',
        checkout,
      ]);
      expect(remove.exitCode, 0);
      expect(registeredWorktrees(repo), isNot(contains(checkout)));
      final leftover = Directory(checkout)..createSync(recursive: true);
      File(p.join(leftover.path, 'stale.txt')).writeAsStringSync('x');

      worktrees.dispose();

      expect(leftover.existsSync(), isFalse);
    });

    test('checkout makes the jobs directory even when git refuses', () {
      final notRepo = Directory.systemTemp.createTempSync('zuraffa_ci_nr3_');
      addTearDown(() => notRepo.deleteSync(recursive: true));
      final worktrees = JobWorktrees(repoRoot: notRepo.path, runnerTemp: temp);

      expect(worktrees.checkout('job a'), isNull);

      expect(Directory(p.join(temp.path, 'jobs')).existsSync(), isTrue);
    });

    test('dispose prunes a registration whose directory vanished', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      final checkout = worktrees.checkout('job a')!;
      // Gone behind git's back: the loop skips it, so only prune can drop the
      // stale registration.
      Directory(checkout).deleteSync(recursive: true);

      worktrees.dispose();

      expect(
        registeredWorktrees(repo).where((path) => path.startsWith(temp.path)),
        isEmpty,
      );
    });

    test('dispose is safe to call twice', () {
      final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
      worktrees.checkout('job a');
      worktrees.dispose();

      expect(worktrees.dispose, returnsNormally);
    });
  });
}
