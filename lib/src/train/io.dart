/// The train's side effects: the injected IO seam, its local
/// implementation, and the bounded process runner they share.
part of '../train_runner.dart';

/// The result of one publish attempt.
class PublishAttempt {
  const PublishAttempt({required this.exitCode, this.alreadyExists = false});

  /// The process exit code.
  final int exitCode;

  /// Whether the registry answered "already exists" — an earlier leg of this
  /// train published it, which is success rather than failure.
  final bool alreadyExists;

  /// Whether the attempt succeeded.
  bool get succeeded => exitCode == 0 || alreadyExists;
}

/// The side effects the train performs.
abstract class TrainIo {
  /// The current branch of [repo].
  Future<String> branch(String repo);

  /// The porcelain lines of [repo], untracked files included.
  Future<List<String>> dirtyPaths(String repo);

  /// Fast-forwards [repo] from origin, answering whether it could.
  Future<bool> pull(String repo, String branch);

  /// Commits every tracked change in [repo].
  Future<void> commit(String repo, String message);

  /// Pushes [repo]'s current branch.
  Future<void> push(String repo);

  /// Writes the local tag [tag] in [repo].
  Future<void> writeTag(String repo, String tag);

  /// Pushes [tag] to [repo]'s remote, answering whether the remote accepted it.
  Future<bool> pushTag(String repo, String tag);

  /// Moves [tag] onto the checked-out commit on the remote.
  ///
  /// A plain tag push is rejected when the remote already carries the tag — an
  /// earlier train pass on another registry tagged the same version at an older
  /// commit. The tag has to name the tree that was published, so this rewrites
  /// it rather than leaving it pointing at a different release.
  Future<bool> forcePushTag(String repo, String tag);

  /// Whether [tag] exists on [repo]'s remote.
  Future<bool> tagOnRemote(String repo, String tag);

  /// Runs a repo script, redirecting its output to [log].
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  );

  /// Resolves and publishes the package at [dir] from a pristine clone of its
  /// HEAD commit, redirecting output to [log]. [skipGates] bypasses the format
  /// check when the train was given --skip; the clean clone and the lockfile
  /// verification still run.
  Future<PublishAttempt> publish(
    String dir,
    String log, {
    bool skipGates = false,
  });

  /// Writes [content] to [path].
  Future<void> writeFile(String path, String content);
}

/// The filesystem and process side effects, for real.
class LocalTrainIo implements TrainIo {
  const LocalTrainIo({
    this.registry = const <String, String>{},
    this.scriptTimeout = const Duration(minutes: 60),
    this.publishTimeout = const Duration(minutes: 20),
  });

  /// The registry the generic publisher targets, as environment overrides.
  final Map<String, String> registry;

  /// The deadline one repo script gets before it is killed (exit 124).
  final Duration scriptTimeout;

  /// The deadline one publish subprocess gets before it is killed.
  final Duration publishTimeout;

  Future<ProcessResult> _git(String repo, List<String> args) =>
      Process.run('git', <String>['-C', repo, ...args]);

  @override
  Future<String> branch(String repo) async {
    final result = await _git(repo, <String>[
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ]);
    return (result.stdout as String).trim();
  }

  @override
  Future<List<String>> dirtyPaths(String repo) async {
    final result = await _git(repo, <String>['status', '--porcelain']);
    return const LineSplitter()
        .convert(result.stdout as String)
        .where((line) => line.isNotEmpty)
        .toList();
  }

  @override
  Future<bool> pull(String repo, String branch) async {
    final result = await _git(repo, <String>[
      'pull',
      '-q',
      '--no-rebase',
      '--ff-only',
      'origin',
      branch,
    ]);
    return result.exitCode == 0;
  }

