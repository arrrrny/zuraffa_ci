/// The `zci sweep-progress` subcommand: how far along a mutation sweep is.
///
/// A sweep runs `mutation_test` as N shards, each writing `shard-<n>.log`, and
/// each writing `shard-out-<n>/mutation-test-report.md` when it finishes. The
/// progress question is asked of both at once, and the two states are not
/// symmetric on disk:
///
///  * a **live** shard's last `Total [(cur/max)]` line carries its counter;
///  * a **finished** shard's log ends on `(571) ~0s` — no `(cur/max)` pair at
///    all — and its numbers live in the report.
///
/// Reading only the live shape is what made a finished shard vanish from both
/// sides of the total: a sweep at 2101/2908 read 1696/2337 the moment one shard
/// completed, and 571 graded mutants appeared to have been lost. This command
/// reads the report for a finished shard, so the total only ever grows.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

/// The state a shard is in, as far as its files can tell.
enum ShardState {
  /// The log carries a live `(cur/max)` counter.
  live,

  /// The shard finished: its report is on disk and its log has no live counter.
  finished,

  /// The shard is up but has neither a counter nor a report yet.
  starting,
}

/// One shard's progress.
class ShardProgress {
  ShardProgress({
    required this.shard,
    required this.state,
    this.done,
    this.total,
    this.undetected,
    this.eta,
    this.logQuiet,
  });

  /// The shard number, from its file names.
  final int shard;

  /// Whether the shard is running or finished.
  final ShardState state;

  /// Mutants graded so far (equal to [total] when finished).
  final int? done;

  /// Mutants the shard plans to grade.
  final int? total;

  /// Mutants the shard did not kill, known once it finishes.
  final int? undetected;

  /// The ETA the engine printed (for example `~1h 2m 3s`), live shards only.
  final String? eta;

  /// How long the log has been silent, for a live shard.
  final Duration? logQuiet;

  /// Whether this shard's log is silent long enough to explain a frozen counter.
  bool get isQuiet => state == ShardState.live && logQuiet != null;

  /// The wire form of one shard.
  Map<String, Object?> toJson() => <String, Object?>{
    'shard': shard,
    'state': state.name,
    'done': done,
    'total': total,
    'undetected': undetected,
    'eta': eta,
    'etaSeconds': etaSeconds,
    'logQuietSeconds': logQuiet?.inSeconds,
  };

  /// [eta] as seconds, or null when it cannot be read.
  int? get etaSeconds => eta == null ? null : parseEta(eta!);
}

/// The sweep's totals.
class SweepTotals {
  SweepTotals({this.done = 0, this.total = 0, this.undetected = 0});

  /// Mutants graded across every shard.
  final int done;

  /// Mutants planned across every shard.
  final int total;

  /// Mutants not killed across the finished shards.
  final int undetected;

  /// The wire form of the totals.
  Map<String, Object?> toJson() => <String, Object?>{
    'done': done,
    'total': total,
    'undetected': undetected,
  };
}

/// Reads a measure directory and reports its progress.
class SweepProgress {
  SweepProgress({
    required this.measureDir,
    DateTime Function()? now,
    void Function(String)? emit,
    this.heartbeat = const Duration(minutes: 2),
  }) : now = now ?? DateTime.now,
       emit = emit ?? stdout.writeln;

  /// The directory holding `shard-*.log` and `shard-out-*/`.
  final String measureDir;

  /// The clock the quiet detection reads; a test injects one.
  final DateTime Function() now;

  /// Where the human report goes.
  final void Function(String) emit;

  /// How long a silent log must be before the shard is called quiet.
  final Duration heartbeat;

  /// Every shard in [measureDir], ordered by shard number.
  List<ShardProgress> shards() {
    final directory = Directory(measureDir);
    if (!directory.existsSync()) {
      return const <ShardProgress>[];
    }
    final found = <int, File>{};
    for (final entity in directory.listSync()) {
      if (entity is! File) {
        continue;
      }
      final name = p.basename(entity.path);
      final match = RegExp(r'^shard-(\d+)\.log$').firstMatch(name);
      if (match == null) {
        continue;
      }
      found[int.parse(match.group(1)!)] = entity;
    }
    final numbers = found.keys.toList()..sort();
    return <ShardProgress>[
      for (final number in numbers) _readShard(number, found[number]!),
    ];
  }

  /// The sweep's totals across every shard.
  SweepTotals aggregate() => _totals(shards());

  SweepTotals _totals(List<ShardProgress> shards) {
    var done = 0;
    var total = 0;
    var undetected = 0;
    for (final shard in shards) {
      done += shard.done ?? 0;
      total += shard.total ?? 0;
      undetected += shard.undetected ?? 0;
    }
    return SweepTotals(done: done, total: total, undetected: undetected);
  }

  /// The machine-readable document `--json` prints.
  Map<String, Object?> toJson() {
    final shards = this.shards();
    return <String, Object?>{
      'measureDir': measureDir,
      'shards': <Object?>[for (final shard in shards) shard.toJson()],
      'aggregate': _totals(shards).toJson(),
    };
  }

