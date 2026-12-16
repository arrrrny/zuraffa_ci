import 'dart:io';

import 'package:test/test.dart';

/// Runs `scripts/release.sh` for real and returns its process result.
///
/// The script is the publish contract the fleet PUBLISH task invokes verbatim,
/// so the assertions read what it actually printed, not an in-process copy.
Future<ProcessResult> release(List<String> arguments) => Process.run(
  'bash',
  <String>['scripts/release.sh', ...arguments],
  workingDirectory: Directory.current.path,
);

void main() {
  group('scripts/release.sh', () {
    test('--help prints the usage and exits 0', () async {
      final result = await release(<String>['--help']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('usage: release.sh'));
      expect(result.stdout, contains('development | staging | production'));
    });

    test('a missing environment is a usage error (exit 2)', () async {
      final result = await release(<String>[]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('missing <environment>'));
    });

    test('an unknown environment is a usage error (exit 2)', () async {
      final result = await release(<String>['staging-ish']);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('unknown environment'));
    });

    test('staging --dry-run prints the plan and changes nothing', () async {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = File('lib/src/version.dart').readAsStringSync();
      final result = await release(<String>['staging', '--dry-run']);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final out = '${result.stdout}';
      expect(out, contains('dart pub get --enforce-lockfile'));
      expect(out, contains('scripts/local_ci.sh --job analyze --job test'));
      expect(out, contains('dart pub publish --dry-run'));
      expect(out, isNot(contains('dart pub publish --force')));
      // A dry run is a plan: no file is rewritten.
      expect(File('pubspec.yaml').readAsStringSync(), pubspec);
      expect(File('lib/src/version.dart').readAsStringSync(), version);
    });

    test(
      'production --dry-run plans the live publish, tag and verify',
      () async {
        final result = await release(<String>['production', '--dry-run']);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final out = '${result.stdout}';
        expect(out, contains('dart pub publish --force'));
        expect(out, contains('tag -a v'));
        expect(out, contains('push origin v'));
        expect(out, contains('publish-check'));
        expect(out, contains('wait for zuraffa_ci'));
      },
    );

    test('--version in dry-run announces the bump without rewriting', () async {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = File('lib/src/version.dart').readAsStringSync();
      final result = await release(<String>[
        'staging',
        '--dry-run',
        '--version',
        '9.9.9',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('version bump'));
      expect(File('pubspec.yaml').readAsStringSync(), pubspec);
      expect(File('lib/src/version.dart').readAsStringSync(), version);
    });

    test('a malformed --version is a usage error (exit 2)', () async {
      final result = await release(<String>[
        'staging',
        '--dry-run',
        '--version',
        'not a version',
      ]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('invalid --version'));
    });
  });
}
