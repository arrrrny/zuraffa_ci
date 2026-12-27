import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Runs `scripts/check_coverage.sh` with a stubbed `dart` on PATH and returns
/// the argument vector the engine was invoked with.
///
/// The script is the adapter the CI `test` job calls verbatim and the one the
/// issue's repro (`bash scripts/check_coverage.sh --floor-file
/// coverage-floor.txt`) runs bare, so the assertions read the argv the script
/// actually builds, not an in-process copy.
Future<String> coverageEngineArgs(List<String> arguments) async {
  final root = Directory.systemTemp.createTempSync('zuraffa_ci_cov_');
  addTearDown(() => root.deleteSync(recursive: true));
  final log = File(p.join(root.path, 'args.log'));

  // A `dart` stub on PATH that records every invocation instead of resolving
  // packages or running the suite; the script only cares that it is invoked
  // with the built argv.
  final bin = Directory(p.join(root.path, 'bin'))..createSync();
  final stub = File(p.join(bin.path, 'dart'));
  stub.writeAsStringSync(
    '#!/usr/bin/env bash\n'
    "printf '%s\\n' \"\$*\" >> '${log.path}'\n"
    'exit 0\n',
  );
  Process.runSync('chmod', <String>['+x', stub.path]);

  final result = await Process.run(
    'bash',
    <String>['scripts/check_coverage.sh', ...arguments],
    workingDirectory: Directory.current.path,
    environment: <String, String>{
      'PATH': '${bin.path}:${Platform.environment['PATH']}',
    },
  );
  expect(
    result.exitCode,
    0,
    reason:
        'check_coverage.sh exited ${result.exitCode}: '
        '${result.stderr}',
  );
  return log.readAsStringSync();
}

void main() {
  group('scripts/check_coverage.sh', () {
    test(
      'exempts api_summary by default when the caller passes no --exempt-file',
      () async {
        // The issue's repro runs the script bare; the vendored api_summary
        // (temporary, while dart-lang/tools#3009 awaits release) must not be
        // measured or bootstrapped, or the gate blows the 20m ceiling under
        // host load.
        final args = await coverageEngineArgs(<String>[
          '--floor-file',
          'coverage-floor.txt',
        ]);
        expect(
          args,
          contains('--exempt-file api_summary/**'),
          reason:
              'the default coverage exemption must reach the engine; '
              'got: $args',
        );
      },
    );

    test('appends caller exemptions after the default', () async {
      final args = await coverageEngineArgs(<String>[
        '--floor-file',
        'coverage-floor.txt',
        '--exempt-file',
        'other/**',
      ]);
      expect(args, contains('--exempt-file api_summary/**'));
      expect(args, contains('--exempt-file other/**'));
    });
  });
}
