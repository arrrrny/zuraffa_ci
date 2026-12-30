part of '../command_progress.dart';

/// One running command, as the wrapper needs to see it.
abstract class RunHandle {
  /// The process' stdout chunks, as they arrive.
  Stream<List<int>> get stdout;

  /// The process' stderr chunks, as they arrive.
  Stream<List<int>> get stderr;

  /// The process' exit code, once it has finished.
  Future<int> get exitCode;

  /// The operating-system process id, for the CPU sample.
  int get pid;

  /// Asks the process to stop.
  void terminate();

  /// Stops the process without asking.
  void kill();
}

/// Starts [command], for real.
typedef SpawnFn = Future<RunHandle> Function(
  List<String> command, {
  String? workingDirectory,
});

/// The real spawn: a child process with piped output, in its own process
/// group, so a stop takes the whole tree.
class LocalRunHandle implements RunHandle {
  /// Wraps an existing process. Ungrouped (pgid null): terminate/kill act on
  /// the direct pid, the previous behaviour for a direct construction.
  LocalRunHandle(Process process)
    : _group = ProcessGroupHandle(process: process);

  /// Wraps a process the primitive spawned into its own group: terminate/kill
  /// take the whole group, grandchildren included.
  LocalRunHandle._grouped(ProcessGroupHandle handle) : _group = handle;

  final ProcessGroupHandle _group;

  @override
  Stream<List<int>> get stdout => _group.process.stdout;

  @override
  Stream<List<int>> get stderr => _group.process.stderr;

  @override
  Future<int> get exitCode => _group.process.exitCode;

  @override
  int get pid => _group.process.pid;

  @override
  void terminate() => _group.signalTerminate();

  @override
  void kill() => _group.signalKill();
}

