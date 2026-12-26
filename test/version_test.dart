import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/src/version.dart'
    show
        engineFloorError,
        engineVersion,
        engineVersionLine,
        packageName,
        packageVersion,
        runVersionCommand;

/// The engine's self-version, the floor it enforces and the run header.
///
/// The version is asserted against `pubspec.yaml`, never a literal: a release
/// bumps both, and a stale constant is a red test instead of a silent lie.
Future<ProcessResult> cli(
  List<String> arguments, {
  Map<String, String>? environment,
}) => Process.run(Platform.resolvedExecutable, <String>[
  'run',
  'bin/local_ci.dart',
  ...arguments,
], environment: environment);

/// The version `pubspec.yaml` declares.
String pubspecVersion() {
  final pubspec = File('pubspec.yaml').readAsStringSync();
  final match = RegExp(
    r'^version:\s*(\S+)\s*$',
    multiLine: true,
  ).firstMatch(pubspec);
  return match!.group(1)!;
}

String hostRunner() => Platform.isMacOS
    ? 'macos-latest'
    : Platform.isWindows
    ? 'windows-latest'
    : 'ubuntu-latest';

/// A throwaway git repo carrying one committed workflow.
Directory gitRepo() {
  final repo = Directory.systemTemp.createTempSync('zuraffa_ci_version_');
  void git(List<String> arguments) {
    final result = Process.runSync('git', <String>[
      '-C',
      repo.path,
      ...arguments,
    ]);
    if (result.exitCode != 0) {
      throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
    }
  }

  git(<String>['init', '-q']);
  git(<String>['config', 'user.email', 'agent@example.com']);
  git(<String>['config', 'user.name', 'agent']);
  final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
    ..createSync(recursive: true);
  File(p.join(workflows.path, 'pr.yaml')).writeAsStringSync('''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: echo hello
''');
  File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('one\n');
  git(<String>['add', '-A']);
  git(<String>['commit', '-qm', 'base']);
  return repo;
}

