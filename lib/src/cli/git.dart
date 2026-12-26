part of '../cli.dart';

/// Creates a detached worktree at `HEAD` and merges [ref] into it, returning
/// the directory. A conflict is reported and returns null.
Future<Directory?> _mergeWorktree(
  String repoRoot,
  String ref,
  Directory runnerTemp,
) async {
  final directory = Directory(p.join(runnerTemp.path, 'merge'));
  final added = await _git(repoRoot, <String>[
    'worktree',
    'add',
    '--detach',
    directory.path,
    'HEAD',
  ]);
  if (added.exitCode != 0) {
    stderr.writeln(
      'local_ci: could not create the merge worktree\n${added.stderr}',
    );
    return null;
  }
  final merged = await _git(directory.path, <String>[
    'merge',
    '--no-edit',
    ref,
  ]);
  if (merged.exitCode != 0) {
    stderr.writeln(
      'local_ci: merging $ref produced conflicts — the PR is not mergeable\n${merged.stdout}${merged.stderr}',
    );
    await _git(repoRoot, <String>[
      'worktree',
      'remove',
      '--force',
      directory.path,
    ]);
    return null;
  }
  return directory;
}

String? _resolveRepoRoot(String candidate) {
  for (var attempt = 0; attempt < 5; attempt++) {
    final result = _gitSync(candidate, const <String>[
      'rev-parse',
      '--show-toplevel',
    ]);
    if (result != null && result.isNotEmpty) return result;
    if (attempt < 4) sleep(const Duration(milliseconds: 100));
  }
  return null;
}

/// GitHub's `base_ref` is the branch NAME (`master`), while `--base` names a
/// git ref (`origin/master`) so `git merge-base` can read it. Strip the remote
/// prefix the workflows add back themselves.
String? _branchName(String? ref) {
  if (ref == null) return null;
  for (final prefix in const <String>[
    'origin/',
    'refs/heads/',
    'refs/remotes/',
  ]) {
    if (ref.startsWith(prefix)) {
      return _branchName(ref.substring(prefix.length));
    }
  }
  return ref.startsWith('remotes/') ? _branchName(ref.substring(8)) : ref;
}

String? _gitOutput(String repoRoot, List<String> arguments) =>
    _gitSync(repoRoot, arguments);

String? _gitSync(String repoRoot, List<String> arguments) {
  final result = Process.runSync('git', <String>['-C', repoRoot, ...arguments]);
  if (result.exitCode != 0) return null;
  return result.stdout.toString().trim();
}

Future<ProcessResult> _git(String repoRoot, List<String> arguments) =>
    Process.run('git', <String>['-C', repoRoot, ...arguments]);