  /// Parses and runs `sweep-progress`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addFlag('json', negatable: false, help: 'Print the document as JSON.')
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      stderr.writeln('sweep-progress: ${error.message}');
      stderr.writeln(parser.usage);
      return 2;
    }
    if (args['help'] as bool) {
      emit(parser.usage);
      return 0;
    }

    if (args['json'] as bool) {
      emit(jsonEncode(toJson()));
      return 0;
    }

    final shards = this.shards();
    final totals = aggregate();
    for (final shard in shards) {
      if (shard.state == ShardState.finished) {
        emit(
          'shard ${shard.shard}  ${shard.done ?? '?'}/${shard.total ?? '?'}  '
          'DONE (undetected ${shard.undetected ?? '?'})',
        );
        continue;
      }
      if (shard.state == ShardState.starting) {
        emit('shard ${shard.shard}  ?/?  STARTING');
        continue;
      }
      final quietNote = shard.isQuiet
          ? '  (log quiet ${shard.logQuiet!.inSeconds}s — inside a long mutant)'
          : '';
      emit(
        'shard ${shard.shard}  ${shard.done ?? '?'}/${shard.total ?? '?'}  '
        'eta ${shard.eta ?? '?'}$quietNote',
      );
    }
    emit('PROGRESS ${totals.done}/${totals.total}');
    if (totals.undetected > 0) {
      emit('UNDETECTED ${totals.undetected}');
    }
    return 0;
  }

  /// Reads one shard's log and, when it has finished, its report.
  ShardProgress _readShard(int number, File log) {
    final text = log.readAsStringSync();
    final lines = text.split(RegExp(r'[\r\n]'));
    String? lastTotal;
    for (final line in lines) {
      if (line.contains('Total [')) {
        lastTotal = line;
      }
    }

    final counter = lastTotal == null
        ? null
        : RegExp(r'\((\d+)/(\d+)\)').firstMatch(lastTotal);
    final report = _readReport(number);

    if (counter == null) {
      // No live counter. A report, or any Total line at all, means the shard
      // got somewhere; with neither it has not started counting yet, and
      // calling it finished would contribute 0 to both sides.
      final total = report?.mutations ?? _logTotalTests(lines);
      final undetected = report?.undetected;
      if (report == null && lastTotal == null) {
        return ShardProgress(shard: number, state: ShardState.starting);
      }
      return ShardProgress(
        shard: number,
        state: ShardState.finished,
        done: total,
        total: total,
        undetected: undetected,
      );
    }

    final quiet = now().difference(log.lastModifiedSync());
    return ShardProgress(
      shard: number,
      state: ShardState.live,
      done: int.parse(counter.group(1)!),
      total: int.parse(counter.group(2)!),
      eta: _etaAfter(lastTotal!),
      logQuiet: quiet > heartbeat ? quiet : null,
    );
  }

  /// The written report of shard [number], when it exists.
  _ShardReport? _readReport(int number) {
    final file = File(
      p.join(measureDir, 'shard-out-$number', 'mutation-test-report.md'),
    );
    if (!file.existsSync()) {
      return null;
    }
    final text = file.readAsStringSync();
    return _ShardReport(
      mutations: _tableValue(text, 'Mutations'),
      undetected: _tableValue(text, 'Undetected'),
    );
  }

  /// The `Total tests:` count a finished log ends on, when the report is absent.
  int? _logTotalTests(List<String> lines) {
    for (final line in lines.reversed) {
      final match = RegExp(r'Total tests:\s*(\d+)').firstMatch(line);
      if (match != null) {
        return int.parse(match.group(1)!);
      }
    }
    return null;
  }
}

/// One written report's counters.
class _ShardReport {
  const _ShardReport({this.mutations, this.undetected});

  final int? mutations;
  final int? undetected;
}

/// A `| <key> | <number> |` row of a mutation report.
int? _tableValue(String markdown, String key) {
  final match = RegExp(
    '^\\|\\s*$key\\s*\\|\\s*(\\d+)\\s*\\|',
    multiLine: true,
  ).firstMatch(markdown);
  return match == null ? null : int.parse(match.group(1)!);
}

/// The text after the counter's closing parenthesis.
String? _etaAfter(String line) {
  final close = line.lastIndexOf(')');
  if (close < 0 || close + 1 >= line.length) {
    return null;
  }
  final eta = line.substring(close + 1).trim();
  return eta.isEmpty ? null : eta;
}

/// `~1h 2m 3s` as seconds, or null when it does not parse.
int? parseEta(String eta) {
  final match = RegExp(
    r'^(?:~)?(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?$',
  ).firstMatch(eta.trim());
  if (match == null) {
    return null;
  }
  final hours = int.tryParse(match.group(1) ?? '') ?? 0;
  final minutes = int.tryParse(match.group(2) ?? '') ?? 0;
  final seconds = int.tryParse(match.group(3) ?? '') ?? 0;
  if (hours == 0 && minutes == 0 && seconds == 0) {
    return null;
  }
  return hours * 3600 + minutes * 60 + seconds;
}

/// Runs `zci sweep-progress <measure-dir> [--json]`.
///
/// The directory is the one positional argument; everything else is a flag. A
/// missing directory is a usage error rather than an empty report, because
/// "0/0" reads like a healthy sweep that has not started.
Future<int> runSweepProgressCommand(
  List<String> arguments, {
  void Function(String)? emit,
  DateTime Function()? now,
}) async {
  final positional = arguments.where((a) => !a.startsWith('-')).toList();
  final void Function(String line) write =
      emit ?? (line) => stdout.writeln(line);
  if (positional.isEmpty) {
    write('usage: zci sweep-progress <measure-dir> [--json]');
    return 2;
  }
  final rest = <String>[
    for (final argument in arguments)
      if (argument != positional.first) argument,
  ];
  final sweep = SweepProgress(
    measureDir: positional.first,
    now: now,
    emit: write,
  );
  return sweep.run(rest);
}
