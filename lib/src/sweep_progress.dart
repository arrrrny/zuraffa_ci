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

  /// Nothing is sweeping this shard: it has no report, and no `mutation_test`
  /// process owns its output directory. A shard that died mid-sweep looks
  /// exactly like a slow one from the log alone — the log simply stops — so
  /// the caller reads the process table and says so.
  stalled,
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
    this.runnerAlive,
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

  /// Whether a `mutation_test` process owns this shard, when anyone asked.
  ///
  /// Null means the question was not asked, which is why the default sweep
  /// never calls a shard stalled: a probe that did not run cannot testify.
  final bool? runnerAlive;

  /// Whether this shard's log is silent long enough to explain a frozen counter.
  bool get isQuiet => state == ShardState.live && logQuiet != null;

  /// Whether this shard got somewhere but is not being swept any more.
  bool get isStalled => state == ShardState.stalled;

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
    'runnerAlive': runnerAlive,
  };

  /// [eta] as seconds, or null when it cannot be read.
  int? get etaSeconds => eta == null ? null : parseEta(eta!);
}

/// The sweep's totals.
class SweepTotals {
  SweepTotals({
    this.done = 0,
    this.total = 0,
    this.undetected = 0,
    this.uncounted = 0,
  });

  /// Mutants graded across every shard.
  final int done;

  /// Mutants planned across every shard.
  final int total;

  /// Mutants not killed across the finished shards.
  final int undetected;

  /// Shards whose mass is unknown, so they sit in neither side of the ratio.
  ///
  /// A sweep with a shard still to start therefore reads `/` a smaller total
  /// than the run will end on, and the caller has to say so: `PROGRESS
  /// 1952/1952` while a whole shard is unstarted is a false report of success.
  final int uncounted;

  /// Whether the totals leave at least one shard out of the ratio.
  bool get isPartial => uncounted > 0;

  /// The wire form of the totals.
  Map<String, Object?> toJson() => <String, Object?>{
    'done': done,
    'total': total,
    'undetected': undetected,
    'uncounted': uncounted,
  };
}

/// Reads a measure directory and reports its progress.
class SweepProgress {
  SweepProgress({
    required this.measureDir,
    DateTime Function()? now,
    void Function(String)? emit,
    this.heartbeat = const Duration(minutes: 2),
    this.runnerAlive,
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

  /// Whether a `mutation_test` process is sweeping shard N, when asked.
  ///
  /// Null means nobody asked, and a shard is never called stalled on evidence
  /// nobody collected. `runSweepProgressCommand` supplies [sweepRunnerAlive].
  final bool Function(int shard)? runnerAlive;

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
    var uncounted = 0;
    for (final shard in shards) {
      done += shard.done ?? 0;
      total += shard.total ?? 0;
      undetected += shard.undetected ?? 0;
      if (shard.total == null && shard.state != ShardState.finished) {
        uncounted += 1;
      }
    }
    return SweepTotals(
      done: done,
      total: total,
      undetected: undetected,
      uncounted: uncounted,
    );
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
        final counter = shard.total == null
            ? '?/?'
            : '${shard.done ?? 0}/${shard.total}';
        emit('shard ${shard.shard}  $counter  STARTING');
        continue;
      }
      if (shard.state == ShardState.stalled) {
        // A shard that died mid-sweep looks identical to a slow one from its
        // log alone: the log simply stops. The process table is what tells
        // them apart, and the difference matters — one needs patience, the
        // other needs a rerun, and `mutation_test` keeps nothing it proved, so
        // the shard resumes from zero.
        final counter = shard.total == null
            ? '?/?'
            : '${shard.done ?? '?'}/${shard.total}';
        emit(
          'shard ${shard.shard}  $counter  '
          'NOT RUNNING — no mutation_test process for '
          'shard-out-${shard.shard}/ (rerun to resume)',
        );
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
    final partial = totals.isPartial
        ? ' (partial: ${totals.uncounted} shard(s) not counted)'
        : '';
    emit('PROGRESS ${totals.done}/${totals.total}$partial');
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
        // The engine announces its mass before it grades anything
        // (`Found 956 mutations in 33 source files!`). Taking that as the
        // denominator is what keeps a just-restarted shard in the ratio: with
        // no counter and no announcement there is nothing to divide by, and a
        // sweep whose last shard is still starting would read as complete.
        final announced = _announcedMutations(lines);
        return ShardProgress(
          shard: number,
          state: _stateFor(number, ShardState.starting),
          done: announced == null ? null : 0,
          total: announced,
          runnerAlive: _probeRunner(number),
        );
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
      state: _stateFor(number, ShardState.live),
      done: int.parse(counter.group(1)!),
      total: int.parse(counter.group(2)!),
      eta: _etaAfter(lastTotal!),
      logQuiet: quiet > heartbeat ? quiet : null,
      runnerAlive: _probeRunner(number),
    );
  }

