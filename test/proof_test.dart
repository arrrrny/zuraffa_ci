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
              'expires': '2027-01-01',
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
          contains('dart pub global activate zuraffa_codegen 8.0.0-dev.66'),
          reason: '$file: the proof job must pin zuraffa_codegen 8.0.0-dev.66',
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
      // The gate invocation branches on the manifest profile: app -> --app .
      expect(
        all,
        contains("inputs.manifest-profile == 'app'"),
        reason: 'reusable-dart: the proof job must branch on the app profile',
      );
      expect(
        all,
        contains('--app .'),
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
}
