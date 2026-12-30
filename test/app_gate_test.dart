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
      '**/*.zorphy.dart',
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

    expect(await gate().run(<String>[]), 3);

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

  test('a coverage usage error (exit 2) is preserved by app-gate', () async {
    coverageExit = 2;

    expect(await gate().run(<String>[]), 2);

    expect(reported(), contains('app-gate: coverage failed (exit 2)'));
  });

  test('a non-coverage step failure still exits 1', () async {
    // Only the coverage step preserves 2/3; every other failing step is a 1.
    processExit = 3;

    expect(await gate().run(<String>[]), 1);

    expect(reported(), contains('app-gate: format failed (exit 3)'));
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

  group('invalid --coverage-min is rejected before any step runs (#315)', () {
    for (final bad in <String>['abc', '101', '-1', 'NaN', 'inf']) {
      test('"--coverage-min $bad" exits 2 before step 1', () async {
        expect(await gate().run(<String>['--coverage-min', bad]), 2);
        expect(calls, isEmpty, reason: 'no step runs before validation');
        expect(errors.join('\n'), contains('coverage-min'));
      });
    }
  });

  test(
    'coverage exempts nested zorphy files with **/*.zorphy.dart (#315)',
    () async {
      expect(await gate().run(<String>[]), 0);

      final exemptAt = coverageArgs.indexOf('--exempt-file');
      expect(exemptAt, isNot(-1));
      expect(coverageArgs[exemptAt + 1], '**/*.zorphy.dart');
    },
  );

  test('a Flutter app runs the X-Ray E2E with flutter test test/xray '
      '--concurrency=2 (#315)', () async {
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: fx_app
description: Flutter fixture for the xray-e2e runner test.
environment:
  sdk: ^3.0.0
dependencies:
  flutter:
    sdk: flutter
''');
    Directory(p.join(root.path, 'test', 'xray')).createSync(recursive: true);

    expect(await gate().run(<String>[]), 0);

    expect(
      calls.map((call) => call.join(' ')),
      contains('flutter test test/xray --concurrency=2'),
      reason: 'a Flutter app must use flutter test, not dart test',
    );
  });

  test('a non-Flutter app keeps `dart test test/xray -j 2` for the X-Ray E2E '
      '(#315)', () async {
    // The root has no pubspec.yaml, so pubspecDeclaresFlutter is false and the
    // dart runner must still be used — the existing suite-exists test covers
    // the command; this pins that a non-flutter pubspec does not switch it.
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: dart_app
description: Dart fixture for the xray-e2e runner test.
environment:
  sdk: ^3.0.0
''');
    Directory(p.join(root.path, 'test', 'xray')).createSync(recursive: true);

    expect(await gate().run(<String>[]), 0);

    expect(
      calls.map((call) => call.join(' ')),
      contains('dart test test/xray -j 2'),
    );
    expect(
      calls.map((call) => call.join(' ')),
      isNot(contains('flutter test test/xray --concurrency=2')),
    );
  });

  test('_coverageGate forwards makeCacheDir so coverage history lands in the '
      'injected cache (#315)', () async {
    // A real package so the coverage command reaches the suite run; the
    // process is stubbed (via the runProcess the gate forwards to
    // CoverageCommand) to emit a 0-coverage lcov, and --coverage-min 0 lets
    // it pass so CoverageCommand records its progress history — which must
    // land in the injected makeCacheDir, not the default user cache.
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: fx_app
description: Coverage fixture for the makeCacheDir forwarding test.
environment:
  sdk: ^3.0.0
dev_dependencies:
  test: ^1.24.0
  coverage: ^1.8.0
''');
    Directory(p.join(root.path, 'lib')).createSync(recursive: true);
    File(p.join(root.path, 'lib', 'a.dart'))
        .writeAsStringSync('int f(int x) => x + 1;\n');
    Directory(p.join(root.path, 'test')).createSync(recursive: true);
    File(p.join(root.path, 'test', 'a_test.dart'))
        .writeAsStringSync('void main() {}\n');

    var stubUsed = false;
    final appGate = AppGate(
      root: root.path,
      emit: lines.add,
      emitError: errors.add,
      makeCacheDir: () => cache,
      runProcess: (executable, arguments, directory) async {
        stubUsed = true;
        // The format_coverage step writes the lcov the measurement reads;
        // emit a valid 0-coverage lcov at its --out path. The suite run just
        // succeeds (no --out=), so it exits 0 and the format step supplies the
        // report the measurement reads.
        String? out;
        for (final a in arguments) {
          if (a.startsWith('--out=')) out = a.substring(6);
        }
        if (out != null) {
          File(out).parent.createSync(recursive: true);
          File(out).writeAsStringSync('SF:lib/a.dart\nDA:1,0\nend_of_record\n');
        }
        return ProcessResult(0, 0, '', '');
      },
      // No runCoverage stub: the real _coverageGate must forward makeCacheDir.
    );

    await appGate.run(<String>[
      '--coverage-min',
      '0',
      '--skip',
      'format',
      '--skip',
      'analyze',
      '--skip',
      'manifest',
      '--skip',
      'audit',
      '--skip',
      'tdd',
      '--skip',
      'xray-020',
      '--skip',
      'xray-e2e',
      '--skip',
      'matrix',
      '--skip',
      'mutation',
    ]);

    // The stubbed process running (proving runProcess forwarding) and the
    // coverage history landing in the injected cache (proving makeCacheDir
    // forwarding) are both required; either missing is the #315 leak.
    expect(
      stubUsed,
      isTrue,
      reason: 'runProcess was not forwarded to CoverageCommand',
    );
    expect(
      File(p.join(cache.path, progressHistoryFile)).existsSync(),
      isTrue,
      reason:
          'coverage progress history must land in the injected makeCacheDir, '
          'not the default user cache (the #315 forwarding leak)',
    );
  });
}
