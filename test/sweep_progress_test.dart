/// Tests for `sweep_progress.dart` — the `zci sweep-progress` subcommand.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/sweep_progress.dart';

/// A mutation-test progress line, with the CR separators the tool emits.
String liveLog(int cur, int max, {String eta = '~1h 2m 3s'}) =>
    'lib/src/a.dart : 20 mutations\r'
    'File [==>   ]  40% Total [=====>    ]  40% ($cur/$max) $eta \r';

/// A finished mutation-test log: the last line carries no `(cur/max)` pair.
String finishedLog(int total) =>
    'lib/src/a.dart : 20 mutations\r'
    'File [==>   ]  40% Total [=====>    ]  40% (1/$total) ~1h\r'
    'OK: 0/20 (0.00%) mutations were not detected!\r'
    'File [===================] 100% Total [===================] 100% ($total) ~0s  \r'
    'Total tests: $total\r'
    'Undetected Mutations: 1 (1.00%)\r';

String reportMarkdown({int mutations = 571, int undetected = 2}) =>
    '''
# Mutation report

| Key           | Value                     |
| ------------- | ------------------------- |
| Mutations     | $mutations                       |
| Timeouts      | 1                         |
| Undetected    | $undetected                         |
| Undetected%   | 0.35%                     |
''';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('sweep_progress_test'));

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  void writeShard(int n, String log) =>
      File(p.join(dir.path, 'shard-$n.log')).writeAsStringSync(log);

  void writeReport(int n, {int mutations = 571, int undetected = 2}) =>
      File(p.join(dir.path, 'shard-out-$n', 'mutation-test-report.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          reportMarkdown(mutations: mutations, undetected: undetected),
        );

  test('U1: a live shard reports its counter and ETA', () {
    writeShard(0, liveLog(563, 956));

    final shards = SweepProgress(measureDir: dir.path).shards();

    expect(shards, hasLength(1));
    expect(shards.single.state, ShardState.live);
    expect(shards.single.done, 563);
    expect(shards.single.total, 956);
    expect(shards.single.eta, '~1h 2m 3s');
  });

  test(
    'U6: a shard that has not started counting is starting, not finished',
    () {
      writeShard(1, 'Resolving packages...\r');

      final shard = SweepProgress(measureDir: dir.path).shards().single;

      expect(shard.state, ShardState.starting);
      expect(shard.done, isNull);
      expect(shard.total, isNull);
    },
  );

  test('a finished shard with no report still reports its log total', () {
    writeShard(2, finishedLog(571));

    final shard = SweepProgress(measureDir: dir.path).shards().single;

    expect(shard.state, ShardState.finished);
    expect(shard.done, 571);
    expect(shard.total, 571);
  });

  test('a report beside an empty log is a finished shard', () {
    writeShard(3, '');
    writeReport(3, mutations: 10, undetected: 0);

    final shard = SweepProgress(measureDir: dir.path).shards().single;

    expect(shard.state, ShardState.finished);
    expect(shard.done, 10);
    expect(shard.undetected, 0);
  });

  test('the human report names a starting shard', () async {
    writeShard(1, 'Resolving packages...\r');
    final lines = <String>[];

    await SweepProgress(measureDir: dir.path, emit: lines.add).run(<String>[]);

    expect(lines.join('\n'), contains('STARTING'));
  });

  test(
    'U2: a finished shard reports DONE, its total and its undetected count',
    () {
      writeShard(2, finishedLog(571));
      writeReport(2);

      final shard = SweepProgress(measureDir: dir.path).shards().single;

      expect(shard.state, ShardState.finished);
      expect(shard.done, 571);
      expect(shard.total, 571);
      expect(shard.undetected, 2);
    },
  );

  test('U3: completing a shard never lowers the aggregate', () {
    writeShard(0, liveLog(563, 956));
    writeShard(2, liveLog(530, 571));
    final before = SweepProgress(measureDir: dir.path).aggregate();

    // shard 2 finishes: its log loses the live counter, its report appears.
    writeShard(2, finishedLog(571));
    writeReport(2);
    final after = SweepProgress(measureDir: dir.path).aggregate();

    expect(before.done, 563 + 530);
    expect(after.done, 563 + 571);
    expect(after.done, greaterThanOrEqualTo(before.done));
    expect(after.total, before.total, reason: 'the denominator is the plan');
  });

  test('U4: a quiet shard reports how long its log has been silent', () {
    writeShard(0, liveLog(10, 100));
    final written = DateTime.now().subtract(const Duration(minutes: 6));
    File(p.join(dir.path, 'shard-0.log')).setLastModifiedSync(written);

    final shard = SweepProgress(
      measureDir: dir.path,
      now: () => DateTime.now(),
      heartbeat: const Duration(minutes: 2),
    ).shards().single;

    expect(shard.logQuiet, isNotNull);
    expect(shard.logQuiet!.inMinutes, greaterThanOrEqualTo(5));
    expect(shard.isQuiet, isTrue);
  });

  test('U5: --json carries the per-shard and aggregate fields', () {
    writeShard(0, liveLog(10, 100));
    writeShard(2, finishedLog(20));
    writeReport(2, mutations: 20, undetected: 1);

    final json = SweepProgress(measureDir: dir.path).toJson();

    expect(json['measureDir'], dir.path);
    final shards = json['shards']! as List<Object?>;
    expect(shards, hasLength(2));
    final first = shards.first! as Map<String, Object?>;
    expect(first['shard'], 0);
    expect(first['state'], 'live');
    expect(first['done'], 10);
    expect(first['total'], 100);
    expect(first.containsKey('etaSeconds'), isTrue);
    final agg = json['aggregate']! as Map<String, Object?>;
    expect(agg['done'], 30);
    expect(agg['total'], 120);
    expect(agg['undetected'], 1);
  });

  test(
    'A1: run() prints a monotonic total and names each shard state',
    () async {
      writeShard(0, liveLog(10, 100));
      writeShard(2, finishedLog(20));
      writeReport(2, mutations: 20, undetected: 1);
      final lines = <String>[];

      final code = await SweepProgress(
        measureDir: dir.path,
        emit: lines.add,
      ).run(<String>[]);

      expect(code, 0);
      final text = lines.join('\n');
      expect(text, contains('shard 0'));
      expect(text, contains('10/100'));
      expect(text, contains('shard 2'));
      expect(text, contains('DONE'));
      expect(text, contains('PROGRESS 30/120'));
    },
  );

  test('an empty measure directory is reported, not crashed on', () {
    final sweep = SweepProgress(measureDir: dir.path);

    expect(sweep.shards(), isEmpty);
    expect(sweep.aggregate().done, 0);
    expect(sweep.toJson()['measureDir'], dir.path);
  });

  test('a CR-less log and a truncated report still parse', () {
    writeShard(1, 'File [==>] 40% Total [==>] 40% (7/9) ~3m\n');
    File(p.join(dir.path, 'shard-out-1', 'mutation-test-report.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('| Mutations     | 9 |\n');

    final shard = SweepProgress(measureDir: dir.path).shards().single;

    expect(shard.done, 7);
    expect(shard.total, 9);
  });

  group('a shard nobody is sweeping', () {
    test(
      'a silent live log with no runner is stalled, not a long mutant',
      () async {
        writeShard(0, liveLog(748, 956));
        File(p.join(dir.path, 'shard-0.log')).setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 4)),
        );
        final lines = <String>[];

        final shard = SweepProgress(
          measureDir: dir.path,
          runnerAlive: (_) => false,
        ).shards().single;

        expect(shard.state, ShardState.stalled);
        expect(shard.done, 748);
        expect(shard.total, 956);

        await SweepProgress(
          measureDir: dir.path,
          runnerAlive: (_) => false,
          emit: lines.add,
        ).run(<String>[]);
        final text = lines.join('\n');
        expect(text, contains('748/956'));
        expect(text, contains('NOT RUNNING'));
        expect(text, contains('rerun to resume'));
        expect(text, isNot(contains('inside a long mutant')));
      },
    );

    test('a shard that never started and has no runner is not STARTING', () {
      writeShard(0, '');

      final shard = SweepProgress(
        measureDir: dir.path,
        runnerAlive: (_) => false,
      ).shards().single;

      expect(shard.state, ShardState.stalled);
      expect(shard.total, isNull);
    });

    test('a silent live log WITH a runner stays a long mutant', () async {
      writeShard(0, liveLog(748, 956));
      File(
        p.join(dir.path, 'shard-0.log'),
      ).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 4)));
      final lines = <String>[];

      await SweepProgress(
        measureDir: dir.path,
        runnerAlive: (_) => true,
        emit: lines.add,
      ).run(<String>[]);

      expect(lines.join('\n'), contains('inside a long mutant'));
    });

    test('nobody asked is never a stall', () {
      writeShard(0, liveLog(748, 956));

      final shard = SweepProgress(measureDir: dir.path).shards().single;

      expect(shard.state, ShardState.live);
      expect(shard.runnerAlive, isNull);
    });

    test(
      'a stalled shard keeps its mass on the underived side of PROGRESS',
      () {
        writeShard(0, '');
        writeShard(1, finishedLog(571));
        writeReport(1, mutations: 571, undetected: 2);

        final totals = SweepProgress(
          measureDir: dir.path,
          runnerAlive: (_) => false,
        ).aggregate();

        expect(totals.uncounted, 1);
        expect(totals.isPartial, isTrue);
      },
    );

    test('the probe answers false for a shard nothing is sweeping', () {
      final absent = Directory.systemTemp.createTempSync('sweep_probe');
      addTearDown(() => absent.deleteSync(recursive: true));

      expect(sweepRunnerAlive(absent.path, 424242), isFalse);
    });

    test(
      'shard-out-10 is not a runner for shard-out-1 (no prefix collision)',
      () async {
        final process = await Process.start('sh', <String>[
          '-c',
          'while true; do sleep 1; done; # mutation_test '
              '${p.join(dir.path, 'shard-out-10')} cfg.xml',
        ]);
        addTearDown(process.kill);
        var alive = false;
        for (var attempt = 0; attempt < 40 && !alive; attempt += 1) {
          if (sweepRunnerAlive(dir.path, 10)) {
            alive = true;
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
        expect(alive, isTrue, reason: 'shard-out-10 should look alive');

        expect(
          sweepRunnerAlive(dir.path, 1),
          isFalse,
          reason: 'shard-out-10 must not falsely answer for shard-out-1',
        );
      },
    );
  });

  test('a partial sweep says so instead of reading as complete', () async {
    writeShard(0, '');
    writeShard(1, finishedLog(571));
    writeReport(1, mutations: 571, undetected: 2);
    final lines = <String>[];

    await SweepProgress(
      measureDir: dir.path,
      runnerAlive: (_) => false,
      emit: lines.add,
    ).run(<String>[]);

    final text = lines.join('\n');
    expect(text, contains('PROGRESS 571/571'));
    expect(text, contains('partial: 1 shard(s) not counted'));
  });

  test('a restarted shard keeps its announced mass on the denominator', () {
    writeShard(
      0,
      'Found 956 mutations in 33 source files!\n'
      'lib/durable.dart : 33 mutations\n',
    );
    writeShard(1, finishedLog(571));
    writeReport(1, mutations: 571, undetected: 2);

    final sweep = SweepProgress(measureDir: dir.path, runnerAlive: (_) => true);
    final shard = sweep.shards().first;

    expect(shard.state, ShardState.starting);
    expect(shard.done, 0);
    expect(shard.total, 956);

    final totals = sweep.aggregate();
    expect(totals.total, 1527);
    expect(totals.uncounted, 0);
    expect(totals.isPartial, isFalse);
  });

  test('the engine announcement alone is not a finished shard', () {
    writeShard(0, 'Found 956 mutations in 33 source files!\n');

    final shard = SweepProgress(measureDir: dir.path).shards().single;

    expect(shard.state, isNot(ShardState.finished));
    expect(shard.done, 0);
  });

  test('the JSON document is stable for the same inputs', () {
    writeShard(0, liveLog(10, 100));

    final first = jsonEncode(SweepProgress(measureDir: dir.path).toJson());
    final second = jsonEncode(SweepProgress(measureDir: dir.path).toJson());

    expect(second, first);
  });

  group('the report lines', () {
    test(
      'a starting shard prints its counter, or ?/? without a total',
      () async {
        writeShard(0, 'Resolving packages...\r');
        writeShard(1, 'Found 956 mutations in 33 source files!\n');
        final lines = <String>[];

        await SweepProgress(
          measureDir: dir.path,
          emit: lines.add,
        ).run(<String>[]);

        final text = lines.join('\n');
        expect(text, contains('shard 0  ?/?  STARTING'));
        expect(text, contains('shard 1  0/956  STARTING'));
      },
    );

    test('a stalled shard names its own shard directory', () async {
      writeShard(3, liveLog(748, 956));
      writeShard(4, '');
      File(
        p.join(dir.path, 'shard-3.log'),
      ).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 4)));
      final lines = <String>[];

      await SweepProgress(
        measureDir: dir.path,
        runnerAlive: (_) => false,
        emit: lines.add,
      ).run(<String>[]);

      expect(lines.join('\n'), contains('shard-out-3/ (rerun to resume)'));
      expect(lines.join('\n'), contains('shard 3  748/956  NOT RUNNING'));
      // A shard that never counted has no total, so its counter is ?/?.
      expect(lines.join('\n'), contains('shard 4  ?/?  NOT RUNNING'));
    });

    test('the undetected total is named when it is non-zero', () async {
      writeShard(1, finishedLog(571));
      writeReport(1, mutations: 571, undetected: 2);
      final lines = <String>[];

      await SweepProgress(
        measureDir: dir.path,
        emit: lines.add,
      ).run(<String>[]);

      expect(lines.join('\n'), contains('UNDETECTED 2'));
    });
  });

  test('parseEta reads the components and rejects an empty one', () {
    expect(parseEta('~1h 2m 3s'), 3723);
    expect(parseEta('1h'), 3600);
    expect(parseEta('1m'), 60);
    expect(parseEta('1s'), 1);
    expect(parseEta('5m'), 300);
    expect(parseEta('0h 0m 5s'), 5);
    expect(parseEta(''), isNull);
    expect(parseEta('~0h 0m 0s'), isNull);
  });

  test(
    'the probe matches the shard output directory of a live engine',
    () async {
      final process = await Process.start('sh', <String>[
        '-c',
        'while true; do sleep 1; done; # mutation_test '
            '${p.join(dir.path, 'shard-out-7')}',
      ]);
      addTearDown(process.kill);
      var alive = false;
      for (var attempt = 0; attempt < 20 && !alive; attempt += 1) {
        alive = sweepRunnerAlive(dir.path, 7);
        if (!alive) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      expect(alive, isTrue);
      expect(sweepRunnerAlive(dir.path, 8), isFalse);
    },
  );

  group('the command', () {
    test('a missing measure directory is a usage error', () async {
      final lines = <String>[];

      final code = await runSweepProgressCommand(<String>[], emit: lines.add);

      expect(code, 2);
      expect(lines.single, 'usage: zci sweep-progress <measure-dir> [--json]');
    });

    test('--help exits 0 without a directory', () async {
      final lines = <String>[];

      final code = await runSweepProgressCommand(<String>[
        '--help',
      ], emit: lines.add);

      expect(code, 0);
      expect(lines.join('\n'), contains('usage: zci sweep-progress'));
    });

    test('a flag before the directory is not the directory', () async {
      File(p.join(dir.path, 'shard-0.log'))
          .writeAsStringSync('Total [(7/9)] ~1s\n');
      final lines = <String>[];

      final code = await runSweepProgressCommand(<String>[
        '--json',
        dir.path,
      ], emit: lines.add);

      expect(code, 0);
      expect(lines.single, contains('"done":7'));
    });

    test('the positional directory is the sweep it reports', () async {
      File(p.join(dir.path, 'shard-0.log'))
          .writeAsStringSync('Total [(7/9)] ~1s\n');
      final lines = <String>[];

      final code = await runSweepProgressCommand(<String>[
        dir.path,
        '--json',
      ], emit: lines.add);

      expect(code, 0);
      expect(lines.single, contains('"done":7'));
    });

    test('a directory that is not a sweep reports zero, not a crash', () async {
      final lines = <String>[];
      final empty = Directory.systemTemp.createTempSync('sweep_empty');
      addTearDown(() => empty.deleteSync(recursive: true));

      final code = await runSweepProgressCommand(<String>[
        empty.path,
      ], emit: lines.add);

      expect(code, 0);
      expect(lines.join('\n'), contains('PROGRESS 0/0'));
    });
  });

  group('matchesShardCommandLine', () {
    test('shard-out-10 is not a match for shard-out-1', () {
      expect(
        matchesShardCommandLine(
          'mutation_test -f all -o /dir/shard-out-10 cfg.xml',
          '/dir/shard-out-1',
        ),
        isFalse,
      );
    });

    test('shard-out-1 matches its own output directory', () {
      expect(
        matchesShardCommandLine(
          'mutation_test -f all -o /dir/shard-out-1 cfg.xml',
          '/dir/shard-out-1',
        ),
        isTrue,
      );
    });

    test('shard-out-1 matches a path nested under it', () {
      expect(
        matchesShardCommandLine(
          'mutation_test -f all -o /dir/shard-out-1/sub cfg.xml',
          '/dir/shard-out-1',
        ),
        isTrue,
      );
    });
  });
  group('the ps invocation', () {
    test(
      'asks ps for a wide command line and matches the shard output directory',
      () {
        final recorded = <String>[];
        final outDir = p.join('/measure/dir', 'shard-out-3');
        final longCommandLine =
            'mutation_test -f all -o ${'x' * 250}$outDir cfg.xml';
        expect(longCommandLine.length, greaterThanOrEqualTo(300));

        final listing = ProcessResult(0, 0, '$longCommandLine\n', '');

        final alive = sweepRunnerAlive(
          '/measure/dir',
          3,
          runSync: (executable, arguments) {
            recorded
              ..clear()
              ..addAll([executable, ...arguments]);
            return listing;
          },
        );

        expect(recorded, ['ps', '-axww', '-o', 'command=']);
        expect(alive, isTrue);
      },
    );

    test('answers false for a listing without the shard output directory', () {
      final longCommandLine =
          'mutation_test -f all -o ${'x' * 250}/measure/dir/shard-out-4 cfg.xml';
      final listing = ProcessResult(0, 0, '$longCommandLine\n', '');

      final alive = sweepRunnerAlive(
        '/measure/dir',
        3,
        runSync: (executable, arguments) => listing,
      );

      expect(alive, isFalse);
    });
  });
}
