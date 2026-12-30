@TestOn('vm')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Non-mocked smoke: the real `zci api-golden write` and `check` against a
/// scratch package, driving the real `dart run zuraffa_ci:api_summary`
/// subprocess. The mocked suite cannot catch a wrong executable name or a
/// broken invocation, so this runs the actual command chain end to end.
void main() {
  late Directory repoRoot;

  setUpAll(() {
    // `dart test` runs with the package root as the working directory.
    repoRoot = Directory.current;
  });

  // Subprocess-heavy: `dart run` compiles and runs the vendored analyzer on
  // the scratch package. Under full-suite load (-j 2, shared host) that
  // exceeds the 120s suite default (dart_test.yaml) and the test spuriously
  // failed with TimeoutException while passing in isolation (issue #399).
  // A generous ceiling lets the real end-to-end work finish under load; the
  // assertions below are unchanged.
  test(
    'zci api-golden write then check succeed on a scratch package',
    () async {
      final scratch = Directory.systemTemp.createTempSync(
        'zci_api_golden_e2e_',
      );
      addTearDown(() => scratch.deleteSync(recursive: true));

      final pkg = Directory(p.join(scratch.path, 'pkg'))..createSync();
      File(p.join(pkg.path, 'pubspec.yaml')).writeAsStringSync('''
name: scratch_pkg
environment:
  sdk: ^3.0.0
''');
      Directory(p.join(pkg.path, 'lib')).createSync();
      File(p.join(pkg.path, 'lib', 'scratch.dart')).writeAsStringSync('''
/// A scratch API for the smoke check.
int scratchAnswer(int input) => input * 2;
''');

      // The scratch package needs its own package_config for the analyzer.
      final pubGet = await Process.run('dart', [
        'pub',
        'get',
      ], workingDirectory: pkg.path);
      expect(
        pubGet.exitCode,
        0,
        reason:
            'dart pub get in the scratch package:\n'
            '${pubGet.stdout}\n${pubGet.stderr}',
      );

      Future<ProcessResult> runZci(String subcommand) => Process.run('dart', [
        'run',
        'bin/zci.dart',
        'api-golden',
        subcommand,
        '--package-path',
        pkg.path,
      ], workingDirectory: repoRoot.path);

      final write = await runZci('write');
      expect(
        write.exitCode,
        0,
        reason: 'zci api-golden write:\n${write.stdout}\n${write.stderr}',
      );
      expect(File(p.join(pkg.path, 'api.txt')).existsSync(), isTrue);

      final check = await runZci('check');
      expect(
        check.exitCode,
        0,
        reason: 'zci api-golden check:\n${check.stdout}\n${check.stderr}',
      );
    },
    // Drives the real analyzer via api_summary, so it is inherently slow:
    // ~28s alone but >120s (the dart_test.yaml global) under the coverage
    // suite on a loaded shared host. The cap is a hang-guard, not a loosened
    // assertion — write must still succeed and the written golden must still
    // pass check.
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
