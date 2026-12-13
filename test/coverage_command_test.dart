import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A real package tree on disk, measured through a recorded process step, so
/// every behaviour below is asserted without running a suite or touching the
/// network.
class Harness {
  Harness({this.suiteExit = 0, this.formatExit = 0});

  final int suiteExit;
  final int formatExit;

  final List<List<String>> calls = <List<String>>[];
  final List<String> report = <String>[];
  final List<String> emitted = <String>[];

  /// The bootstrap as it existed DURING the run — it is deleted afterwards, so
  /// a test that read it later would always see nothing.
  String? bootstrapPath;
  String? bootstrapText;

  /// The suite path the command passed to `dart test`: it must be relative to
  /// the package, because an absolute one makes the SDK write each suite's
  /// coverage beside the suite file — inside the checkout.
  String? testDirArg;

  /// What `format_coverage` was pointed at, by file name. The bootstrap's own
  /// record has to be in here: it is the one that carries the lib sources no
  /// test imports.
  List<String> foldedFiles = <String>[];

  String get reportText => report.join('\n');

  Map<String, Object?> get json {
    expect(emitted, hasLength(1), reason: 'one JSON document on stdout');
    return jsonDecode(emitted.single) as Map<String, Object?>;
  }

  List<String> get measuredPaths => <String>[
        for (final file in json['files'] as List<Object?>)
          (file as Map<String, Object?>)['path']! as String,
      ];

  Future<int> run(Directory root, List<String> arguments) => CoverageCommand(
        root: root.path,
        runProcess: (executable, argv, directory) async {
          calls.add(<String>[executable, ...argv, '@$directory']);
          if (argv.first == 'test') {
            final bootstrap = argv.last;
            bootstrapPath = bootstrap;
            testDirArg = argv[argv.length - 2];
            final file = File(bootstrap);
            bootstrapText = file.existsSync() ? file.readAsStringSync() : null;
            // The SDK writes a suite's coverage beside the suite file when that
            // path is absolute (the bootstrap always is), and into the
            // --coverage directory otherwise.
            File('$bootstrap.vm.json').writeAsStringSync('{}');
            final coverage = argv
                .firstWhere((argument) => argument.startsWith('--coverage='))
                .substring('--coverage='.length);
            File(p.join(coverage, 'test', 'a_test.dart.vm.json'))
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('{}');
            return ProcessResult(0, suiteExit, 'suite output\n', '');
          }
          if (argv.length > 1 && argv[1] == 'coverage:format_coverage') {
            final inDir = argv
                .firstWhere((argument) => argument.startsWith('--in='))
                .substring('--in='.length);
            foldedFiles = <String>[
              for (final entity in Directory(inDir).listSync(recursive: true))
                if (entity is File) p.basename(entity.path),
            ]..sort();
            final out = argv
                .firstWhere((argument) => argument.startsWith('--out='))
                .substring('--out='.length);
            File(out)
              ..parent.createSync(recursive: true)
              ..writeAsStringSync(lcov(root));
            return ProcessResult(1, formatExit, '', '');
          }
          return ProcessResult(2, 64, '', 'unexpected command');
        },
        report: report.add,
        emit: emitted.add,
        makeWorkdir: () => Directory.systemTemp.createTempSync('zci_cov_test_'),
      ).run(arguments);
}

/// The lcov a suite would produce for the fixture tree: two measured lib files,
/// one generated artifact, one file holding a generator-input archetype, the
/// test file itself, and a pub-cache dependency. Paths are absolute, as
/// `format_coverage` writes them.
String lcov(Directory root) {
  final at = root.resolveSymbolicLinksSync();
  final sep = Platform.pathSeparator;
  String path(String relative) => '$at$sep${relative.replaceAll('/', sep)}';
  return '''
SF:${path('lib/src/a.dart')}
DA:1,1
DA:2,1
DA:3,0
end_of_record
SF:${path('lib/src/b.dart')}
DA:1,1
DA:2,1
end_of_record
SF:${path('lib/src/a.g.dart')}
DA:1,0
end_of_record
SF:${path('lib/src/anchors.dart')}
DA:2,1
DA:6,0
DA:7,0
end_of_record
SF:${path('test/a_test.dart')}
DA:1,0
DA:2,0
end_of_record
SF:/home/someone/.pub-cache/hosted/pub.dev/yaml-3.1.4/lib/src/parser.dart
DA:1,1
DA:2,0
DA:3,0
end_of_record
''';
}

