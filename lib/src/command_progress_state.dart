part of 'command_progress.dart';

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
