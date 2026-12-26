import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/progress.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory root;
  late Directory cache;
  late List<List<String>> calls;
  late List<String> lines;
  late List<String> errors;
  late List<String> manifestArgs;
  late List<String> coverageArgs;
  late int processExit;
  late int manifestExit;
  late int coverageExit;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_app_gate_');
    cache = Directory.systemTemp.createTempSync('zuraffa_ci_app_gate_cache_');
    calls = <List<String>>[];
    lines = <String>[];
    errors = <String>[];
    manifestArgs = <String>[];
    coverageArgs = <String>[];
    processExit = 0;
    manifestExit = 0;
    coverageExit = 0;
  });

  tearDown(() {
    root.deleteSync(recursive: true);
    cache.deleteSync(recursive: true);
  });

  AppGate gate({Directory Function()? makeCacheDir}) => AppGate(
    root: root.path,
    emit: lines.add,
    emitError: errors.add,
    makeCacheDir: makeCacheDir ?? () => cache,
    runProcess: (executable, arguments, directory) async {
      calls.add(<String>[executable, ...arguments]);
      return ProcessResult(0, processExit, 'step output\n', 'step error\n');
    },
    runManifest: (arguments) async {
      manifestArgs = arguments;
      return manifestExit;
    },
    runCoverage: (arguments) async {
      coverageArgs = arguments;
      return coverageExit;
    },
  );

  String reported() => <String>[...lines, ...errors].join('\n');

  group('the mutation step grades the declared scope (zuraffa_ci#182)', () {
    test(
      'a repo with a manifest grades with --config mutation-scope.xml',
      () async {
        File(p.join(root.path, 'mutation-scope.xml'))
          ..createSync(recursive: true)
          ..writeAsStringSync('<mutations version="1.2"></mutations>');
        expect(await gate().run(const <String>[]), 0);
        final mutation = calls.last;
        expect(mutation.take(2), ['dart', 'run']);
        expect(mutation, contains('zuraffa_mutation_gate:zmutation_gate'));
        expect(mutation, contains('--config'));
        expect(mutation, contains('mutation-scope.xml'));
        expect(mutation, isNot(contains('--auto-scope')));
        expect(mutation, contains('--changed-only'));
      },
    );

    test('a repo without a manifest falls back to --auto-scope', () async {
      expect(await gate().run(const <String>[]), 0);
      final mutation = calls.last;
      expect(mutation, contains('--auto-scope'));
      expect(mutation, contains('--changed-only'));
      expect(mutation, isNot(contains('--config')));
    });
  });

  test('progress narrates every step and ends with a summary', () async {
    expect(await gate().run(<String>['--progress', 'plain']), 0);

    final progress = errors
        .where((line) => line.startsWith('[app-gate]'))
        .toList();
    expect(progress, isNotEmpty);
    expect(progress.any((line) => line.contains('format')), isTrue);
    expect(progress.any((line) => line.contains('steps')), isTrue);
    expect(progress.last, startsWith('[app-gate] summary:'));
  });

  test(
    'records its duration and feeds the previous run into the first ETA',
    () async {
      final historyFile = File(p.join(cache.path, 'progress-history.json'));
      final key = progressHistoryKey('app-gate', root.path);
      historyFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          key: <String, Object?>{
            'durationMs': 1800000,
            'recordedAt': '2026-12-18T00:00:00.000Z',
          },
        }),
      );

      expect(await gate().run(<String>['--progress', 'plain']), 0);

      final progress = errors
          .where((line) => line.startsWith('[app-gate]'))
          .toList();
      expect(
        progress.any(
          (line) => line.contains('ETA ') && !line.contains('ETA unknown'),
        ),
        isTrue,
        reason: progress.join('\n'),
      );
      final entries =
          jsonDecode(historyFile.readAsStringSync()) as Map<String, Object?>;
      expect(
        (entries[key] as Map<String, Object?>)['durationMs'],
        isNot(1800000),
        reason: 'the completed run replaced the seeded entry',
      );
    },
  );

  test('a failing gate records nothing', () async {
    processExit = 65;

    expect(await gate().run(<String>[]), 1);
    expect(
      File(p.join(cache.path, 'progress-history.json')).existsSync(),
      isFalse,
    );
  });

  test('the gate runs the whole chain in order', () async {
    expect(await gate().run(<String>[]), 0);

    expect(calls, <List<String>>[
      <String>['dart', 'format', '--set-exit-if-changed', '.'],
      <String>['dart', 'analyze', '--fatal-infos'],
      <String>['zfa', 'audit'],
      <String>['zfa', 'tdd', 'verify', '--branch'],
      <String>['zfa', 'proof', 'check', '--app', '.'],
      <String>[
        'dart',
        'run',
        'zuraffa_mutation_gate:zmutation_gate',
        '--auto-scope',
        '--changed-only',
      ],
    ]);
    expect(manifestArgs, <String>['--profile', 'app']);
    expect(coverageArgs, <String>[
      '--min',
      '100',
      '--runner',
      'auto',
      '--exempt-file',
      '*.zorphy.dart',
      '--exempt-marker',
      '// GENERATED BY zuraffa_codegen',
    ]);
    expect(reported(), contains('app-gate: OK'));
  });

  test(
    '--skip removes a step and --matrix adds one before the sweep',
    () async {
      expect(await gate().run(<String>['--skip', 'audit', '--matrix']), 0);

      final ids = calls.map((call) => call.join(' ')).toList();
      expect(ids, isNot(contains('zfa audit')));
      expect(ids, contains('zfa test --matrix'));
      expect(
        ids.indexOf('zfa test --matrix'),
        lessThan(
          ids.indexOf(
            'dart run zuraffa_mutation_gate:zmutation_gate --auto-scope --changed-only',
          ),
        ),
      );
    },
  );

  test('the X-Ray E2E runs only when the suite exists', () async {
    expect(await gate().run(<String>[]), 0);
    expect(
      calls.map((call) => call.join(' ')),
      isNot(contains('dart test test/xray -j 2')),
    );

    Directory(p.join(root.path, 'test', 'xray')).createSync(recursive: true);
    calls.clear();
    expect(await gate().run(<String>[]), 0);
    expect(
      calls.map((call) => call.join(' ')),
      contains('dart test test/xray -j 2'),
    );
  });

  test('--coverage-min reaches the coverage step', () async {
    expect(await gate().run(<String>['--coverage-min', '95']), 0);

    expect(coverageArgs.take(2), <String>['--min', '95']);
  });

  test('a failing step stops the chain and the gate exits 1', () async {
    processExit = 65;

    expect(await gate().run(<String>[]), 1);

    expect(calls, hasLength(1), reason: 'nothing runs after the first failure');
    expect(reported(), contains('app-gate: format failed (exit 65)'));
  });

  test('a failing manifest step stops before the external tools', () async {
    manifestExit = 1;

    expect(await gate().run(<String>[]), 1);

    expect(calls.map((call) => call.first), isNot(contains('zfa')));
    expect(reported(), contains('app-gate: manifest failed (exit 1)'));
  });

  test('a failing coverage step is reported with its own exit', () async {
    coverageExit = 3;

    expect(await gate().run(<String>[]), 1);

    expect(reported(), contains('app-gate: coverage failed (exit 3)'));
    expect(
      calls.map((call) => call.join(' ')),
      isNot(
        contains(
          'dart run zuraffa_mutation_gate:zmutation_gate --auto-scope --changed-only',
        ),
      ),
    );
  });

  test('a missing executable is a failed step, not a crash', () async {
    final missing = AppGate(
      root: root.path,
      emit: lines.add,
      emitError: errors.add,
      runProcess: (executable, arguments, directory) async {
        throw ProcessException(
          executable,
          arguments,
          'No such file or directory',
          2,
        );
      },
      runManifest: (arguments) async => 0,
      runCoverage: (arguments) async => 0,
    );

    expect(await missing.run(<String>[]), 1);

    expect(reported(), contains('app-gate: could not run dart'));
    expect(reported(), contains('app-gate: format failed (exit 127)'));
  });

  test('an unknown --skip value is a usage error', () async {
    expect(await gate().run(<String>['--skip', 'nope']), 2);
    expect(errors.join('\n'), contains('unknown step'));
    expect(calls, isEmpty);
  });

  test('an unknown flag is a usage error', () async {
    expect(await gate().run(<String>['--bogus']), 2);
  });

  test('--help documents every step and exits 0', () async {
    expect(await gate().run(<String>['--help']), 0);

    final help = lines.join('\n');
    for (final id in AppGate.stepIds) {
      expect(help, contains(id), reason: id);
    }
    expect(calls, isEmpty);
  });
}
