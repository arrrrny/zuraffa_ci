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

  /// Resolves and publishes the package at [dir], redirecting output to [log].
  Future<PublishAttempt> publish(String dir, String log);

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
      final process = await _startStep(
        p.join(repo, script),
        args,
        workingDirectory: repo,
        environment: registry.isEmpty ? null : registry,
      );
      return await _boundedExit(process, sink, scriptTimeout);
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  @override
  Future<PublishAttempt> publish(String dir, String log) async {
    // The log is shared by every package and round of the run, so only the
    // bytes this attempt appends may decide `alreadyExists`.
    final before = File(log).existsSync() ? File(log).lengthSync() : 0;
    final sink = File(log).openWrite(mode: FileMode.append);
    try {
      Future<int> run(List<String> command) async {
        final process = await _startStep(
          command.first,
          command.sublist(1),
          workingDirectory: dir,
          environment: registry.isEmpty ? null : registry,
        );
        return _boundedExit(process, sink, publishTimeout);
      }

      final resolved = await run(<String>['dart', 'pub', 'get']);
      if (resolved != 0) {
        return PublishAttempt(exitCode: resolved);
      }
      final code = await run(<String>['dart', 'pub', 'publish', '--force']);
      if (code == 0) {
        return const PublishAttempt(exitCode: 0);
      }
      await sink.flush();
      return PublishAttempt(
        exitCode: code,
        alreadyExists: await alreadyExistsSince(log, before),
      );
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

/// Whether [log] gained a registry "already exists" answer after byte [from].
///
/// The publish log is shared across every package and round of a run, so an
/// answer from an earlier attempt is not this attempt's answer. Only the
/// bytes from [from] on are read, so a long shared log costs no more than
/// this attempt's own output.
Future<bool> alreadyExistsSince(String log, int from) async {
  final file = await File(log).open();
  try {
    final length = await file.length();
    if (length <= from) {
      return false;
    }
    await file.setPosition(from);
    final bytes = await file.read(length - from);
    return utf8.decode(bytes, allowMalformed: true).contains('already exists');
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

/// Starts [executable] with [arguments], in its own process group where the
/// host allows it.
Future<Process> _startStep(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  Map<String, String>? environment,
}) {
  final command = <String>[if (_hasSetsid) 'setsid', executable, ...arguments];
  return Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
    environment: environment,
  );
}

/// Runs [process] to its end, streaming its output into [sink], and kills it
/// at [timeout].
///
/// Answers the process exit code, or 124 (the `timeout` convention) when the
/// deadline fired and the process was killed. The step starts in its own
/// process group where the host allows it (see [_hasSetsid]), so the kill
/// takes its descendants too. A pipe a survivor still holds open is an
/// output-drain failure, not a failed release: a process that already exited
/// 0 answers 0.
Future<int> _boundedExit(Process process, IOSink sink, Duration timeout) async {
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
      _hasSetsid ? -process.pid : process.pid,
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
