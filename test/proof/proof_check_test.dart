import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A repository root with [allowlist] written under `.zfa/`, or no allowlist
/// file at all when null.
Directory rootWith(Object? allowlist) {
  final root = Directory.systemTemp.createTempSync('proof_check_mirror_');
  addTearDown(() => root.deleteSync(recursive: true));
  if (allowlist == null) return root;
  File(p.join(root.path, ProofAllowlist.allowlistPath))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(jsonEncode(allowlist));
  return root;
}

/// A green allowlist entry that expires well after any test run.
Map<String, Object?> get _validEntry => <String, Object?>{
  'lib/a.dart': <String, Object?>{
    'reason': 'legacy debt',
    'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
    'expires': '2999-01-01',
  },
};

String _reportJson(bool passed) => jsonEncode(<String, Object?>{
  'projectRoot': '/repo',
  'passed': passed,
  'exitCode': passed ? 0 : 1,
  'status': passed ? 'PASS' : 'FAIL',
  'byCode': <String, int>{},
});

/// Records every call the check makes, and answers with a fixed result.
class _RecordingRunner {
  _RecordingRunner(this.reply);

  final ProcessResult Function(List<String> args) reply;
  final List<List<String>> calls = <List<String>>[];
  final List<String> directories = <String>[];

  Future<ProcessResult> call(List<String> args, String cwd) async {
    calls.add(args);
    directories.add(cwd);
    return reply(args);
  }
}

