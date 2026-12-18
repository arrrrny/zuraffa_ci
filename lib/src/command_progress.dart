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

/// What one command's output says about how far it has got.
///
/// Records end at `\r` or `\n`: the expanded `dart test` reporter separates
/// them with `\r`, and a parser that waits for `\n` reports nothing at all
/// until the suite finishes — the defect this command exists to remove.
class CommandCounter {
  CommandCounter(this.profile) {
    _decoder = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(_TextSink(_read));
  }

  /// How this command's output is read.
  final CommandProfile profile;

  /// Bytes seen, and how many complete records they held.
  int bytes = 0;
  int records = 0;

  /// Tests (or units) done and failed, when the profile carries counters.
  int? completed;
  int? failed;

  /// The phase the output is in, once it says so.
  String? phase;

  /// The last complete record, for the `detail` an agent reads.
  String? last;

  /// Whether the command's own output declared success or failure.
  bool? succeeded;

  final StringBuffer _pending = StringBuffer();

  /// Decodes the chunks as one stream: a multi-byte character split across
  /// two reads is one character, never two replacement marks.
  late final ByteConversionSink _decoder;

  /// Reads [chunk] as it arrives, ending a record at `\r` or `\n`.
  void feed(List<int> chunk) {
    bytes += chunk.length;
    _decoder.add(chunk);
  }

  /// Closes the last record at end of stream.
  void flush() {
    _decoder.close();
    _endRecord();
  }

  void _read(String text) {
    for (final rune in text.split('')) {
      if (rune == '\n' || rune == '\r') {
        _endRecord();
        continue;
      }
      _pending.write(rune);
    }
    if (_pending.isNotEmpty) {
      // A `\r`-less partial line still moves the needle for a generic command:
      // bytes arrived, which is the only liveness signal it has.
      last = _pending.toString();
      _observe(_pending.toString(), complete: false);
    }
  }

  void _endRecord() {
    final record = _pending.toString();
    _pending.clear();
    if (record.isEmpty) {
      return;
    }
    records++;
    last = record;
    _observe(record, complete: true);
  }

  void _observe(String record, {required bool complete}) {
    switch (profile) {
      case CommandProfile.dartTest:
      case CommandProfile.flutterTest:
        phase ??= 'test';
        final counters = RegExp(r'\+(\d+)(?:\s+-(\d+))?').firstMatch(record);
        if (counters != null) {
          completed = int.parse(counters.group(1)!);
          final failedCount = counters.group(2);
          if (failedCount != null) {
            failed = int.parse(failedCount);
          }
        }
        if (record.contains('All tests passed')) {
          succeeded = true;
          phase = 'done';
        } else if (record.contains('Some tests failed')) {
          succeeded = false;
          phase = 'failed';
        }
      case CommandProfile.dartAnalyze:
      case CommandProfile.flutterAnalyze:
        phase ??= 'analyze';
        if (record.contains('No issues found')) {
          succeeded = true;
          phase = 'done';
        } else if (RegExp(r'\d+ issues? found').hasMatch(record)) {
          succeeded = false;
          phase = 'issues';
        }
      case CommandProfile.buildRunner:
        phase ??= 'build';
        if (record.contains('Succeeded after') ||
            record.contains('Succeeded')) {
          succeeded = true;
          phase = 'done';
        } else if (record.contains('[SEVERE]') || record.contains('[ERROR]')) {
          succeeded = false;
        }
      case CommandProfile.pub:
        if (record.contains('Got dependencies') ||
            record.contains('Got ') ||
            record.contains('Changed ')) {
          succeeded = true;
        }
        phase ??= 'resolve';
      case CommandProfile.localCi:
        // Counted lines are events, not cumulative counters: a partial record
        // would count the same step twice when its line completes.
        if (!complete) {
          return;
        }
        final job = RegExp(r'^▶\s+(.+)$').firstMatch(record);
        if (job != null) {
          phase = job.group(1)!.trim();
        }
        final step = RegExp(r'^\s*([✓✗])\s').firstMatch(record);
        if (step != null) {
          if (step.group(1) == '✓') {
            completed = (completed ?? 0) + 1;
          } else {
            failed = (failed ?? 0) + 1;
            succeeded = false;
          }
        }
        if (record.startsWith('local CI total:')) {
          phase = 'done';
          succeeded = (failed ?? 0) == 0;
        }
      case CommandProfile.generic:
        if (!complete) {
          return;
        }
      // Nothing to read: the caller's liveness verdict comes from CPU.
    }
  }
}

/// Hands the decoder's text to [CommandCounter._read], piece by piece.
class _TextSink implements Sink<String> {
  _TextSink(this._onText);

  final void Function(String text) _onText;

  @override
  void add(String data) => _onText(data);

  @override
  void close() {}
}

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
typedef SpawnFn =
    Future<RunHandle> Function(
      List<String> command, {
      String? workingDirectory,
    });

/// The real spawn: a child process with piped output.
class LocalRunHandle implements RunHandle {
  LocalRunHandle(this._process);

  final Process _process;

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  int get pid => _process.pid;

  @override
  void terminate() => _process.kill(ProcessSignal.sigterm);

  @override
  void kill() => _process.kill(ProcessSignal.sigkill);
}

/// The default spawn, which runs the command on this machine.
Future<RunHandle> spawnLocal(
  List<String> command, {
  String? workingDirectory,
}) async {
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
  );
  return LocalRunHandle(process);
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
