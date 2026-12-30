// Regression tests for the api_summary primary-barrel export rule (issue #243).
//
// The rule must treat a brand-mapped identity alias in the primary barrel
// (`typedef ZfaWidget = Widget;`) as exporting its target, so a brand alias is
// not reported as an unexported leak when no non-alias declaration names the
// target. It must still flag a genuine leak: a package-owned public type in a
// public signature that the primary barrel neither exports directly nor via an
// identity alias.

import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/api_summary.dart';

/// Writes a fixture package to a temp dir and returns it. A sibling public
/// entry point re-exports `src/model.dart` by name so the target types are
/// public in the summary but exported by the primary barrel only (or not at
/// all) — matching the zuraffa_ui#243 mode (barrel-section finding).
Future<Directory> _writeFixture({
  required String name,
  required String primaryLib,
  required String modelLib,
}) async {
  final dir = await Directory.systemTemp.createTemp('api_summary_barrel_');
  await File('${dir.path}/pubspec.yaml').writeAsString('''
name: $name
description: primary-barrel regression fixture
publish_to: none
environment:
  sdk: ^3.14.0
''');
  await Directory('${dir.path}/lib/src').create(recursive: true);
  await File('${dir.path}/lib/$name.dart').writeAsString(primaryLib);
  await File('${dir.path}/lib/src/model.dart').writeAsString(modelLib);
  await File('${dir.path}/lib/zfa.dart')
      .writeAsString("export 'src/model.dart';\n");
  final pubGet = await Process.run('dart', [
    'pub',
    'get',
  ], workingDirectory: dir.path);
  if (pubGet.exitCode != 0) {
    await dir.delete(recursive: true);
    throw StateError('fixture pub get failed: ${pubGet.stderr}');
  }
  return dir;
}

/// The formatted API summary of [packagePath], written as its golden file.
Future<void> _writeGolden(String packagePath) async {
  final summary = await apiSummary(packagePath);
  await File('$packagePath/golden.txt')
      .writeAsString(ApiSummaryFormat.text.format(summary));
}

void main() {
  test('a brand-only identity alias in the primary barrel is not flagged '
      '(issue #243)', () async {
    final dir = await _writeFixture(
      name: 'brand_fixture',
      primaryLib: '''
import 'src/model.dart';

/// Brand alias: callers use `ZfaWidget`; the raw `Widget` is not exported
/// by name. No non-alias declaration names `Widget`.
typedef ZfaWidget = Widget;
''',
      modelLib: '''
class Widget {
  void paint() {}
}
''',
    );
    addTearDown(() => dir.delete(recursive: true));
    await _writeGolden(dir.path);

    // Before the fix this threw the "exposes package-owned types" error for
    // `Widget`; the primary barrel exports it via the `ZfaWidget` alias.
    await expectLater(
      expectApiSummaryClean(
        packagePath: dir.path,
        goldenFilePath: 'golden.txt',
      ),
      completes,
    );
  });

  test('a genuine unexported public type in a public signature is still '
      'flagged (no false negative)', () async {
    final dir = await _writeFixture(
      name: 'leak_fixture',
      primaryLib: '''
import 'src/model.dart';

/// Genuine leak: `Leaky` is in a public signature but the primary barrel
/// neither exports it nor aliases it.
Leaky makeLeaky() => Leaky();
''',
      modelLib: '''
class Leaky {
  int value = 0;
}
''',
    );
    addTearDown(() => dir.delete(recursive: true));
    await _writeGolden(dir.path);

    await expectLater(
      expectApiSummaryClean(
        packagePath: dir.path,
        goldenFilePath: 'golden.txt',
      ),
      throwsA(
        isA<ApiSummaryVerificationException>().having(
          (e) => e.message,
          'message',
          contains('Leaky'),
        ),
      ),
    );
  });

  test('a stale golden file fails verification with ApiSummaryVerificationException', () async {
    final dir = await _writeFixture(
      name: 'drift_fixture',
      primaryLib: '''
int answer() => 42;
''',
      modelLib: '',
    );
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/golden.txt').writeAsString('outdated golden\n');

    await expectLater(
      expectApiSummaryClean(
        packagePath: dir.path,
        goldenFilePath: 'golden.txt',
      ),
      throwsA(
        isA<ApiSummaryVerificationException>().having(
          (e) => e.message,
          'message',
          isNotEmpty,
        ),
      ),
    );
  });
}
