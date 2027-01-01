import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// Runs `zci proof-check` with a fake `zfa` planted first on PATH.
///
/// The fake prints [report] on stdout, [zfaStderr] on stderr and exits
/// [zfaExit]. The returned record carries the command's exit code and both
/// streams, so every contract can be asserted on the real binary.
Future<ProcessResult> runProofCheck({
  String report = '{"passed":true,"exitCode":0,"status":"PASS"}',
  String zfaStderr = '',
  int zfaExit = 0,
  List<String> arguments = const <String>[],
  String? cwd,
}) async {
  // `/tmp`, not systemTemp: a lane's TMPDIR can be mounted noexec, where a
  // planted executable cannot run.
  final directory = Directory('/tmp').createTempSync('proof_cmd_mirror_');
  addTearDown(() => directory.deleteSync(recursive: true));
  final reportFile = File(p.join(directory.path, 'report.json'))
    ..writeAsStringSync(report);
  final errFile = File(p.join(directory.path, 'err.txt'))
    ..writeAsStringSync(zfaStderr);
  final zfa = File(p.join(directory.path, 'zfa'))
    ..writeAsStringSync(
      '#!/bin/sh\n'
      'cat "${reportFile.path}"\n'
      'cat "${errFile.path}" >&2\n'
      'exit $zfaExit\n',
    );
  Process.runSync('chmod', <String>['+x', zfa.path]);

  return Process.run(
    Platform.resolvedExecutable,
    <String>[
      '--packages=${p.absolute('.dart_tool/package_config.json')}',
      'run',
      p.absolute('bin/zci.dart'),
      'proof-check',
      ...arguments,
    ],
    workingDirectory: cwd ?? Directory.current.path,
    environment: <String, String>{
      ...Platform.environment,
      'PATH': '${directory.path}:${Platform.environment['PATH'] ?? ''}',
    },
  );
}

/// A `--help` run: the fake `zfa` is never reached, so its exit is irrelevant.
Future<ProcessResult> runHelp() => runProofCheck(
  arguments: <String>['--help'],
  zfaExit: 99,
  report: 'should never be printed',
);

