/// `zci run` — wrap any command and leave one document an agent can poll.
///
/// The shape exists because a runner agent backgrounding `dart test` has
/// nothing to read: the suite writes its counters with `\r`, so a log tail
/// shows nothing until a line ends, and no process says whether the run is
/// working or hung. This command streams the output *as it arrives*, parses the
/// counters the commands in this fleet actually print, and replaces one JSON
/// document at every update — the same field names `zci status --json` uses, so
/// a reader that knows one surface knows both.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'status.dart';
part 'command_progress_state.dart';

/// Runs `zci run`, returning the command's exit code.
Future<int> runCommand(
  List<String> arguments, {
  void Function(String line)? emit,
  void Function(String line)? emitError,
  SpawnFn? spawn,
  DateTime Function()? now,
  Duration heartbeat = const Duration(seconds: 15),
  Duration sampleWindow = const Duration(seconds: 1),
  void Function(String path, String document)? writeStatus,
  Future<Duration?> Function(int pid)? cpuTime,
}) async {
  final out = emit ?? (line) => stdout.writeln(line);
  final err = emitError ?? (line) => stderr.writeln(line);
  final parser = ArgParser()
    ..addOption('status', help: 'Write the status document here.')
    ..addOption(
      'log',
      help: 'Write the command output here, flushed per write.',
    )
    ..addOption('profile', help: 'Override the detected command profile.')
    ..addOption('cwd', help: 'Working directory for the command.')
    ..addOption(
      'heartbeat-seconds',
      help: 'How long silence must last before a heartbeat is written.',
    )
    ..addOption('max-seconds', help: 'Stop the command after this long.')
    ..addOption('kill-after', help: 'How long after the stop to kill outright.')
    ..addFlag('quiet', negatable: false, help: 'Do not echo the output.')
    ..addFlag('json', negatable: false, help: 'Print the final document.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    err('run: ${error.message}');
    err(parser.usage);
    return 2;
  }
  if (args['help'] as bool) {
    out(parser.usage);
    return 0;
  }

  final command = args.rest;
  if (command.isEmpty) {
    err('run: a command is required, after `--`');
    err(parser.usage);
    return 2;
  }

  final heartbeatSeconds = _positiveInt(
    args['heartbeat-seconds'] as String?,
    fallback: heartbeat.inSeconds,
  );
  final maxSeconds = _positiveInt(args['max-seconds'] as String?, fallback: 0);
  final killAfterSeconds = _positiveInt(
    args['kill-after'] as String?,
    fallback: 10,
  );
  if (heartbeatSeconds == null ||
      maxSeconds == null ||
      killAfterSeconds == null) {
    err(
      'run: --heartbeat-seconds, --max-seconds and --kill-after need '
      'positive numbers',
    );
    return 2;
  }

  final profileOption = args['profile'] as String?;
  final profile = profileOption == null
      ? profileFor(command)
      : CommandProfile.values.firstWhere(
          (value) => value.name == profileOption,
          orElse: () => profileFor(command),
        );

  final statusPath = args['status'] as String?;
  final logPath = args['log'] as String?;
  final clock = now ?? DateTime.now;
  final startedAt = clock();
  final quiet = args['quiet'] as bool;
  final wantsJson = args['json'] as bool;
  final counter = CommandCounter(profile);
  final sink = statusPath == null ? null : (writeStatus ?? _writeAtomically);

  var processPid = 0;
  var lastOutputAt = startedAt;
  var alive = true;
  var finished = false;

  void publish({
    required OperationVerdict verdict,
    int? exitCode,
    Duration? cpu,
    bool timedOut = false,
    String? detail,
  }) {
    if (sink == null || statusPath == null) {
      return;
    }
    final elapsed = clock().difference(startedAt);
    final silent = clock().difference(lastOutputAt);
    try {
      sink(
        statusPath,
        jsonEncode(<String, Object?>{
          'command': command.join(' '),
          'profile': profile.name,
          'pid': processPid,
          'alive': alive,
          'verdict': verdict.name,
          'phase': counter.phase,
          'elapsedSeconds': elapsed.inSeconds,
          'cpuSeconds': cpu?.inSeconds,
          'lastOutputAgeSeconds': silent.inSeconds,
          'done': counter.completed,
          'total': null,
          'failed': counter.failed,
          'etaSeconds': null,
          'exitCode': exitCode,
          'timedOut': timedOut,
          'logPath': logPath,
          'detail': ?detail,
        }),
      );
    } on FileSystemException catch (error) {
      // A document that cannot be written is a report, never a crash: the
      // command this wrapper watches must not be orphaned by a broken sink.
      err('[run] status: ${error.message}: ${error.path}');
    }
  }

  var logFile = logPath == null ? null : File(logPath);
  try {
    logFile?.parent.createSync(recursive: true);
  } on FileSystemException catch (error) {
    // A log that cannot even be opened disables logging; it never kills the
    // wrapper and leaves the command running unwatched.
    err('run: cannot write the log: ${error.message}: ${error.path}');
    logFile = null;
  }

  final RunHandle handle;
  try {
    handle = await (spawn ?? spawnLocal)(
      command,
      workingDirectory: args['cwd'] as String?,
    );
  } on ProcessException catch (error) {
    // A command that cannot start is as visible as one that runs: the document
    // says why, and the exit code is the shell's "command not found".
    alive = false;
    publish(
      verdict: OperationVerdict.unknown,
      exitCode: 127,
      detail: '${error.message}: ${command.first}',
    );
    err('run: ${error.message}: ${command.first}');
    return 127;
  }
  processPid = handle.pid;

  void observe(List<int> chunk) {
    counter.feed(chunk);
    lastOutputAt = clock();
    try {
      // Appended and flushed per write: a `tail -f` on the log must see what
      // arrived, which is exactly what the buffered-log workaround could not
      // do. Bytes, not text, so a multi-byte character split across two chunks
      // is written exactly once.
      logFile?.writeAsBytesSync(chunk, mode: FileMode.append, flush: true);
      if (!quiet) {
        final text = utf8.decode(chunk, allowMalformed: true).trimRight();
        if (text.isNotEmpty) {
          err(text);
        }
      }
    } on FileSystemException catch (error) {
      // A write that escapes the listener kills the wrapper and leaves the
      // command running unwatched: publish the failure, stop the command, and
      // let the run settle with its own exit code instead.
      alive = false;
      err('run: ${error.message}: ${error.path}');
      handle.terminate();
      publish(
        verdict: OperationVerdict.failed,
        detail: '${error.message}: ${error.path}',
      );
      return;
    }
    publish(verdict: OperationVerdict.aliveProgressing);
  }

  final subscriptions = <StreamSubscription<List<int>>>[
    handle.stdout.listen(observe),
    handle.stderr.listen(observe),
  ];

  publish(verdict: OperationVerdict.aliveProgressing);

  final timer = Timer.periodic(Duration(seconds: heartbeatSeconds), (_) async {
    final silent = clock().difference(lastOutputAt);
    if (silent.inSeconds < heartbeatSeconds) {
      return;
    }
    final silentAt = lastOutputAt;
    final before = await (cpuTime ?? sampleProcessTreeCpu)(handle.pid);
    await Future<void>.delayed(sampleWindow);
    final after = await (cpuTime ?? sampleProcessTreeCpu)(handle.pid);
    if (finished) {
      // The run ended while this tick was sampling: the terminal document is
      // the truth, and a heartbeat must never overwrite it with a stale one.
      return;
    }
    if (lastOutputAt != silentAt) {
      // Output arrived while the CPU was being sampled: the process is
      // working, and a verdict computed from the earlier silence would
      // overwrite the fresh progress write with a stale one.
      publish(verdict: OperationVerdict.aliveProgressing, cpu: after ?? before);
      return;
    }
    // An unreadable sample proves nothing, and never a hang; a tree sum that
    // shrank is inconclusive too, since a descendant exiting between the two
    // samples takes its CPU out of the sum while the root keeps working.
    // Only a readable, unchanged CPU time is that shape.
    final readable = before != null && after != null;
    final advanced = readable && after > before;
    final regressed = readable && after < before;
    publish(
      verdict: readable && !advanced && !regressed
          ? OperationVerdict.suspectedHang
          : OperationVerdict.aliveQuiet,
      cpu: after ?? before,
    );
    err(
      '[run] heartbeat: no output for ${silent.inSeconds}s '
      '(elapsed ${clock().difference(startedAt).inSeconds}s, '
      '${advanced
          ? 'cpu advancing'
          : regressed
          ? 'cpu dropped (a descendant exited)'
          : 'cpu flat'})',
    );
  });

  var timedOut = false;
  int exitCode;
  if (maxSeconds > 0) {
    exitCode = await handle.exitCode.timeout(
      Duration(seconds: maxSeconds),
      onTimeout: () {
        timedOut = true;
        handle.terminate();
        return -1;
      },
    );
    if (timedOut) {
      // Asked politely, then not: a command that ignores SIGTERM must not
      // outlive its own deadline.
      exitCode = await handle.exitCode.timeout(
        Duration(seconds: killAfterSeconds),
        onTimeout: () {
          handle.kill();
          return 137;
        },
      );
    }
  } else {
    exitCode = await handle.exitCode;
  }

  timer.cancel();
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  counter.flush();
  alive = false;

  finished = true;
  // On POSIX a signalled child exits with `-signal`; the shell reports
  // `128 + signal` (SIGTERM → 143), and that is the code this returns.
  final shellExitCode = exitCode < 0 ? 128 - exitCode : exitCode;
  final verdict = timedOut
      ? OperationVerdict.failed
      : (exitCode == 0 ? OperationVerdict.done : OperationVerdict.failed);
  publish(
    verdict: verdict,
    exitCode: shellExitCode,
    timedOut: timedOut,
    cpu: await (cpuTime ?? sampleProcessTreeCpu)(handle.pid),
  );
  if (wantsJson && statusPath != null) {
    final document = readStatusFile(statusPath);
    if (document != null) {
      out(document);
    }
  }
  return shellExitCode;
}

