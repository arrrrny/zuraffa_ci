import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A git repository with one commit, so a worktree can be checked out.
Directory gitRepo() {
  final dir = Directory.systemTemp.createTempSync('zuraffa_ci_ws_');
  Process.runSync('git', <String>['-C', dir.path, 'init', '-q']);
  Process.runSync(
      'git', <String>['-C', dir.path, 'config', 'user.email', 't@x']);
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
      expect(File(p.join(first!, 'tracked.txt')).readAsStringSync(),
          'committed\n');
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

      expect(File(p.join(first, 'shard-config.xml')).readAsStringSync(),
          'shard a\n');
      expect(File(p.join(second, 'shard-config.xml')).readAsStringSync(),
          'shard b\n');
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
      expect(File(p.join(checkout, 'tracked.txt')).readAsStringSync(),
          'committed\n');
    });

    test('slug makes a job label safe for a path', () {
      expect(JobWorktrees.slug('mutation_gate_shards [shard=0]'),
          'mutation_gate_shards-shard-0-');
      expect(JobWorktrees.slug('test'), 'test');
    });
  });
}