void main() {
  group('ProofCheck invocation', () {
    test('the package variant runs `proof check --json` in the root', () async {
      final runner = _RecordingRunner(
        (_) => ProcessResult(1, 0, _reportJson(true), ''),
      );
      final check = ProofCheck(root: '/repo', runner: runner.call);

      final result = await check.run();

      expect(runner.calls, <List<String>>[
        <String>['proof', 'check', '--json'],
      ]);
      expect(runner.directories, <String>['/repo']);
      expect(result.exitCode, 0);
    });

    test('the app variant appends `--app <path>` after `--json`', () async {
      final runner = _RecordingRunner(
        (_) => ProcessResult(1, 0, _reportJson(true), ''),
      );
      final check = ProofCheck(root: '/repo', runner: runner.call);

      await check.run(app: true, appPath: 'packages/app');

      expect(runner.calls.single, <String>[
        'proof',
        'check',
        '--json',
        '--app',
        'packages/app',
      ]);
    });

    test('the app flag and the app path are independent', () async {
      final runner = _RecordingRunner(
        (_) => ProcessResult(1, 0, _reportJson(true), ''),
      );
      final check = ProofCheck(root: '/repo', runner: runner.call);

      // `app: false` ignores the path entirely.
      await check.run(app: false, appPath: 'ignored');
      expect(runner.calls.single, <String>['proof', 'check', '--json']);

      // `app: true` with the default path audits `.`.
      await check.run(app: true);
      expect(runner.calls.last, <String>[
        'proof',
        'check',
        '--json',
        '--app',
        '.',
      ]);
    });

    test('the default executable is `zfa`; a test may name another', () {
      expect(ProofCheck(root: '/repo').zfaExecutable, 'zfa');
      expect(
        ProofCheck(root: '/repo', zfaExecutable: '/opt/zfa-8').zfaExecutable,
        '/opt/zfa-8',
      );
    });

    test('the check runs once per `run` call, never cached', () async {
      var exitCode = 0;
      final runner = _RecordingRunner(
        (_) => ProcessResult(1, exitCode, _reportJson(exitCode == 0), ''),
      );
      final check = ProofCheck(root: '/repo', runner: runner.call);

      final first = await check.run();
      exitCode = ExitProtocol.fail;
      final second = await check.run();

      expect(runner.calls, hasLength(2));
      expect(first.passesJob, isTrue);
      expect(second.passesJob, isFalse);
    });
  });

  group('ProofCheck stdout normalization', () {
    Future<ProofResult> runWith(Object? stdout) => ProofCheck(
      root: '/repo',
      runner: (_, _) async => ProcessResult(1, 0, stdout, ''),
    ).run();

    test('a String stdout is kept verbatim', () async {
      final result = await runWith('{"passed":true}');

      expect(result.report, '{"passed":true}');
    });

    test('a byte stdout is decoded as UTF-8', () async {
      final result = await runWith(Uint8List.fromList(utf8.encode('é ✓')));

      expect(result.report, 'é ✓');
    });

    test('an empty byte stdout decodes to the empty string', () async {
      final result = await runWith(Uint8List(0));

      expect(result.report, '');
    });

    test('a null stdout reads as an empty report', () async {
      final result = await runWith(null);

      expect(result.report, '');
    });

    test('an int stdout is stringified, never a crash', () async {
      final result = await runWith(7);

      expect(result.report, '7');
    });
  });

  group('ProofResult verdict', () {
    test('a green run with a well-formed allowlist passes the job', () async {
      final root = rootWith(<String, Object?>{'entries': _validEntry});
      final result = await ProofCheck(
        root: root.path,
        runner: (_, _) async => ProcessResult(1, 0, _reportJson(true), ''),
      ).run();

      expect(result.exitCode, 0);
      expect(result.allowlistValid, isTrue);
      expect(result.allowlistError, isNull);
      expect(result.passesJob, isTrue);
      expect(result.summary, 'zfa proof check exit pass');
    });

    test('an absent allowlist passes with a green run', () async {
      final root = rootWith(null);
      final result = await ProofCheck(
        root: root.path,
        runner: (_, _) async => ProcessResult(1, 0, _reportJson(true), ''),
      ).run();

      expect(result.allowlistValid, isTrue);
      expect(result.passesJob, isTrue);
    });

    test('every red protocol code fails the job', () async {
      for (final red in <int>[
        ExitProtocol.fail,
        ExitProtocol.skew,
        ExitProtocol.conflict,
      ]) {
        final result = await ProofCheck(
          root: '/repo',
          runner: (_, _) async => ProcessResult(1, red, _reportJson(false), ''),
        ).run();

        expect(
          result.passesJob,
          isFalse,
          reason: 'exit $red must fail the job',
        );
        expect(
          result.summary,
          'zfa proof check exit ${ExitProtocol.name(red)}',
        );
      }
    });

    test('an exit code outside the protocol is `unknown` and fails', () async {
      final result = await ProofCheck(
        root: '/repo',
        runner: (_, _) async => ProcessResult(1, 2, '', ''),
      ).run();

      expect(result.summary, 'zfa proof check exit unknown');
      expect(result.passesJob, isFalse);
    });

    test(
      'an invalid allowlist fails the job before the exit code is read',
      () async {
        final root = rootWith(<String, Object?>{
          'entries': <String, Object?>{
            'lib/a.dart': <String, Object?>{'reason': 'x'},
          },
        });
        final result = await ProofCheck(
          root: root.path,
          runner: (_, _) async => ProcessResult(1, 0, _reportJson(true), ''),
        ).run();

        expect(result.allowlistValid, isFalse);
        expect(
          result.allowlistError,
          'entry "lib/a.dart" is missing issue, expires',
        );
        expect(result.passesJob, isFalse);
        expect(result.summary, startsWith('allowlist invalid: '));
        expect(
          result.summary,
          'allowlist invalid: entry "lib/a.dart" is missing issue, expires',
        );
      },
    );

    test(
      'the allowlist verdict wins the summary over a red exit code',
      () async {
        final root = rootWith('{ broken');
        final result = await ProofCheck(
          root: root.path,
          runner: (_, _) async => ProcessResult(1, ExitProtocol.fail, '', ''),
        ).run();

        expect(result.exitCode, ExitProtocol.fail);
        expect(result.summary, startsWith('allowlist invalid: '));
        expect(result.summary, isNot(contains('zfa proof check exit')));
      },
    );

    test('stderr is carried through untouched', () async {
      final result = await ProofCheck(
        root: '/repo',
        runner: (_, _) async => ProcessResult(
          1,
          ExitProtocol.fail,
          _reportJson(false),
          'ZFA011: the allowlist is unproven',
        ),
      ).run();

      expect(result.stderr, 'ZFA011: the allowlist is unproven');
    });

    test('ProofResult defaults are empty and a hand-built verdict agrees', () {
      const result = ProofResult(
        exitCode: ExitProtocol.pass,
        allowlistValid: true,
      );

      expect(result.report, '');
      expect(result.stderr, '');
      expect(result.allowlistError, null);
      expect(result.passesJob, isTrue);
      expect(result.summary, 'zfa proof check exit pass');
    });
  });
}