  @override
  Future<void> commit(String repo, String message) async {
    final arguments = <String>['commit', '-qam', message];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<void> push(String repo) async {
    final arguments = <String>['push', '-q', 'origin', 'HEAD'];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<void> writeTag(String repo, String tag) async {
    final arguments = <String>['tag', '-f', tag];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<bool> pushTag(String repo, String tag) async {
    final result = await _git(repo, <String>['push', '-q', 'origin', tag]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> forcePushTag(String repo, String tag) async {
    final result = await _git(repo, <String>[
      'push',
      '-q',
      '-f',
      'origin',
      tag,
    ]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> tagOnRemote(String repo, String tag) async {
    final result = await _git(repo, <String>[
      'ls-remote',
      '--tags',
      'origin',
      tag,
    ]);
    final out = (result.stdout as String).trim();
    return result.exitCode == 0 && out.isNotEmpty;
  }

  @override
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  ) async {
    final sink = File(log).openWrite(mode: FileMode.append);
    try {
      final step = await _startStep(
        p.join(repo, script),
        args,
        workingDirectory: repo,
        environment: registry.isEmpty ? null : registry,
      );
      return await _boundedExit(
        step.process,
        sink,
        scriptTimeout,
        killGroup: step.killGroup,
      );
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  @override
  Future<PublishAttempt> publish(
    String dir,
    String log, {
    bool skipGates = false,
  }) async {
    // The log is shared by every package and round of the run, so only the
    // bytes this attempt appends may decide `alreadyExists`.
    final before = File(log).existsSync() ? File(log).lengthSync() : 0;
    final sink = File(log).openWrite(mode: FileMode.append);
    try {
      /// Runs [command] in [workingDirectory], streaming to the shared log and
      /// bounded by [publishTimeout]. Dart steps get the registry environment;
      /// git steps use [runGit] and inherit the full environment instead.
      Future<int> run(
        List<String> command,
        String workingDirectory, {
        Map<String, String>? environment,
      }) async {
        final step = await _startStep(
          command.first,
          command.sublist(1),
          workingDirectory: workingDirectory,
          environment: environment ?? (registry.isEmpty ? null : registry),
        );
        return _boundedExit(
          step.process,
          sink,
          publishTimeout,
          killGroup: step.killGroup,
        );
      }

      Future<int> runGit(List<String> command, String workingDirectory) async {
        final step = await _startStep(
          command.first,
          command.sublist(1),
          workingDirectory: workingDirectory,
          // git needs no registry overrides; inherit the full environment.
          environment: null,
        );
        return _boundedExit(
          step.process,
          sink,
          publishTimeout,
          killGroup: step.killGroup,
        );
      }

      // Publish from a pristine clone of the exact HEAD commit, never from the
      // maintainer's checkout: an untracked file or a local pubspec_overrides.yaml
      // must not reach the tarball, and the committed lockfile must still
      // resolve. The clone is removed in `finally` on every path, including a
      // deadline fire.
      final ProcessResult headResult = await _git(dir, <String>[
        'rev-parse',
        'HEAD',
      ]);
      final String head = (headResult.stdout as String).trim();
      if (head.isEmpty) {
        sink.writeln(
          'publishing from a clean clone failed: $dir is not a git checkout '
          '(rev-parse HEAD produced no commit)',
        );
        return const PublishAttempt(exitCode: 128);
      }
      final clean = Directory.systemTemp.createTempSync('zci_train_clean_');
      try {
        // A package can live in a subdirectory of its repo — a federated
        // member (`packages/<member>/`) has no `.git` of its own, and
        // `git clone` only accepts a git root: clone the repo root and run
        // the steps in the clone's mirror of the subdirectory instead.
        final ProcessResult prefixResult = await _git(dir, <String>[
          'rev-parse',
          '--show-prefix',
        ]);
        final String prefix = (prefixResult.stdout as String).trim();
        final String cloneRoot;
        final String workDir;
        if (prefix.isEmpty) {
          cloneRoot = dir;
          workDir = clean.path;
        } else {
          final String toplevel =
              (await _git(dir, <String>[
                    'rev-parse',
                    '--show-toplevel',
                  ])).stdout.trim()
                  as String;
          cloneRoot = toplevel;
          workDir = p.join(clean.path, prefix.substring(0, prefix.length - 1));
          sink.writeln(
            'publishing $head: $dir is a subdirectory of $cloneRoot, '
            'cloning the repo root',
          );
        }
        final cloned = await runGit(<String>[
          'git',
          'clone',
          '--quiet',
          '--no-hardlinks',
          cloneRoot,
          clean.path,
        ], cloneRoot);
        if (cloned != 0) return PublishAttempt(exitCode: cloned);
        final checkedOut = await runGit(<String>[
          'git',
          'checkout',
          '--quiet',
          '--detach',
          head,
        ], clean.path);
        if (checkedOut != 0) return PublishAttempt(exitCode: checkedOut);

        final flutter = await _declaresFlutter(workDir);
        final resolved = await run(
          flutter
              ? <String>['flutter', 'pub', 'get', '--enforce-lockfile']
              : <String>['dart', 'pub', 'get', '--enforce-lockfile'],
          workDir,
        );
        if (resolved != 0) return PublishAttempt(exitCode: resolved);

        if (skipGates) {
          sink.writeln(
            'format gate skipped (--skip): publishing $head from a clean clone',
          );
        } else {
          final formatted = await run(<String>[
            'dart',
            'format',
            '--output=none',
            '--set-exit-if-changed',
            '.',
          ], workDir);
          if (formatted != 0) return PublishAttempt(exitCode: formatted);
        }

        final published = await run(<String>[
          'dart',
          'pub',
          'publish',
          '--force',
        ], workDir);
        if (published == 0) return const PublishAttempt(exitCode: 0);
        await sink.flush();
        return PublishAttempt(
          exitCode: published,
          alreadyExists: await alreadyExistsSince(log, before),
        );
      } finally {
        _removeTree(clean);
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  @override
  Future<void> writeFile(String path, String content) async {
    File(path).writeAsStringSync(content);
  }
}

/// Whether the pubspec at [dir] declares Flutter — a `flutter:` section or a
/// dependency with `sdk: flutter` — which needs `flutter pub get` instead of
/// `dart pub get`.
Future<bool> _declaresFlutter(String dir) async {
  final pubspec = File(p.join(dir, 'pubspec.yaml'));
  if (!pubspec.existsSync()) return false;
  final Object? document;
  try {
    document = loadYaml(pubspec.readAsStringSync());
  } on YamlException {
    return false;
  }
  if (document is! Map) return false;
  if (document['flutter'] != null) return true;
  for (final section in const <String>[
    'dependencies',
    'dev_dependencies',
    'dependency_overrides',
  ]) {
    final declared = document[section];
    if (declared is! Map) continue;
    for (final entry in declared.entries) {
      final value = entry.value;
      if (value is Map && value['sdk'] == 'flutter') return true;
    }
  }
  return false;
}

/// Removes [dir] and its contents, best-effort: a scratch tree that will not
/// delete must not fail the publish it served.
void _removeTree(Directory dir) {
  try {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  } on FileSystemException {
    // The clone is scratch; a failed delete must not mask the publish's own
    // outcome, which the caller already has.
  }
}

/// Matches a pub registry duplicate-version answer (case-insensitive).
final _registryAlreadyExists = RegExp(
  r'(?:version\s+\S+\s+of\s+package\s+\S+\s+already\s+exists|'
  r'already\s+exists\s+on\s+(?:the\s+)?(?:server|registry|pub\.dev|pub\.zuzu\.dev)|'
  r'already\s+exists\.?\s*(?:versions?\s+are\s+immutable|cannot\s+be\s+overwritten))',
  caseSensitive: false,
);

/// Lines that are a local/tag/filesystem collision, not a registry answer.
final _notRegistryAlreadyExists = RegExp(
  r'^\s*(?:error:\s+tag\s+|fatal:|mkdir:|FileSystemException)',
  caseSensitive: false,
);

/// Whether [log] gained a registry "already exists" answer after byte [from].
///
/// The publish log is shared across every package and round of a run, so an
/// answer from an earlier attempt is not this attempt's answer. Only the
/// bytes from [from] on are read, so a long shared log costs no more than
/// this attempt's own output. Only registry duplicate-version phrases count:
/// a local `error: tag ... already exists` / `fatal:` / `mkdir:` collision is
/// not a successful publish.
Future<bool> alreadyExistsSince(String log, int from) async {
  final file = await File(log).open();
  try {
    final length = await file.length();
    if (length <= from) {
      return false;
    }
    await file.setPosition(from);
    final bytes = await file.read(length - from);
    final chunk = utf8.decode(bytes, allowMalformed: true);
    for (final line in chunk.split('\n')) {
      if (_notRegistryAlreadyExists.hasMatch(line)) {
        continue;
      }
      if (_registryAlreadyExists.hasMatch(line)) {
        return true;
      }
    }
    return false;
  } finally {
    await file.close();
  }
}

/// Throws a [ProcessException] carrying git's stderr when [result] failed.
void _requireSuccess(ProcessResult result, List<String> arguments) {
  if (result.exitCode != 0) {
    throw ProcessException(
      'git',
      arguments,
      (result.stderr as String).trim(),
      result.exitCode,
    );
  }
}

/// One summary line for a failed git step: the command and git's stderr.
String _gitFailure(ProcessException error) {
  final reason = error.message.trim().replaceAll('\n', ' ');
  return 'git ${error.arguments.join(' ')} failed: $reason';
}

/// The `timeout` convention exit code: the deadline fired and the step died.
const int _timeoutExit = 124;

/// Whether this host has `setsid`, which starts a step in its own process
/// group so a deadline can take its whole tree down, not just the direct
/// child.
final bool _hasSetsid = () {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>['setsid']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();

/// Whether [name] resolves on this host's PATH.
String? _which(String name) {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>[name]).exitCode == 0 ? name : null;
  } on ProcessException {
    return null;
  }
}

/// Builds the argv that starts [executable] with [arguments] in its own
/// process group, so a deadline can take the whole tree down, and whether the
/// child leads a group (kill the group on timeout rather than the bare pid).
/// Pure: the host probes arrive as arguments so the decision is testable
/// without touching PATH or Platform. Null means the host has no mechanism and
/// the step runs ungrouped, so the timeout then kills only the direct child.
///
/// `setsid` covers the hosts that ship it. macOS alone ships neither `setsid`
/// nor a process-group API in dart:io, so a `python3` setpgid helper stands
/// in when present — but `os.setpgid` is Unix-only, so on Windows the helper
/// is never used and the step runs ungrouped (the pre-fix behavior).
({List<String> command, bool killGroup})? buildGroupCommand({
  required bool hasSetsid,
  required bool isWindows,
  required String? python3,
  required String executable,
  required List<String> arguments,
}) {
  if (hasSetsid) {
    return (
      command: <String>['setsid', executable, ...arguments],
      killGroup: true,
    );
  }
  // os.setpgid is Unix-only; never wrap a Windows step in the helper (it would
  // die with AttributeError before execvp) — Windows runs ungrouped.
  if (!isWindows && python3 != null) {
    const script =
        'import os,sys; os.setpgid(0,0); os.execvp(sys.argv[1], sys.argv[1:])';
    return (
      command: <String>[python3, '-c', script, executable, ...arguments],
      killGroup: true,
    );
  }
  return null;
}

({List<String> command, bool killGroup})? _groupCommand(
  String executable,
  List<String> arguments,
) {
  return buildGroupCommand(
    hasSetsid: _hasSetsid,
    isWindows: Platform.isWindows,
    python3: _which('python3'),
    executable: executable,
    arguments: arguments,
  );
}

/// Resolves the bare name [executable] against [path] (a PATH-style string)
/// so an injected child PATH wins over the parent's for the executable — the
/// process still inherits the full child environment, only the lookup moves
/// into it. Answers null when [executable] is not a bare name, when
/// [environment] carries no PATH, when the host is Windows, or when no
/// executable by that name is found, leaving the usual resolution in place.
String? _resolveInPath(String executable, String? path) {
  if (path == null ||
      Platform.isWindows ||
      executable.contains('/') ||
      executable.contains(':')) {
    return null;
  }
  for (final dir in path.split(Platform.pathSeparator)) {
    if (dir.isEmpty) continue;
    final candidate = p.join(dir, executable);
    if (!File(candidate).existsSync()) continue;
    final probe = Process.runSync('/bin/sh', <String>[
      '-c',
      'test -x "\$1"',
      'sh',
      candidate,
    ]);
    if (probe.exitCode == 0) return candidate;
  }
  return null;
}

/// Starts [executable] with [arguments] under the injected [environment],
/// resolving the executable through the child's own PATH and putting it in
/// its own process group where the host allows, so a deadline takes the whole
/// tree down. Answers the process and whether it leads a group.
Future<({Process process, bool killGroup})> _startStep(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  Map<String, String>? environment,
}) async {
  final resolved =
      _resolveInPath(executable, environment?['PATH']) ?? executable;
  final group = _groupCommand(resolved, arguments);
  final command = group?.command ?? <String>[resolved, ...arguments];
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
    environment: environment,
  );
  return (process: process, killGroup: group?.killGroup ?? false);
}

/// Runs [process] to its end, streaming its output into [sink], and kills it
/// at [timeout] — the whole group when [killGroup] is set.
///
/// Answers the process exit code, or 124 (the `timeout` convention) when the
/// deadline fired and the process was killed. The step leads a process group
/// where the host allows (see [_groupCommand]), so the kill takes its
/// descendants too. A pipe a survivor still holds open is an output-drain
/// failure, not a failed release: a process that already exited 0 answers 0.
Future<int> _boundedExit(
  Process process,
  IOSink sink,
  Duration timeout, {
  bool killGroup = false,
}) async {
  // `forEach` drains without closing the sink: `pipe` would close it, and the
  // sink is shared by both streams and the caller's finally.
  var draining = true;
  final output = Future.wait(<Future<void>>[
    process.stdout.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
    process.stderr.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
  ]);
  try {
    await output.timeout(timeout);
    return await process.exitCode;
  } on TimeoutException {
    // The direct child is the release script; `dart pub publish`, git and
    // their children are descendants, so signal the whole group.
    Process.killPid(
      killGroup ? -process.pid : process.pid,
      ProcessSignal.sigkill,
    );
    int? exit;
    try {
      exit = await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      exit = null;
    }
    // One bounded chance for the killed tree's output to reach the log.
    try {
      await output.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // A survivor outside the group still holds the pipe: the tail is lost.
    }
    return exit == null || exit < 0 ? _timeoutExit : exit;
  } finally {
    // A stream that outlives the deadline must not write into a sink the
    // caller is about to close.
    draining = false;
  }
}