void main() {
  final version = pubspecVersion();

  group('zci version', () {
    test('prints the version pubspec.yaml declares', () async {
      final result = await cli(<String>['version']);
      expect(result.exitCode, 0);
      expect(result.stdout, '$version\n');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('--help is served', () async {
      final result = await cli(<String>['version', '--help']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('--satisfies'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('--satisfies exits 0 for a constraint the engine meets', () async {
      for (final constraint in <String>[
        '^1.0.0',
        '>=1.0.0 <2.0.0',
        version,
        'any',
      ]) {
        final result = await cli(<String>[
          'version',
          '--satisfies',
          constraint,
        ]);
        expect(result.exitCode, 0, reason: '$constraint: ${result.stderr}');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('--satisfies exits 1, naming both, for one it does not', () async {
      final result = await cli(<String>['version', '--satisfies', '^2.0.0']);
      expect(result.exitCode, 1);
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('zci $version'));
      expect(result.stderr, contains('^2.0.0'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('--satisfies with an unparsable constraint exits 2', () async {
      final result = await cli(<String>[
        'version',
        '--satisfies',
        'not-a-constraint',
      ]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('not-a-constraint'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('an unknown flag exits 2', () async {
      expect((await cli(<String>['version', '--nope'])).exitCode, 2);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('ZCI_MIN_VERSION', () {
    test('a floor above the engine refuses, with the remedy', () async {
      final result = await cli(
        <String>['--list'],
        environment: <String, String>{'ZCI_MIN_VERSION': '99.0.0'},
      );
      expect(result.exitCode, 2);
      expect(result.stderr, contains('ZCI_MIN_VERSION'));
      expect(result.stderr, contains('99.0.0'));
      expect(result.stderr, contains('dart pub global activate zuraffa_ci'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('a floor the engine meets lets the run proceed', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(
        <String>['--repo', repo.path, '--list'],
        environment: <String, String>{'ZCI_MIN_VERSION': version},
      );
      expect(result.exitCode, 0);
      expect(result.stdout, contains('pr.yaml'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('an unparsable floor is a configuration error', () async {
      final result = await cli(
        <String>['--list'],
        environment: <String, String>{'ZCI_MIN_VERSION': 'not-a-version'},
      );
      expect(result.exitCode, 2);
      expect(result.stderr, contains('ZCI_MIN_VERSION'));
      expect(result.stderr, contains('not-a-version'));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('--help is still served under an unmet floor', () async {
      final result = await cli(
        <String>['--help'],
        environment: <String, String>{'ZCI_MIN_VERSION': '99.0.0'},
      );
      expect(result.exitCode, 0);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('`version` still answers under an unmet floor', () async {
      final result = await cli(
        <String>['version'],
        environment: <String, String>{'ZCI_MIN_VERSION': '99.0.0'},
      );
      expect(result.exitCode, 0);
      expect(result.stdout, '$version\n');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('engineFloorError', () {
    test('no floor, an empty floor and a met floor are all null', () {
      expect(engineFloorError(<String, String>{}), isNull);
      expect(engineFloorError(<String, String>{'ZCI_MIN_VERSION': ''}), isNull);
      expect(
        engineFloorError(<String, String>{'ZCI_MIN_VERSION': ' $version '}),
        isNull,
        reason: 'surrounding whitespace is not a version difference',
      );
      expect(
        engineFloorError(<String, String>{'ZCI_MIN_VERSION': '0.0.1'}),
        isNull,
      );
    });

    test('a higher floor names both versions and the remedy', () {
      expect(
        engineFloorError(<String, String>{'ZCI_MIN_VERSION': '99.0.0'}),
        'local_ci: zci $engineVersion is older than the '
        'ZCI_MIN_VERSION=99.0.0 the workflow requires\n'
        'local_ci: run: dart pub global activate zuraffa_ci ^99.0.0',
      );
    });

    test('an unparsable floor is named', () {
      expect(
        engineFloorError(<String, String>{'ZCI_MIN_VERSION': 'v1'}),
        contains('v1'),
      );
    });
  });

  group('runVersionCommand in process', () {
    test('prints the version and nothing else', () {
      final out = <String>[];
      expect(runVersionCommand(<String>[], emit: out.add), 0);
      expect(out, <String>[engineVersion]);
    });

    test('--help is pinned', () {
      final out = <String>[];
      expect(runVersionCommand(<String>['--help'], emit: out.add), 0);
      expect(out.single, r'''Usage: zci version [--satisfies <constraint>]

Prints the engine version -- just the number, for a script to read -- or with
--satisfies answers whether it satisfies a pub constraint such as ^1.0.0:
exit 0 satisfied, exit 1 not, exit 2 a bad constraint.

    --satisfies    Exit 0 when this engine satisfies the constraint, 1 when not.
-h, --help         Show this help.''');
    });

    test('a satisfied pin is silent', () {
      final out = <String>[];
      final err = <String>[];
      expect(
        runVersionCommand(
          <String>['--satisfies', '^1.0.0'],
          emit: out.add,
          emitError: err.add,
        ),
        0,
      );
      expect(out, isEmpty);
      expect(err, isEmpty);
    });

    test('an unsatisfied pin names both', () {
      final err = <String>[];
      expect(
        runVersionCommand(
          <String>['--satisfies', '^2.0.0'],
          emit: (_) {},
          emitError: err.add,
        ),
        1,
      );
      expect(err.single, 'zci $engineVersion does not satisfy ^2.0.0');
    });
  });

  group('the run header', () {
    test('the human report opens with the engine line', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>['--repo', repo.path]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        (result.stdout as String).split('\n').first,
        'zci $version',
        reason: 'the version heads the run, the total ends it',
      );
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('--json carries the engine version', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--json',
      ]);
      expect(result.exitCode, 0);
      final decoded =
          jsonDecode(result.stdout as String) as Map<String, Object?>;
      expect(decoded['engine'], version);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('the named engine (zuraffa_ci#54)', () {
    final pubspec =
        loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;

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
          final result = await cli(arguments);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect(
            result.stdout,
            '$packageVersion\n',
            reason: 'zci ${arguments.join(' ')}',
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });
}
