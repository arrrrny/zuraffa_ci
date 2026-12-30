part of '../command_progress.dart';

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
    _decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_TextSink(_read));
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
    // Scan the UTF-16 code units and slice each record out with substring, so
    // a surrogate pair (an emoji outside the BMP, like 😀) stays one character
    // instead of being split into two lone surrogates by `text.split('')`.
    // Terminator semantics are unchanged: each `\r`/`\n` ends a record and an
    // empty record is dropped.
    var start = 0;
    for (var index = 0; index < text.length; index += 1) {
      final codeUnit = text.codeUnitAt(index);
      if (codeUnit != 0x0A && codeUnit != 0x0D) continue;
      final record = text.substring(start, index);
      if (record.isNotEmpty) {
        _pending.write(record);
        _endRecord();
      }
      start = index + 1;
    }
    _pending.write(text.substring(start));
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
