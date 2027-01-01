import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A real package tree on disk, driven through a recorded [ProcessStep], so
/// every behaviour is asserted without running build_runner or touching the
/// network.
void main() {
  late Directory pkg;
  late List<List<String>> calls;
  late List<String> cwds;
  late List<String> lines;
  late List<String> errors;
  late int stepExit;
  late String stepErr;

  setUp(() {
    pkg = Directory.systemTemp.createTempSync('zci_zorphy_');
    calls = <List<String>>[];
    cwds = <String>[];
    lines = <String>[];
    errors = <String>[];
    stepExit = 0;
    stepErr = '';
    File(p.join(pkg.path, 'pubspec.yaml'))
        .writeAsStringSync('name: demo\nversion: 1.0.0\n');
    File(p.join(pkg.path, 'build.yaml')).writeAsStringSync('targets: {}\n');
  });

  tearDown(() {
    if (pkg.existsSync()) pkg.deleteSync(recursive: true);
  });

  ZorphyCommand command() => ZorphyCommand(
    root: pkg.path,
    runProcess: (executable, arguments, directory) async {
      calls.add(<String>[executable, ...arguments]);
      cwds.add(directory);
      return ProcessResult(calls.length, stepExit, 'build output\n', stepErr);
    },
    emit: lines.add,
    emitError: errors.add,
  );

  group('regen', () {
    test('spawns dart run build_runner build with --delete-conflicting-'
        'outputs in the package directory and exits 0', () async {
      expect(await command().run(<String>['regen']), 0);
      expect(calls, <List<String>>[
        <String>[
          'dart',
          'run',
          'build_runner',
          'build',
          '--delete-conflicting-outputs',
        ],
      ]);
      expect(cwds, <String>[pkg.path]);
    });

    test('--no-delete-conflicting-outputs omits the flag', () async {
      expect(
        await command().run(<String>[
          'regen',
          '--no-delete-conflicting-outputs',
        ]),
        0,
      );
      expect(calls.single, <String>['dart', 'run', 'build_runner', 'build']);
    });

    test('--package-path selects another package directory', () async {
      final other = Directory.systemTemp.createTempSync('zci_zorphy_other_');
      addTearDown(() => other.deleteSync(recursive: true));
      File(p.join(other.path, 'pubspec.yaml'))
          .writeAsStringSync('name: other\n');
      File(p.join(other.path, 'build.yaml')).writeAsStringSync('targets: {}\n');

      expect(
        await command().run(<String>['regen', '--package-path', other.path]),
        0,
      );
      expect(cwds.single, other.path);
    });

    test('a failing build_runner exits 1 and quotes the output tail', () async {
      stepExit = 1;
      stepErr = 'Failed to build.\nSome builder error\n';

      expect(await command().run(<String>['regen']), 1);
      expect(errors.join('\n'), contains('Some builder error'));
    });

    test(
      'a failing build_runner quotes only the last ten output lines',
      () async {
        stepExit = 1;
        // stdout 'build output' + 15 stderr lines = 16 output lines; the
        // command quotes the last ten (err-06 .. err-15) and drops the rest.
        stepErr = List.generate(
          15,
          (i) => 'err-${(i + 1).toString().padLeft(2, '0')}',
        ).join('\n');

        expect(await command().run(<String>['regen']), 1);
        final quoted = errors.join('\n');
        expect(quoted, contains('err-15'));
        expect(quoted, contains('err-06'));
        expect(quoted, isNot(contains('err-01')));
        expect(quoted, isNot(contains('err-05')));
        expect(quoted, isNot(contains('build output')));
      },
    );

    test('--dry-run prints the command and spawns nothing', () async {
      expect(await command().run(<String>['regen', '--dry-run']), 0);
      expect(calls, isEmpty);
      expect(lines.join('\n'), contains('dart run build_runner build'));
      expect(lines.join('\n'), contains(pkg.path));
    });
  });

  group('preconditions', () {
    test('a directory without pubspec.yaml is a usage error', () async {
      File(p.join(pkg.path, 'pubspec.yaml')).deleteSync();

      expect(await command().run(<String>['regen']), 2);
      expect(errors.join('\n'), contains('pubspec.yaml'));
      expect(calls, isEmpty);
    });

    test('a package without build.yaml is a usage error', () async {
      File(p.join(pkg.path, 'build.yaml')).deleteSync();

      expect(await command().run(<String>['regen']), 2);
      expect(errors.join('\n'), contains('build.yaml'));
      expect(calls, isEmpty);
    });
  });

  group('usage', () {
    test('a missing or unknown action is a usage error', () async {
      expect(await command().run(<String>[]), 2);
      expect(await command().run(<String>['unknown']), 2);
      expect(calls, isEmpty);
    });

    test('an unknown flag is a usage error', () async {
      expect(await command().run(<String>['regen', '--bogus']), 2);
      expect(calls, isEmpty);
    });

    test('--help prints usage and exits 0', () async {
      expect(await command().run(<String>['regen', '--help']), 0);
      expect(lines.join('\n'), contains('zci zorphy regen'));
      expect(calls, isEmpty);

      lines.clear();
      expect(await command().run(<String>['--help']), 0);
      expect(lines.join('\n'), contains('zci zorphy regen'));
      expect(calls, isEmpty);
    });
  });
}