  /// [fallback] unless the caller probed the process table and found nobody.
  ShardState _stateFor(int number, ShardState fallback) {
    final alive = _probeRunner(number);
    if (alive == false) {
      return ShardState.stalled;
    }
    return fallback;
  }

  /// Whether a runner owns this shard, or null when nobody asked.
  bool? _probeRunner(int number) => runnerAlive?.call(number);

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

  /// The `Found N mutations in M source files!` the engine prints at start.
  int? _announcedMutations(List<String> lines) {
    for (final line in lines) {
      final match = RegExp(r'Found (\d+) mutations').firstMatch(line);
      if (match != null) {
        return int.parse(match.group(1)!);
      }
    }
    return null;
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
  // `substring(length)` is the empty string, so an absent tail needs no
  // separate length bound: the empty check below already answers null.
  if (close < 0) return null;
  final eta = line.substring(close + 1).trim();
  return eta.isEmpty ? null : eta;
}

/// `~1h 2m 3s` as seconds, or null when it does not parse.
int? parseEta(String eta) {
  final match = RegExp(r'^(?:~)?(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?$')
      .firstMatch(eta.trim());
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

/// Whether [line] is a `mutation_test` process sweeping [outDir].
///
/// The output directory is matched as a path/token boundary, not a raw
/// substring: `shard-out-1` must not match a command line carrying
/// `shard-out-10`, `shard-out-11`, … — a prefix collision that would report a
/// dead shard as alive.
bool matchesShardCommandLine(String line, String outDir) {
  if (!line.contains('mutation_test')) return false;
  final suffix = r'(?:/|\s|$)';
  return RegExp('${RegExp.escape(outDir)}$suffix').hasMatch(line);
}

/// Whether a `mutation_test` process is sweeping [measureDir]'s shard [shard].
///
/// The engine is spawned as `mutation_test -f all -o` followed by
/// `<measure dir>/shard-out-N` and the config path, so the shard's own output
/// directory appears in its command line.
/// That is the one signal that separates "a slow mutant" from "the runner is
/// gone" — the log is silent in both cases, and a four-hour silence reads as
/// `inside a long mutant` when nothing checks.
///
/// A probe that cannot run (no `ps`, a permission error, a non-zero exit)
/// answers `true`: an unproven stall is declared as liveness, never the other
/// way round, because a false stall costs a rerun of work that is still going.
bool sweepRunnerAlive(
  String measureDir,
  int shard, {
  ProcessResult Function(String executable, List<String> arguments)? runSync,
}) {
  final outDir = p.join(measureDir, 'shard-out-$shard');
  final run = runSync ?? Process.runSync;
  try {
    // -ww forces an unlimited command column: without it ps truncates the
    // line to the width it infers (80 on CI images) and the shard path falls
    // off before the match, reporting a live shard as dead.
    final result = run('ps', <String>['-axww', '-o', 'command=']);
    if (result.exitCode != 0) {
      return true;
    }
    final listing = result.stdout.toString();
    return listing
        .split('\n')
        .any((line) => matchesShardCommandLine(line, outDir));
  } on ProcessException {
    return true;
  }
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
  if (arguments.contains('--help') || arguments.contains('-h')) {
    write('usage: zci sweep-progress <measure-dir> [--json]');
    return 0;
  }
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
    runnerAlive: (shard) => sweepRunnerAlive(positional.first, shard),
  );
  return sweep.run(rest);
}
