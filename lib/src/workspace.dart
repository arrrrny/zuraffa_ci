/// The per-job filesystem a run's jobs execute in.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Where one job's steps run, and where its `$GITHUB_OUTPUT` / `$GITHUB_ENV`
/// live.
///
/// On GitHub every job gets a fresh checkout, so two jobs cannot see each
/// other's working files. Running several jobs at once locally needs the same
/// separation, and for a concrete reason: the mutation shards each write
/// `shard-config.xml` and `shard-out/` into their working directory, so a
/// shared tree would have shard 3 sweeping shard 7's partition and then writing
/// its report over shard 9's. The union check would still pass — the file names
/// line up — and only the numbers would be wrong.
///
/// A serial run keeps using the run root directly: it has the separation for
/// free, and paying for worktrees would change nothing.
class JobWorkspace {
  JobWorkspace({
    required this.root,
    required this.temp,
    required this.emit,
    this.worktree,
  });

  /// The directory a step's relative paths resolve against.
  final String root;

  /// Where this job's output/env files and step scripts are written.
  final Directory temp;

  /// Emits one line of this job's output.
  final void Function(String line) emit;

  /// The detached worktree backing [root], when the job needed its own.
  final Directory? worktree;
}

/// Creates and removes the per-job worktrees a parallel run needs.
///
/// A `git worktree` rather than a copy: the object database stays shared, so a
/// checkout costs a tree of small files instead of the repository's history,
/// while `.dart_tool` and every working file stay private to the job. That
/// matters because the mutation sweeps rewrite sources in place.
class JobWorktrees {
  JobWorktrees({required this.repoRoot, required this.runnerTemp});

  final String repoRoot;
  final Directory runnerTemp;

  final List<Directory> _created = <Directory>[];

  /// True when [repoRoot] has uncommitted changes.
  ///
  /// A worktree is created at `HEAD`, so it would not contain them and the job
  /// would grade a tree nobody asked about. The caller refuses rather than
  /// quietly grading the wrong commit.
  bool get hasUncommittedChanges {
    final result = Process.runSync(
      'git',
      <String>['-C', repoRoot, 'status', '--porcelain'],
    );
    if (result.exitCode != 0) return true;
    return result.stdout.toString().trim().isNotEmpty;
  }

  /// Creates a worktree for [label], returning the root it gives the job, or
  /// null when git refused.
  String? checkout(String label) {
    final directory = Directory(p.join(runnerTemp.path, 'jobs', slug(label)));
    directory.parent.createSync(recursive: true);
    if (directory.existsSync()) {
      Process.runSync(
        'git',
        <String>[
          '-C',
          repoRoot,
          'worktree',
          'remove',
          '--force',
          directory.path
        ],
      );
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    }
    final added = Process.runSync(
      'git',
      <String>[
        '-C',
        repoRoot,
        'worktree',
        'add',
        '--detach',
        directory.path,
        'HEAD'
      ],
    );
    if (added.exitCode != 0) return null;
    _created.add(directory);
    return directory.path;
  }

  /// Removes every worktree this runner created.
  void dispose({bool keep = false}) {
    for (final directory in _created) {
      if (!directory.existsSync()) continue;
      if (keep) continue;
      Process.runSync(
        'git',
        <String>[
          '-C',
          repoRoot,
          'worktree',
          'remove',
          '--force',
          directory.path
        ],
      );
      if (directory.existsSync()) {
        directory.deleteSync(recursive: true);
      }
    }
    _created.clear();
    // A removal git refused leaves `.git/worktrees` metadata pointing at a
    // directory that no longer exists; prune it so a later checkout is not
    // confused by the stale entry.
    if (!keep) {
      Process.runSync('git', <String>['-C', repoRoot, 'worktree', 'prune']);
    }
  }

  /// A filesystem-safe key for a job label such as `mutation_gate_shards
  /// [shard=0]`.
  static String slug(String label) =>
      label.replaceAll(RegExp(r'[^A-Za-z0-9_.-]+'), '-');
}
