import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The zuper package root (the tests run with the package root as cwd).
String get _root => Directory.current.path;

/// A fake `zfa proof check` runner: controlled exit code + JSON verdict.
typedef FakeZfa = Future<ProcessResult> Function(List<String> args, String cwd);

ProcessResult _zfaResult(int exitCode, String verdictJson) =>
    ProcessResult(0, exitCode, verdictJson, '');

ProcessResult _greenJson() => _zfaResult(
  0,
  jsonEncode({
    'projectRoot': '/repo',
    'passed': true,
    'exitCode': 0,
    'status': 'PASS',
    'byCode': <String, int>{},
  }),
);

ProcessResult _redJson(int exitCode, String code) => _zfaResult(
  exitCode,
  jsonEncode({
    'projectRoot': '/repo',
    'passed': false,
    'exitCode': exitCode,
    'status': 'FAIL',
    'byCode': <String, int>{code: 1},
  }),
);

/// A green fake runner.
FakeZfa _greenRunner() =>
    (args, cwd) async => _greenJson();

/// A red fake runner with [exitCode].
FakeZfa _redRunner(int exitCode) =>
    (args, cwd) async => _redJson(exitCode, 'ZFA011');

void main() {
  group('ExitProtocol', () {
    test('pins the zfa proof check exit-code mapping', () {
      // The brief: ExitProtocol 0 pass / 1 fail / 3 skew / 4 conflict.
      expect(ExitProtocol.pass, 0);
      expect(ExitProtocol.fail, 1);
      expect(ExitProtocol.skew, 3);
      expect(ExitProtocol.conflict, 4);
      expect(ExitProtocol.name(0), 'pass');
      expect(ExitProtocol.name(1), 'fail');
      expect(ExitProtocol.name(3), 'skew');
      expect(ExitProtocol.name(4), 'conflict');
    });

    test('fails the job on every code but pass', () {
      expect(ExitProtocol.failsJob(ExitProtocol.pass), isFalse);
      expect(ExitProtocol.failsJob(ExitProtocol.fail), isTrue);
      expect(ExitProtocol.failsJob(ExitProtocol.skew), isTrue);
      expect(ExitProtocol.failsJob(ExitProtocol.conflict), isTrue);
    });
  });

  group('ProofCheck negative control', () {
    test('a green input passes the job', () async {
      final check = ProofCheck(root: _root, runner: _greenRunner());
      final result = await check.run();
      expect(result.passesJob, isTrue, reason: 'green must pass the job');
      expect(result.exitCode, 0);
    });

    test('a deliberately-red input fails the job (negative control)', () async {
      for (final red in <int>[
        ExitProtocol.fail,
        ExitProtocol.skew,
        ExitProtocol.conflict,
      ]) {
        final check = ProofCheck(root: _root, runner: _redRunner(red));
        final result = await check.run();
        expect(
          result.passesJob,
          isFalse,
          reason: 'red exit $red must fail the job',
        );
        expect(ExitProtocol.failsJob(result.exitCode), isTrue);
      }
    });

    test('an invalid allowlist fails the job even when zfa is green', () async {
      final directory = Directory.systemTemp.createTempSync('proof_test_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final allowlist = File(
        p.join(directory.path, '.zfa', 'proof_allowlist.json'),
      )..parent.createSync(recursive: true);
      // An entry missing `expires` proves nothing (zuper: suppresses nothing).
      allowlist.writeAsStringSync(
        jsonEncode({
          'entries': {
            'lib/src/legacy.dart': {
              'reason': 'legacy debt',
              'issue': 'https://github.com/arrrrny/zuraffa/issues/1',
            },
          },
        }),
      );

      final check = ProofCheck(root: directory.path, runner: _greenRunner());
      final result = await check.run();
      expect(result.allowlistValid, isFalse);
      expect(
        result.passesJob,
        isFalse,
        reason: 'an unproven allowlist must fail',
      );
    });

    test('a malformed allowlist JSON fails the job', () async {
      final directory = Directory.systemTemp.createTempSync('proof_test_');
      addTearDown(() => directory.deleteSync(recursive: true));
      File(p.join(directory.path, '.zfa', 'proof_allowlist.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{ not json');
      final check = ProofCheck(root: directory.path, runner: _greenRunner());
      final result = await check.run();
      expect(result.allowlistValid, isFalse);
      expect(
        result.passesJob,
        isFalse,
        reason: 'an unreadable allowlist must fail',
      );
    });

    test('an allowlist entry that is not an object fails the job', () async {
      final directory = Directory.systemTemp.createTempSync('proof_test_');
      addTearDown(() => directory.deleteSync(recursive: true));
      File(p.join(directory.path, '.zfa', 'proof_allowlist.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'entries': {'lib/src/legacy.dart': 'not an object'},
          }),
        );
      final check = ProofCheck(root: directory.path, runner: _greenRunner());
      final result = await check.run();
      expect(result.allowlistValid, isFalse);
      expect(result.passesJob, isFalse);
    });

    test(
      'an allowlist entry with a non-string expires fails the job',
      () async {
        final directory = Directory.systemTemp.createTempSync('proof_test_');
        addTearDown(() => directory.deleteSync(recursive: true));
        File(p.join(directory.path, '.zfa', 'proof_allowlist.json'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(
            jsonEncode({
              'entries': {
                'lib/src/legacy.dart': {
                  'reason': 'legacy debt',
                  'issue': 'https://github.com/arrrrny/zuraffa/issues/1',
                  'expires': 123,
                },
              },
            }),
          );
        final check = ProofCheck(root: directory.path, runner: _greenRunner());
        final result = await check.run();
        expect(result.allowlistValid, isFalse);
        expect(result.passesJob, isFalse);
      },
    );

    test('a well-formed allowlist passes with a green run', () async {
      final directory = Directory.systemTemp.createTempSync('proof_test_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final allowlist = File(
        p.join(directory.path, '.zfa', 'proof_allowlist.json'),
      )..parent.createSync(recursive: true);
      allowlist.writeAsStringSync(
        jsonEncode({
          'entries': {
            'lib/src/legacy.dart': {
              'reason': 'legacy debt',
              'issue': 'https://github.com/arrrrny/zuraffa/issues/1',
              'expires': '2030-01-01',
            },
          },
        }),
      );

      final check = ProofCheck(root: directory.path, runner: _greenRunner());
      final result = await check.run();
      expect(result.allowlistValid, isTrue);
      expect(result.passesJob, isTrue);
    });

    test('an absent allowlist is vacuously valid', () async {
      final directory = Directory.systemTemp.createTempSync('proof_test_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final check = ProofCheck(root: directory.path, runner: _greenRunner());
      final result = await check.run();
      expect(result.allowlistValid, isTrue);
      expect(result.passesJob, isTrue);
    });

    test(
      'the app variant runs the brief command `zfa proof check --app . --json`',
      () async {
        List<String>? seen;
        final check = ProofCheck(
          root: _root,
          runner: (args, cwd) async {
            seen = args;
            return _greenJson();
          },
        );
        final result = await check.run(app: true, appPath: '.');
        expect(result.passesJob, isTrue);
        expect(seen, isNotNull);
        // The brief's exact app-variant command, argument for argument.
        expect(seen, ['proof', 'check', '--json', '--app', '.']);
      },
    );
  });

  group('reusable workflow proof job', () {
    test('Dart/Flutter/federated workflows expose a pinned proof job', () {
      for (final file in <String>[
        'reusable-dart.yml',
        'reusable-flutter.yml',
        'reusable-federated-plugin.yml',
      ]) {
        final doc = loadYaml(
          File(p.join(_root, '.github', 'workflows', file)).readAsStringSync(),
        ) as Map<Object?, Object?>;
        final jobs = doc['jobs'] as Map<Object?, Object?>;
        final proof = jobs['proof'];
        expect(proof, isNotNull, reason: '$file has no proof job');

        final steps =
            (proof as Map<Object?, Object?>)['steps'] as List<Object?>;
        final runs = <String>[
          for (final step in steps)
            if (step is Map<Object?, Object?> && step['run'] is String)
              step['run'] as String,
        ];
        final all = runs.join('\n');

        // The tool is pinned to the released zuraffa_codegen the fleet resolves.
        expect(
          all,
          contains('dart pub global activate zuraffa_codegen 8.0.0-dev.70'),
          reason: '$file: the proof job must pin zuraffa_codegen 8.0.0-dev.70',
        );
        // The job runs the proof gate through zuper, which runs the brief's
        // `zfa proof check` and applies ExitProtocol (fail on non-zero).
        expect(
          all,
          contains('zci proof-check'),
          reason: '$file: the proof job must run the proof gate',
        );
      }
    });

    test('the app profile selects the --app proof variant', () {
      final doc = loadYaml(
        File(p.join(_root, '.github', 'workflows', 'reusable-dart.yml'))
            .readAsStringSync(),
      ) as Map<Object?, Object?>;
      final jobs = doc['jobs'] as Map<Object?, Object?>;
      final proof = jobs['proof'] as Map<Object?, Object?>;
      final steps = proof['steps'] as List<Object?>;
      final runs = <String>[
        for (final step in steps)
          if (step is Map<Object?, Object?> && step['run'] is String)
            step['run'] as String,
      ];
      final all = runs.join('\n');
      // The gate invocation branches on the manifest profile: the profile
      // crosses into the step as an env value and a shell `case` maps
      // app -> --app . — no input lands inline in run:.
      final proofStep = steps.firstWhere(
        (step) =>
            step is Map<Object?, Object?> &&
            ((step['run'] as String? ?? '').contains('proof-check')),
      ) as Map<Object?, Object?>;
      final env = proofStep['env'] as Map<Object?, Object?>;
      expect(
        env['INPUT_MANIFEST_PROFILE'],
        r'${{ inputs.manifest-profile }}',
        reason: 'reusable-dart: the profile input crosses into the step as an env value',
      );
      final run = proofStep['run'] as String;
      expect(
        run,
        contains('app) set -- --app . ;;'),
        reason: 'reusable-dart: the app variant must pass --app .',
      );
      // The package default runs the plain gate (no --app).
      expect(
        all,
        contains('zci proof-check'),
        reason: 'reusable-dart: the package variant runs the gate',
      );
    });
  });

  group('ProofAllowlist expiry', () {
    /// Writes a one-entry allowlist with [expires] and reads it back.
    ProofAllowlist readWith(String expires, {DateTime? now}) {
      final directory = Directory.systemTemp.createTempSync('proof_allowlist_');
      addTearDown(() => directory.deleteSync(recursive: true));
      File(p.join(directory.path, '.zfa', 'proof_allowlist.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'entries': {
              'lib/legacy.dart': {
                'reason': 'temp',
                'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
                'expires': expires,
              },
            },
          }),
        );
      return ProofAllowlist.read(directory.path, now: now);
    }

    test('accepts a future expiry', () {
      final result = readWith('2030-01-01', now: DateTime(2026, 12, 27));
      expect(result.valid, isTrue, reason: result.error ?? '');
    });

    test('accepts an expiry that is today (boundary inclusive)', () {
      final result = readWith(
        '2026-12-27',
        now: DateTime(2026, 12, 27, 23, 59),
      );
      expect(result.valid, isTrue, reason: result.error ?? '');
    });

    test('rejects a past expiry, naming the entry and the expiry', () {
      final result = readWith('2020-01-01', now: DateTime(2026, 12, 27));
      expect(result.valid, isFalse);
      expect(result.error, contains('lib/legacy.dart'));
      expect(result.error, contains('2020-01-01'));
    });

    test(
      'rejects a malformed expires date, naming the entry and the expiry',
      () {
        for (final bad in <String>[
          'not-a-date',
          '2020-13-01',
          '2020-02-30',
          '2020-1-01',
          '2031-02-30',
        ]) {
          final result = readWith(bad, now: DateTime(2026, 12, 27));
          expect(result.valid, isFalse, reason: '$bad should be rejected');
          expect(result.error, contains('lib/legacy.dart'));
          expect(result.error, contains(bad));
        }
      },
    );
  });

  /// Runs `zci proof-check` as a subprocess with a controlled `zfa` on PATH.
  /// The fake `zfa` prints [stdout]/[stderr] and exits [exitCode]. When
  /// [pathOverride] is null the fake directory is prepended to the inherited
  /// PATH; when set, PATH becomes exactly that (used for the missing-zfa case).
  ///
  /// The fake lives in `/tmp`, not `systemTemp`: the lane's TMPDIR
  /// (`/var/tmp/lane-task-*/tmp`) is mounted noexec, so an executable planted
  /// there cannot be run and the child reports ENOENT for `zfa`.
  Future<ProcessResult> runProofCheck({
    required String stdout,
    required String stderr,
    required int exitCode,
    String? pathOverride,
    List<String> extraArgs = const <String>[],
  }) async {
    final base = Directory('/tmp').existsSync()
        ? '/tmp'
        : Directory.systemTemp.path;
    final directory = Directory(base).createTempSync('proof_check_312_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final outFile = p.join(directory.path, 'out.json');
    final errFile = p.join(directory.path, 'err.txt');
    File(outFile).writeAsStringSync(stdout);
    File(errFile).writeAsStringSync(stderr);
    // The fake zfa cats the preloaded body and exits with the given code.
    final script =
        '#!/bin/sh\n'
        'cat "$outFile"\n'
        'cat "$errFile" >&2\n'
        'exit $exitCode\n';
    final zfa = File(p.join(directory.path, 'zfa'))..writeAsStringSync(script);
    await Process.run('chmod', ['+x', zfa.path]);
    return Process.run(
      Platform.resolvedExecutable,
      ['run', 'bin/zci.dart', 'proof-check', ...extraArgs],
      workingDirectory: _root,
      environment: <String, String>{
        ...Platform.environment,
        'PATH':
            pathOverride ??
            '${directory.path}:${Platform.environment['PATH'] ?? ''}',
      },
    );
  }

  group('ProofCheckCommand output contract', () {
    test('stdout is strictly the zfa JSON report; the verdict summary goes to stderr', () async {
      final result = await runProofCheck(
        stdout: '{"projectRoot":"/repo","passed":true,"exitCode":0,"status":"PASS","byCode":{}}',
        stderr: '',
        exitCode: 0,
      );
      expect(result.exitCode, 0, reason: 'stderr=${result.stderr}');
      // stdout parses as the JSON report and nothing else, so `| jq` works.
      final report = jsonDecode(result.stdout as String);
      expect(report, isA<Map<String, dynamic>>());
      expect(report['passed'], isTrue);
      // The verdict summary is NOT on stdout (it would break jq)...
      expect(result.stdout, isNot(contains('zfa proof check exit pass')));
      // ...and it is on stderr instead.
      expect(result.stderr, contains('zfa proof check exit pass'));
    });

    test('a non-zero zfa exit carrying stderr surfaces that stderr on the command stderr', () async {
      final result = await runProofCheck(
        stdout: '{"projectRoot":"/repo","passed":false,"exitCode":1,"status":"FAIL","byCode":{"ZFA011":1}}',
        stderr: 'ZFA011: the allowlist is unproven',
        exitCode: 1,
      );
      expect(result.exitCode, 1);
      // stdout is still the pure JSON report.
      expect(jsonDecode(result.stdout as String), isA<Map<String, dynamic>>());
      // The zfa stderr is forwarded, not swallowed (bug 2).
      expect(result.stderr, contains('ZFA011: the allowlist is unproven'));
      expect(result.stderr, contains('zfa proof check exit fail'));
    });

    test('a missing zfa executable exits 2 with an install hint instead of crashing', () async {
      // A PATH with the usual tools but no resolvable zfa (hermetic: drop any
      // directory holding an executable zfa, keep the rest so `dart run` works).
      final cleaned = (Platform.environment['PATH'] ?? '')
          .split(':')
          .where(
            (dir) => dir.isNotEmpty && !File(p.join(dir, 'zfa')).existsSync(),
          )
          .join(':');
      final result = await runProofCheck(
        stdout: '',
        stderr: '',
        exitCode: 0,
        pathOverride: cleaned,
      );
      expect(
        result.exitCode,
        2,
        reason: 'stdout=${result.stdout} stderr=${result.stderr}',
      );
      expect(result.stderr, contains('could not run zfa'));
      expect(result.stderr, contains('activate zuraffa_codegen'));
      expect(result.stderr, isNot(contains('Unhandled exception')));
    });

    test('an unexpected positional argument exits 2', () async {
      // A green fake zfa so the pre-fix command would exit 0 if it ignored the
      // positional (bug 3): the test must fail pre-fix on the exit code.
      final result = await runProofCheck(
        stdout: '{"projectRoot":"/repo","passed":true,"exitCode":0,"status":"PASS","byCode":{}}',
        stderr: '',
        exitCode: 0,
        extraArgs: <String>['unexpected'],
      );
      expect(
        result.exitCode,
        2,
        reason: 'stdout=${result.stdout} stderr=${result.stderr}',
      );
      expect(result.stderr, contains('unexpected argument'));
      // The gate did NOT run: no JSON report on stdout.
      expect(result.stdout, isNot(contains('"passed"')));
    });
  });

  group('ProofResult stderr capture', () {
    test('ProofCheck carries the zfa stderr into ProofResult.stderr', () async {
      final check = ProofCheck(
        root: _root,
        runner: (args, cwd) async =>
            ProcessResult(0, 1, jsonEncode({'passed': false}), 'ZFA011: boom'),
      );
      final result = await check.run();
      expect(result.stderr, contains('ZFA011: boom'));
    });
  });
}