/// The command shapes this command can read counters from.
enum CommandProfile {
  /// `dart test [--reporter expanded]`: `+12 -1: name`, `All tests passed!`.
  dartTest,

  /// `flutter test`: the same reporter through the Flutter tool.
  flutterTest,

  /// `dart analyze`: silent until `No issues found!` / `N issues found.`
  dartAnalyze,

  /// `flutter analyze`: the same report through the Flutter tool.
  flutterAnalyze,

  /// `dart run build_runner build`: `[INFO]` lines, `Succeeded after …`.
  buildRunner,

  /// `dart pub get` / `flutter pub get`: resolution lines.
  pub,

  /// `zci` / `local_ci` / a `…/local_ci.sh` wrapper: `▶ workflow :: job`,
  /// `  ✓ step (1.2s)`, `  ✗ step (exit 1, 1.2s)` and the total line.
  localCi,

  /// Anything else: bytes and silence, which still answer alive/hung.
  generic,
}

/// The profile that matches [command]'s argv.
CommandProfile profileFor(List<String> command) {
  final words = <String>[
    for (final word in command)
      if (!word.startsWith('-')) word,
  ];
  if (words.isNotEmpty) {
    final first = p.basename(words.first);
    if (first == 'zci' || first == 'local_ci') {
      return CommandProfile.localCi;
    }
  }
  if (words.any((word) => p.basename(word) == 'local_ci.sh')) {
    return CommandProfile.localCi;
  }
  if (words.length >= 3 && words[1] == 'run') {
    // `dart run build_runner build`
    if (words[2].startsWith('build_runner')) {
      return CommandProfile.buildRunner;
    }
    return CommandProfile.generic;
  }
  if (words.length >= 2) {
    final tool = words[0];
    final sub = words[1];
    if (sub == 'test') {
      if (tool == 'dart') return CommandProfile.dartTest;
      if (tool == 'flutter') return CommandProfile.flutterTest;
    }
    if (sub == 'analyze') {
      if (tool == 'dart') return CommandProfile.dartAnalyze;
      if (tool == 'flutter') return CommandProfile.flutterAnalyze;
    }
    if (sub == 'pub') return CommandProfile.pub;
  }
  return CommandProfile.generic;
}