/// The default spawn, which runs the command on this machine in its own
/// process group.
Future<RunHandle> spawnLocal(
  List<String> command, {
  String? workingDirectory,
}) async {
  final handle = await spawnProcessGroup(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
  );
  // Close the child's stdin before returning: a child that blocks reading it
  // would otherwise keep the pipe open and never see EOF, hanging the run's
  // end. This mirrors what `processRun` in `process.dart` relies on.
  await handle.process.stdin.close();
  return LocalRunHandle._grouped(handle);
}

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

  // An unknown --profile is a usage error (exit 2), not a silent fallback to
  // the detected profile: a typo must not silently change how the output is
  // read.
  final profileOption = args['profile'] as String?;
  final CommandProfile profile;
  if (profileOption == null) {
    profile = profileFor(command);
  } else {
    final matched = CommandProfile.values.where(
      (value) => value.name == profileOption,
    );
    if (matched.isEmpty) {
      err('run: unknown --profile $profileOption');
      err(
        'run: valid profiles: '
        '${CommandProfile.values.map((value) => value.name).join(', ')}',
      );
      return 2;
    }
    profile = matched.first;
  }

  final statusPath = args['status'] as String?;
  final logPath = args['log'] as String?;
  final clock = now ?? DateTime.now;
  final startedAt = clock();
  // Monotonic stopwatches for the reported durations: a wall-clock jump (NTP,
  // a manual clock change) can never yield a negative elapsed or age.
  final elapsedWatch = Stopwatch()..start();
  final silentWatch = Stopwatch()..start();
  final quiet = args['quiet'] as bool;
  final wantsJson = args['json'] as bool;
  final counter = CommandCounter(profile);
  final sink = statusPath == null ? null : (writeStatus ?? _writeAtomically);

  var processPid = 0;
  var lastOutputAt = startedAt;

  /// CPU time as of the last output: the anchor the heartbeat judges the whole
  /// silence window against. Null until the first output's sample lands (or if
  /// the sampler keeps failing), which falls back to two flat 1-second ticks.
  Duration? cpuAtLastOutput;

  /// Consecutive flat 1-second samples; the fallback verdict when there is no
  /// window anchor. Reset by any new output and by any advancing/regressed tick.
  var consecutiveFlat = 0;

  /// Guards the fire-and-forget anchor sample against a stale overwrite.
  var outputSeq = 0;

  /// At most one anchor scan is in flight; outputs during it set this and are
  /// re-anchored by a catch-up when the scan lands, so sampling cost no longer
  /// tracks the output rate (see fireAnchor).
  var anchorInFlight = false;

  /// Outputs that arrived during the in-flight anchor scan; re-fire once it lands.
  var anchorDirty = false;
  var alive = true;
  var finished = false;

  /// The status document, built from monotonic stopwatches so the durations
  /// in it cannot go negative on a wall-clock jump.
  Map<String, Object?> buildPayload({
    required OperationVerdict verdict,
    int? exitCode,
    Duration? cpu,
    bool timedOut = false,
    String? detail,
  }) {
    return <String, Object?>{
      'command': command.join(' '),
      'profile': profile.name,
      'pid': processPid,
      'alive': alive,
      'verdict': verdict.name,
      'phase': counter.phase,
      'elapsedSeconds': elapsedWatch.elapsed.inSeconds,
      'cpuSeconds': cpu?.inSeconds,
      'lastOutputAgeSeconds': silentWatch.elapsed.inSeconds,
      'done': counter.completed,
      'total': null,
      'failed': counter.failed,
      'etaSeconds': null,
      'exitCode': exitCode,
      'timedOut': timedOut,
      'logPath': logPath,
      'detail': ?detail,
    };
  }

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
    try {
      sink(
        statusPath,
        jsonEncode(
          buildPayload(
            verdict: verdict,
            exitCode: exitCode,
            cpu: cpu,
            timedOut: timedOut,
            detail: detail,
          ),
        ),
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

  // Register the child's termination with the shared registry while it runs,
  // so an abort (SIGINT/SIGTERM) stops it instead of leaking it, and unregister
  // once the run settles. The process-group spawn unification across
  // StepProcess/train/zci run is a separate refactor; this mirrors what
  // `processRun` does. The registration is removed in the `finally` below.
  final terminate = handle.terminate;
  final cleanup = CleanupRegistry.instance;
  cleanup.register(terminate);

  var logFailed = false;
  var sampling = false;

  /// Fires one anchor scan; if outputs arrived while it ran, re-fires so the
  /// window anchor tracks the newest output instead of stranding on a stale
  /// value. At most one scan is ever in flight, which is what coalesces a burst
  /// into one scan plus one catch-up.
  void fireAnchor() {
    anchorInFlight = true;
    anchorDirty = false;
    outputSeq++;
    final seq = outputSeq;
    final sampler = cpuTime ?? sampleProcessTreeCpu;
    unawaited(
      sampler(handle.pid).then(
        (value) {
          anchorInFlight = false;
          if (seq == outputSeq) cpuAtLastOutput = value;
          if (anchorDirty) fireAnchor();
        },
        onError: (Object _) {
          anchorInFlight = false;
          if (seq == outputSeq) cpuAtLastOutput = null;
          if (anchorDirty) fireAnchor();
        },
      ),
    );
  }

  void observe(List<int> chunk) {
    counter.feed(chunk);
    lastOutputAt = clock();
    silentWatch.reset();
    // A new output re-bases the flat streak and re-anchors the window: the
    // process is producing, so neither a stale streak nor a stale anchor may
    // hang it. The anchor scan is coalesced — at most one is in flight, and
    // outputs during it only re-arm a catch-up (fireAnchor) — so sampling cost
    // no longer tracks the output rate on chatty commands.
    consecutiveFlat = 0;
    if (anchorInFlight) {
      anchorDirty = true;
    } else {
      fireAnchor();
    }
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
      // let the run settle with its own exit code instead. Stop the child
      // ONCE, not once per chunk — a chatty child would otherwise be signalled
      // on every write that fails.
      if (logFailed) return;
      logFailed = true;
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
    // A tick that is already sampling must let this one pass: two overlapping
    // samples would publish out-of-order verdicts and read the same pid twice.
    if (sampling) return;
    sampling = true;
    try {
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
        publish(
          verdict: OperationVerdict.aliveProgressing,
          cpu: after ?? before,
        );
        return;
      }
      // An unreadable sample proves nothing, and never a hang; a tree sum that
      // shrank is inconclusive too, since a descendant exiting between the two
      // samples takes its CPU out of the sum while the root keeps working.
      final readable = before != null && after != null;
      final advanced = readable && after > before;
      final regressed = readable && after < before;
      if (advanced || regressed) {
        consecutiveFlat = 0;
      } else if (readable) {
        consecutiveFlat++;
      }
      // Judge CPU across the whole silence window, not a 1-second slice of a
      // coarsely-granular clock: a process under 100% of a core accrues 0 or 1
      // whole seconds per second and reads flat on a single 1-second sample
      // while still working. Only a window flat across the CPU anchor — or, with
      // no anchor yet (or a failing sampler), two consecutive flat 1-second
      // samples — is a hang. A shrinking tree sum is inconclusive, not a hang.
      final windowFlat =
          cpuAtLastOutput != null && after != null && after == cpuAtLastOutput;
      final flatRequired = cpuAtLastOutput == null
          ? consecutiveFlat >= 2
          : windowFlat;
      publish(
        verdict: readable && !advanced && !regressed && flatRequired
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
            : 'cpu flat (${cpuAtLastOutput == null
                  ? 'no window sample'
                  : after == cpuAtLastOutput
                  ? 'window flat'
                  : 'window advanced'})'})',
      );
    } finally {
      sampling = false;
    }
  });

  try {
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
    final finalCpu = await (cpuTime ?? sampleProcessTreeCpu)(handle.pid);
    publish(
      verdict: verdict,
      exitCode: shellExitCode,
      timedOut: timedOut,
      cpu: finalCpu,
    );
    if (wantsJson) {
      if (statusPath == null) {
        // --json without --status: print the final document to stdout directly
        // rather than emitting nothing and exiting 0.
        out(
          jsonEncode(
            buildPayload(
              verdict: verdict,
              exitCode: shellExitCode,
              timedOut: timedOut,
              cpu: finalCpu,
            ),
          ),
        );
      } else {
        final document = readStatusFile(statusPath);
        if (document != null) {
          out(document);
        }
      }
    }
    return shellExitCode;
  } finally {
    // The child is done (or the run is aborting): stop watching it on the
    // next signal.
    cleanup.unregister(terminate);
  }
}

/// Writes [document] to [path] by rename, so a reader sees one whole document.
void _writeAtomically(String path, String document) {
  final file = File(path);
  final parent = file.parent;
  if (parent.path != '.' && !parent.existsSync()) {
    parent.createSync(recursive: true);
  }
  final tmp = File('$path.$pid.tmp');
  tmp.writeAsStringSync(document);
  tmp.renameSync(path);
}

/// Reads a status document, or null when it is absent or unparseable.
String? readStatusFile(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    return null;
  }
  final text = file.readAsStringSync();
  try {
    jsonDecode(text);
  } on FormatException {
    return null;
  }
  return text;
}

int? _positiveInt(String? raw, {required int fallback}) {
  if (raw == null) {
    return fallback;
  }
  final value = int.tryParse(raw);
  return value == null || value < 1 ? null : value;
}

/// The log path a run wrote, for the human line.
String describeLog(String? logPath) =>
    logPath == null ? 'no log' : p.normalize(logPath);