void main() {
  group('ProofCheckCommand routing', () {
    test('--help prints the usage on stdout and exits 0', () async {
      final result = await runHelp();

      expect(result.exitCode, 0, reason: 'stderr=${result.stderr}');
      expect(
        result.stdout,
        startsWith('Usage: zci proof-check [--app <path>]'),
      );
      expect(result.stdout, contains('--app <path>'));
      expect(result.stdout, contains('Runs `zfa proof check --json`'));
      expect(result.stdout, contains('0 pass, 1 fail, and 2 on a usage error'));
      expect(result.stdout, isNot(contains('should never be printed')));
      expect(result.stderr, '');
    });

    test('-h is the help abbreviation', () async {
      final result = await runProofCheck(
        arguments: <String>['-h'],
        zfaExit: 99,
        report: 'should never be printed',
      );

      expect(result.exitCode, 0);
      expect(result.stdout, startsWith('Usage: zci proof-check'));
    });

    test('a pass prints the JSON report verbatim on stdout and the verdict '
        'on stderr', () async {
      final report = jsonEncode(<String, Object?>{
        'projectRoot': '/repo',
        'passed': true,
        'exitCode': 0,
        'status': 'PASS',
        'byCode': <String, int>{},
      });
      final result = await runProofCheck(report: report);

      expect(result.exitCode, 0, reason: 'stderr=${result.stderr}');
      expect((result.stdout as String).trim(), report);
      expect(jsonDecode(result.stdout as String), isA<Map<String, dynamic>>());
      expect(result.stderr, 'zfa proof check exit pass\n');
    });

    test(
      '--app <path> forwards the path to zfa, argument for argument',
      () async {
        // The fake records its argv so the forwarded `--app` can be asserted.
        final directory = Directory('/tmp').createTempSync('proof_cmd_app_');
        addTearDown(() => directory.deleteSync(recursive: true));
        final argv = File(p.join(directory.path, 'argv.txt'));
        final zfa = File(p.join(directory.path, 'zfa'))
          ..writeAsStringSync(
            '#!/bin/sh\n'
            'printf "%s\\n" "\$@" > "${argv.path}"\n'
            'exit 0\n',
          );
        Process.runSync('chmod', <String>['+x', zfa.path]);
        final result = await Process.run(
          Platform.resolvedExecutable,
          <String>[
            'run',
            'bin/zci.dart',
            'proof-check',
            '--app',
            'packages/app',
          ],
          workingDirectory: Directory.current.path,
          environment: <String, String>{
            ...Platform.environment,
            'PATH': '${directory.path}:${Platform.environment['PATH'] ?? ''}',
          },
        );

        expect(result.exitCode, 0, reason: 'stderr=${result.stderr}');
        expect(argv.readAsStringSync().trim().split('\n'), <String>[
          'proof',
          'check',
          '--json',
          '--app',
          'packages/app',
        ]);
        expect(result.stderr, contains('zfa proof check exit pass'));
      },
    );

    test('--app without a value is a usage error', () async {
      final result = await runProofCheck(
        arguments: <String>['--app'],
        zfaExit: 99,
        report: 'should never be printed',
      );

      expect(result.exitCode, 2);
      expect(
        result.stderr,
        startsWith('proof-check: Missing argument for "--app".\n'),
      );
      // A parse error prints the message, a blank line, then the usage block
      // (the options on their own indented lines).
      expect(result.stderr, contains('\n\n    --app     Audit the consumer'));
      expect(result.stderr, contains('-h, --help'));
      expect(result.stdout, '');
    });

    test('an unknown flag is a usage error, and the gate never runs', () async {
      final result = await runProofCheck(
        arguments: <String>['--strict'],
        zfaExit: 99,
        report: 'should never be printed',
      );

      expect(result.exitCode, 2);
      expect(
        result.stderr,
        startsWith('proof-check: Could not find an option named "--strict".\n'),
      );
      expect(result.stderr, contains('\n\n    --app     Audit the consumer'));
      expect(result.stdout, '');
    });

    test(
      'an unexpected positional is a usage error, and the gate never runs',
      () async {
        final result = await runProofCheck(
          arguments: <String>['unexpected'],
          zfaExit: 99,
          report: 'should never be printed',
        );

        expect(result.exitCode, 2);
        // A positional is not a parse error: the message is followed by the
        // usage block on the next line, with no blank line between them.
        expect(
          result.stderr,
          startsWith(
            'proof-check: unexpected argument(s): unexpected\n'
            '    --app     Audit the consumer',
          ),
        );
        expect(result.stderr, isNot(contains('\n\n')));
        expect(result.stdout, '');
      },
    );

    test('several positionals are all named', () async {
      final result = await runProofCheck(
        arguments: <String>['a', 'b'],
        zfaExit: 99,
        report: 'should never be printed',
      );

      expect(result.exitCode, 2);
      expect(
        result.stderr,
        contains('proof-check: unexpected argument(s): a b'),
      );
    });
  });

  group('ProofCheckCommand verdicts', () {
    test(
      'a red zfa exits 1, prints the report, the summary and the zfa stderr',
      () async {
        final report = jsonEncode(<String, Object?>{
          'projectRoot': '/repo',
          'passed': false,
          'exitCode': 1,
          'status': 'FAIL',
          'byCode': <String, int>{'ZFA011': 1},
        });
        final result = await runProofCheck(
          report: report,
          zfaStderr: 'ZFA011: the allowlist is unproven',
          zfaExit: ExitProtocol.fail,
        );

        expect(result.exitCode, 1);
        expect((result.stdout as String).trim(), report);
        final stderr = result.stderr as String;
        expect(stderr, contains('zfa proof check exit fail'));
        expect(stderr, contains('ZFA011: the allowlist is unproven'));
        expect(
          stderr,
          endsWith('proof-check: FAIL — zfa proof check exit fail\n'),
        );
      },
    );

    test('a skew or conflict exit is a failure too', () async {
      for (final red in <int>[ExitProtocol.skew, ExitProtocol.conflict]) {
        final result = await runProofCheck(
          report: '{"passed":false,"exitCode":$red}',
          zfaExit: red,
        );

        expect(result.exitCode, 1, reason: 'zfa exit $red');
        expect(
          result.stderr,
          endsWith(
            'proof-check: FAIL — zfa proof check exit ${ExitProtocol.name(red)}\n',
          ),
          reason: 'zfa exit $red',
        );
      }
    });

    test('a red run without zfa stderr prints no blank line', () async {
      final result = await runProofCheck(
        report: '{"passed":false,"exitCode":1}',
        zfaExit: ExitProtocol.fail,
      );

      expect(result.exitCode, 1);
      expect(
        result.stderr,
        '${<String>['zfa proof check exit fail', 'proof-check: FAIL — zfa proof check exit fail'].join('\n')}\n',
      );
    });

    test('a green zfa with no report body prints only the verdict', () async {
      final result = await runProofCheck(report: '   ', zfaExit: 0);

      expect(result.exitCode, 0, reason: 'stderr=${result.stderr}');
      expect(result.stdout, '');
      expect(result.stderr, 'zfa proof check exit pass\n');
    });

    test(
      'a report is passed through unmodified, even when it is not JSON',
      () async {
        final result = await runProofCheck(
          report: 'not json at all',
          zfaExit: 0,
        );

        expect(result.exitCode, 0);
        expect(result.stdout, 'not json at all');
      },
    );

    test(
      'an unproven allowlist fails the command even on a green zfa',
      () async {
        // The command audits the directory it runs in; an allowlist entry that
        // proves nothing must fail the job while zfa itself stays green.
        final root = Directory.systemTemp.createTempSync('proof_cmd_root_');
        addTearDown(() => root.deleteSync(recursive: true));
        File(p.join(root.path, ProofAllowlist.allowlistPath))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(
            jsonEncode(<String, Object?>{
              'entries': <String, Object?>{
                'lib/a.dart': <String, Object?>{'reason': 'legacy debt'},
              },
            }),
          );
        final result = await runProofCheck(
          arguments: <String>[],
          cwd: root.path,
        );

        expect(result.exitCode, 1, reason: 'stderr=${result.stderr}');
        expect(result.stdout, contains('"passed":true'));
        expect(
          result.stderr,
          contains(
            'allowlist invalid: entry "lib/a.dart" is missing issue, expires',
          ),
        );
        expect(
          result.stderr,
          endsWith(
            'proof-check: FAIL — allowlist invalid: entry "lib/a.dart" '
            'is missing issue, expires\n',
          ),
        );
      },
    );
  });
}