Directory fixturePackage() {
  final root = Directory.systemTemp.createTempSync('zci_cov_pkg_');
  void write(String relative, String content) {
    final file = File(p.join(root.path, relative));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  write('pubspec.yaml', '''
name: demo
version: 1.0.0
environment:
  sdk: ^3.5.0
''');
  write('lib/demo.dart', 'int answer() => 42;\n');
  write('lib/src/a.dart', 'int a() => 1;\n');
  write('lib/src/b.dart', 'int b() => 2;\n');
  write('lib/src/part.dart', 'part of demo;\n');
  write('lib/src/a.g.dart', 'int generated() => 3;\n');
  // Lines 1-3 are `Plain` (measured), line 5 opens `\$Anchor`, and its body on
  // lines 6-7 is what the default exemption leaves out.
  write('lib/src/anchors.dart', '''
class Plain {
  const Plain();
}

class \$Anchor {
  const \$Anchor();
  String describe() => 'never runs';
}
''');
  write('test/a_test.dart', '''
import 'package:demo/src/a.dart';
import 'package:test/test.dart';

void main() => test('a', () => expect(a(), 1));
''');
  return root;
}

/// Every file's content, keyed by relative path. A byte-identical tree is the
/// property: the bootstrap must never land in the checkout.
Map<String, String> snapshot(Directory root) {
  final files = <String, String>{};
  for (final entity in root.listSync(recursive: true)) {
    if (entity is! File) continue;
    files[p.relative(entity.path, from: root.path)] = entity.readAsStringSync();
  }
  return files;
}

void main() {
  late Directory root;
  late Harness harness;

  setUp(() {
    root = fixturePackage();
    harness = Harness();
  });
  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  group('the bootstrap', () {
    test('lives outside the checkout and leaves the tree byte-identical',
        () async {
      // `dart test --coverage` records only COMPILED files, so a lib source no
      // test imports is absent from the report and would pass vacuously. The
      // bootstrap closes that hole — and it must not edit the tree it measures.
      final before = snapshot(root);
      await harness.run(root, <String>['--min', '0']);
      final after = snapshot(root);

      expect(after, before, reason: 'the checkout must be byte-identical');
      expect(harness.bootstrapPath, isNotNull);
      expect(p.isWithin(root.path, harness.bootstrapPath!), isFalse,
          reason: 'the bootstrap must live in a temp dir, not the checkout');
      expect(File(harness.bootstrapPath!).existsSync(), isFalse,
          reason: 'and it must be gone afterwards');
    });

    test('imports every non-generated, non-part lib source', () async {
      await harness.run(root, <String>['--min', '0']);
      final bootstrap = harness.bootstrapText!;
      expect(bootstrap, contains("import 'package:demo/demo.dart';"));
      expect(bootstrap, contains("import 'package:demo/src/a.dart';"));
      expect(bootstrap, contains("import 'package:demo/src/anchors.dart';"));
      expect(bootstrap, isNot(contains('package:demo/src/part.dart')),
          reason: 'a part belongs to another library and cannot be imported');
      expect(bootstrap, isNot(contains('package:demo/src/a.g.dart')),
          reason: 'a generated artifact is not a hand-written source');
      expect(bootstrap, contains("import 'package:test/test.dart';"));
    });

    test('runs in the same invocation as the package\'s own suite', () async {
      await harness.run(root, <String>['--min', '0']);
      final test = harness.calls.first;
      expect(test.first, 'dart');
      expect(test[1], 'test');
      expect(test, contains('-j'));
      expect(test, contains('2'), reason: 'the shared-host default');
    });

    test('names the suite relative to the package, never absolutely', () async {
      // Measured against the real SDK: an absolute suite path makes
      // `dart test --coverage=DIR` write `<suite>.vm.json` BESIDE the suite, so
      // the checkout gained 21 untracked files and the report came out empty.
      await harness.run(root, <String>['--min', '0']);
      expect(harness.testDirArg, 'test');
      expect(p.isAbsolute(harness.testDirArg!), isFalse);
    });

    test('its coverage record is folded into the report directory', () async {
      // The bootstrap compiles the lib sources no test imports; its record is
      // the only place those files appear, so it must reach format_coverage.
      await harness.run(root, <String>['--min', '0']);
      expect(
        harness.foldedFiles,
        containsAll(<String>[
          '_zci_coverage_bootstrap_test.dart.vm.json',
          'a_test.dart.vm.json',
        ]),
      );
    });
  });

  group('the measurement', () {
    test('counts only the package\'s own lib/, not pub-cache or tests',
        () async {
      // The lcov carries ~200 pub-cache records and the suite itself; measuring
      // them would make the floor meaningless.
      expect(await harness.run(root, <String>['--json', '--min', '0']), 0);
      final document = harness.json;
      expect(document['lines'], 6,
          reason: 'a(3) + b(2) + anchors(3 minus 2 exempted)');
      expect(document['covered'], 5);
      expect(harness.measuredPaths,
          containsAll(<String>['lib/src/a.dart', 'lib/src/b.dart']));
      expect(harness.measuredPaths.any((path) => path.contains('pub-cache')),
          isFalse);
      expect(harness.measuredPaths.any((path) => path.startsWith('test/')),
          isFalse);
    });

    test('names the line numbers it counts as uncovered', () async {
      expect(await harness.run(root, <String>['--min', '100']), 1);
      expect(harness.reportText, contains('lib/src/a.dart: 2/3 covered'));
      expect(harness.reportText, contains('uncovered: 3'));
      expect(harness.reportText, contains('FAIL'));
    });

    test('a floor the tree meets passes', () async {
      expect(await harness.run(root, <String>['--min', '50']), 0);
      expect(harness.reportText, contains('pass'));
    });

    test('a percentage may be fractional', () async {
      // 5 of 6 lines is 83.33%: above a 83.3 floor, below 84.
      expect(await harness.run(root, <String>['--min', '83.3']), 0);
      expect(await harness.run(root, <String>['--min', '84']), 1);
    });
  });

  group('exemptions', () {
    test('a declaration body is left out and every line is named', () async {
      await harness.run(root, <String>['--json', '--min', '0']);
      expect(harness.reportText,
          contains('exempt: lib/src/anchors.dart:6 (\$Anchor)'));
      expect(harness.reportText,
          contains('exempt: lib/src/anchors.dart:7 (\$Anchor)'));
      expect(harness.measuredPaths, contains('lib/src/anchors.dart'));
      final anchors = (harness.json['files'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .firstWhere((file) => file['path'] == 'lib/src/anchors.dart');
      expect(anchors['lines'], 1, reason: 'the two archetype lines are gone');
      expect(anchors['uncovered'], isEmpty);
      expect((harness.json['exempted'] as Map<String, Object?>)['lines'], 2);
    });

    test('--no-exempt measures them and fails the floor', () async {
      expect(
          await harness.run(root, <String>['--min', '100', '--no-exempt']), 1);
      expect(harness.reportText, contains('lib/src/anchors.dart: 1/3 covered'));
    });

    test('a file glob leaves a whole path out', () async {
      // Without a.dart's uncovered line the tree is at 100%.
      expect(
        await harness.run(
          root,
          <String>['--min', '100', '--exempt-file', 'src/a.dart'],
        ),
        0,
      );
      expect(harness.reportText, contains('not measured by policy'));
      expect(harness.reportText, contains('lib/src/a.dart'));
    });
  });

  group('generated artifacts', () {
    test('are reported, never measured', () async {
      await harness.run(root, <String>['--json', '--min', '0']);
      expect(harness.json['generated'], <String>['lib/src/a.g.dart']);
      expect(harness.measuredPaths, isNot(contains('lib/src/a.g.dart')));
    });
  });

  group('a red suite', () {
    test('exits 3 and never becomes a verdict', () async {
      // Coverage of a red suite cannot be trusted: some lines did not run
      // because the suite stopped, not because they are untested.
      harness = Harness(suiteExit: 1);
      expect(await harness.run(root, <String>['--json']), 3);
      expect(harness.reportText, contains('the suite failed'));
      expect(harness.json['suiteRed'], isTrue);
      expect(harness.calls, hasLength(1),
          reason: 'a red suite stops before formatting a report');
    });
  });

  group('nothing to cover', () {
    test('a lib/ with no source is a VACUOUS pass, said out loud', () async {
      final empty = Directory.systemTemp.createTempSync('zci_cov_empty_');
      addTearDown(() => empty.deleteSync(recursive: true));
      File(p.join(empty.path, 'pubspec.yaml'))
          .writeAsStringSync('name: empty\nversion: 1.0.0\n');
      Directory(p.join(empty.path, 'lib')).createSync();
      Directory(p.join(empty.path, 'test')).createSync();

      expect(await harness.run(empty, <String>['--min', '100']), 0);
      expect(harness.reportText, contains('VACUOUS PASS'));
    });
  });

  group('the report', () {
    test('--lcov writes where it is told', () async {
      final out = p.join(root.path, 'build', 'lcov.info');
      await harness.run(root, <String>['--min', '0', '--lcov', out]);
      expect(harness.calls.last, contains('--out=$out'));
      expect(File(out).existsSync(), isTrue);
    });

    test('--json names the package, the totals and the floor', () async {
      await harness
          .run(root, <String>['--json', '--min', '100', '--no-exempt']);
      final document = harness.json;
      expect(document['package'], 'demo');
      expect(document['lines'], 8);
      expect(document['covered'], 5);
      expect(document['percent'], 62.5);
      expect(document['min'], 100);
      expect(document['passed'], isFalse);
      expect(document['suiteRed'], isFalse);
      expect((document['exempted'] as Map<String, Object?>)['lines'], 0);
    });
  });

  group('usage', () {
    test('an unknown flag is a usage error', () async {
      expect(await harness.run(root, <String>['--not-a-flag']), 2);
    });

    test('--min outside 0..100 is a usage error', () async {
      expect(await harness.run(root, <String>['--min', '200']), 2);
      expect(await harness.run(root, <String>['--min', 'lots']), 2);
    });

    test('a directory that is not a package is a usage error', () async {
      final plain = Directory.systemTemp.createTempSync('zci_cov_plain_');
      addTearDown(() => plain.deleteSync(recursive: true));
      expect(await harness.run(plain, <String>[]), 2);
      expect(harness.reportText, contains('pubspec.yaml'));
    });

    test('a package with no test/ directory is a usage error', () async {
      Directory(p.join(root.path, 'test')).deleteSync(recursive: true);
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('test/'));
    });

    test('a package with no lib/ directory is a usage error', () async {
      Directory(p.join(root.path, 'lib')).deleteSync(recursive: true);
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('lib/'));
    });

    test('a --test-dir outside the package is refused', () async {
      expect(
        await harness.run(root, <String>['--test-dir', '../elsewhere']),
        2,
      );
      expect(harness.reportText, contains('must live inside the package'));
    });

    test('a formatter that cannot run names the remedy', () async {
      harness = Harness(formatExit: 1);
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('coverage package'));
    });

    test('--help exits 0 and documents the exit codes', () async {
      expect(await harness.run(root, <String>['--help']), 0);
    });
  });
}
