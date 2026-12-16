import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The publish contract: `PUBLISH.md` (the flow a publish task follows) and
/// `scripts/release.sh` (the flow it runs).
///
/// The pair is what a `Publish` pool task reads, so the failure this guards
/// against is drift: a documented environment the script refuses, or a script
/// whose entrypoint the document no longer names.
void main() {
  final root = Directory.current.path;
  final scriptPath = p.join(root, 'scripts', 'release.sh');

  String read(String path) => File(p.join(root, path)).readAsStringSync();

  ProcessResult release([List<String> arguments = const <String>[]]) =>
      Process.runSync('bash', <String>[scriptPath, ...arguments]);

  test('the publish contract exists', () {
    expect(File(p.join(root, 'PUBLISH.md')).existsSync(), isTrue);
    expect(File(scriptPath).existsSync(), isTrue);
  });

  test('release.sh is executable and parses', () {
    // 0x40 is the owner execute bit; a script published without it is a
    // "Permission denied" in every task that runs the documented flow.
    expect(File(scriptPath).statSync().mode & 0x40, isNot(0));
    final result = Process.runSync('bash', <String>['-n', scriptPath]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  });

  test('no environment is a usage error, never a run', () {
    final result = release();
    expect(result.exitCode, 2);
    expect(result.stderr, contains('usage'));
  });

  test('an unknown environment is refused and named', () {
    final result = release(<String>['qa']);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('qa'));
  });

  test('PUBLISH.md documents every environment the script accepts', () {
    final script = read('scripts/release.sh');
    final publish = read('PUBLISH.md');
    for (final environment in <String>[
      'development',
      'staging',
      'production',
    ]) {
      expect(script, contains(environment));
      expect(
        publish,
        contains(environment),
        reason: '$environment is accepted by release.sh but undocumented',
      );
    }
  });

  test('PUBLISH.md names the entrypoint and the registry', () {
    final publish = read('PUBLISH.md');
    expect(publish, contains('scripts/release.sh'));
    // pubspec.yaml declares no publish_to, so pub.dev is the registry.
    expect(read('pubspec.yaml'), isNot(contains('publish_to:')));
    expect(publish, contains('pub.dev'));
  });
}
