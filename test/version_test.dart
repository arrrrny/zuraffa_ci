import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The engine names the release it is (arrrrny/zuraffa_ci#54).
///
/// A verdict only means what the engine that produced it means: 1.0.0 provides
/// `$GITHUB_PATH` / `$GITHUB_ENV` to simulated steps and ships the `zci`
/// entrypoint, 0.3.0 provides neither, and a caller cannot tell the two apart
/// from a red gate. So the version is a constant the run reports, and it is
/// pinned to `pubspec.yaml` here rather than retyped in two places.
void main() {
  final pubspec = loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;

  test('packageVersion is the pubspec version', () {
    expect(
      packageVersion,
      pubspec['version'],
      reason:
          'a bump that forgets lib/src/version.dart would report the '
          'previous release in every run header',
    );
  });

  test('the version line names the package and the version', () {
    expect(packageName, 'zuraffa_ci');
    expect(engineVersionLine, 'zuraffa_ci $packageVersion');
  });

  test(
    '`zci version` and `--version` print the same line and exit 0',
    () async {
      for (final arguments in <List<String>>[
        <String>['version'],
        <String>['--version'],
      ]) {
        final result = await Process.run(Platform.resolvedExecutable, <String>[
          'run',
          'bin/zci.dart',
          ...arguments,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(
          result.stdout,
          'zuraffa_ci $packageVersion\n',
          reason: 'zci ${arguments.join(' ')}',
        );
      }
    },
  );
}
