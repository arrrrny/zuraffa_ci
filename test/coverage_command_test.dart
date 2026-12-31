import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/progress.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'help_texts.dart';

/// A real package tree on disk, measured through a recorded process step, so
/// every behaviour below is asserted without running a suite or touching the
/// network.
class Harness {
  Harness({
    this.suiteExit = 0,
    this.formatExit = 0,
    this.suiteOutput = 'suite output\n',
    this.formatOutput = '',
    this.writeLcov = true,
    this.lcovText,
    this.hostOs,
    this.offPlatformOs,
    this.clock,
    this.suiteLines,
    this.cacheDir,
    this.suiteThrows = false,
    this.suiteGate,
    this.heartbeatInterval,
    this.rawHitMaps,
    this.bootstrapRaw,
    this.afterRawWrite,
    this.flutterWritesCheckout = true,
    this.afterFlutterWrite,
  });

  final int suiteExit;
  final int formatExit;

  /// The OS this run is on, when a test pins it: a floor file is graded
  /// against the host's entry, so the host is an input, not the CI machine.
  final String? hostOs;

  /// The OS the job's workflow was written for, when the run is off-platform.
  final String? offPlatformOs;

  /// The clock the progress reporter reads; null uses the real stopwatch.
  final Duration Function()? clock;

  /// Lines the suite "streams" through the line sink, when a test wants the
  /// progress parser to see them.
  final List<String>? suiteLines;

  /// The reuse cache location; null uses the command's default.
  final Directory? cacheDir;

  /// When true the suite step throws instead of returning a result.
  final bool suiteThrows;

  /// Holds the suite open until completed, so a test can observe the run
  /// while it is still in flight.
  final Completer<void>? suiteGate;

  /// Drives the heartbeat; null keeps the command's 30 s default.
  final Duration? heartbeatInterval;

  /// The raw VM hit-map documents the suite writes under `--coverage`, by
  /// relative path. Null writes the default empty report per file; an empty
  /// map writes nothing at all (no coverage directory).
  final Map<String, String>? rawHitMaps;

  /// The bootstrap's own raw hit-map document. Null writes `{}`.
  final String? bootstrapRaw;

  /// Runs after the suite wrote its raw hit-map files, so a test can make one
  /// unreadable or inspect the directory as the formatter will see it.
  final void Function(String coverageDir)? afterRawWrite;

  /// Whether the Flutter fake writes only the legacy checkout report. False
  /// models an SDK that honours --coverage-path directly.
  final bool flutterWritesCheckout;

  /// Runs after the Flutter fake writes its report, before zci handles it.
  final void Function(String outputPath)? afterFlutterWrite;

  /// What the suite process printed: the red-suite report quotes its tail.
  final String suiteOutput;

  /// What the formatter printed: its failure path quotes the diagnostics.
  final String formatOutput;

  /// When false the formatter "succeeds" but leaves no report behind.
  final bool writeLcov;

  /// A report to write instead of [lcov]'s fixture: malformed text, a
  /// different path shape, a different record order.
  final String? lcovText;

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

  /// Every raw hit-map document `format_coverage` received, by relative path,
  /// captured at the moment the formatter ran.
  Map<String, String> formattedRaw = <String, String>{};

  /// Every script source named by [formattedRaw], across all formatter calls.
  List<String> formattedSources = <String>[];

  /// Package-spec files supplied to each formatter invocation, captured before
  /// the temporary workdir is removed.
  List<Map<String, Object?>> formattedPackageConfigs = <Map<String, Object?>>[];

  String get reportText => report.join('\n');

  Map<String, Object?> get json {
    expect(emitted, hasLength(1), reason: 'one JSON document on stdout');
    return jsonDecode(emitted.single) as Map<String, Object?>;
  }

  List<String> get measuredPaths => <String>[
    for (final file in json['files'] as List<Object?>)
      (file as Map<String, Object?>)['path']! as String,
  ];

  /// The `--coverage=` directory the suite was invoked with.
  String get coverageArg => calls
      .expand((call) => call)
      .firstWhere((argument) => argument.startsWith('--coverage='))
      .substring('--coverage='.length);

  Future<int> run(Directory root, List<String> arguments) {
    final cache =
        cacheDir ?? Directory.systemTemp.createTempSync('zci_cov_cache_');
    Future<ProcessResult> recorded(
      String executable,
      List<String> argv,
      String directory,
    ) async {
      calls.add(<String>[executable, ...argv, '@$directory']);
      if (argv.first == 'test') {
        if (suiteThrows) throw ProcessException(executable, argv);
        if (suiteGate != null) await suiteGate!.future;
        final bootstrap = argv.last;
        bootstrapPath = bootstrap;
        testDirArg = argv[argv.length - 2];
        final file = File(bootstrap);
        bootstrapText = file.existsSync() ? file.readAsStringSync() : null;
        if (executable == 'flutter') {
          final out = argv[argv.indexOf('--coverage-path') + 1];
          final output = flutterWritesCheckout
              ? p.join(root.path, 'coverage', 'lcov.info')
              : out;
          if (writeLcov) {
            File(output)
              ..parent.createSync(recursive: true)
              ..writeAsStringSync(lcovText ?? lcov(root));
          }
          afterFlutterWrite?.call(output);
          return ProcessResult(0, suiteExit, suiteOutput, '');
        }
        // The SDK writes a suite's coverage beside the suite file when that
        // path is absolute (the bootstrap always is), and into the
        // --coverage directory otherwise.
        File('$bootstrap.vm.json').writeAsStringSync(bootstrapRaw ?? '{}');
        final coverage = argv
            .firstWhere((argument) => argument.startsWith('--coverage='))
            .substring('--coverage='.length);
        if (rawHitMaps == null) {
          File(p.join(coverage, 'test', 'a_test.dart.vm.json'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('{}');
        } else {
          rawHitMaps!.forEach((relative, content) {
            File(p.join(coverage, relative))
              ..parent.createSync(recursive: true)
              ..writeAsStringSync(content);
          });
        }
        afterRawWrite?.call(coverage);
        return ProcessResult(0, suiteExit, suiteOutput, '');
      }
      if (argv.length > 1 && argv[1] == 'coverage:format_coverage') {
        for (final argument in argv.where(
          (argument) => argument.startsWith('--packages='),
        )) {
          final config = File(argument.substring('--packages='.length));
          formattedPackageConfigs.add(
            jsonDecode(config.readAsStringSync()) as Map<String, Object?>,
          );
        }
        final inDir = argv
            .firstWhere((argument) => argument.startsWith('--in='))
            .substring('--in='.length);
        final inDirectory = Directory(inDir);
        foldedFiles = <String>[
          for (final entity
              in inDirectory.existsSync()
                  ? inDirectory.listSync(recursive: true)
                  : const <FileSystemEntity>[])
            if (entity is File) p.basename(entity.path),
        ]..sort();
        formattedRaw = <String, String>{
          for (final entity
              in inDirectory.existsSync()
                  ? inDirectory.listSync(recursive: true)
                  : const <FileSystemEntity>[])
            if (entity is File)
              p.relative(entity.path, from: inDir): readRawFile(entity),
        };
        formattedSources.addAll(<String>[
          for (final content in formattedRaw.values) ...rawSources(content),
        ]);
        final out = argv
            .firstWhere((argument) => argument.startsWith('--out='))
            .substring('--out='.length);
        if (writeLcov) {
          File(out)
            ..parent.createSync(recursive: true)
            ..writeAsStringSync(lcovText ?? lcov(root));
        }
        return ProcessResult(1, formatExit, formatOutput, '');
      }
      return ProcessResult(2, 64, '', 'unexpected command');
    }

    return CoverageCommand(
      root: root.path,
      hostOs: hostOs,
      offPlatformOs: offPlatformOs,
      clock: clock,
      heartbeatInterval: heartbeatInterval ?? const Duration(seconds: 30),
      makeCacheDir: () => cache,
      runProcess: recorded,
      streamProcess: suiteLines == null
          ? null
          : (executable, argv, directory, {onLine}) {
              for (final line in suiteLines!) {
                onLine?.call(line);
              }
              return recorded(executable, argv, directory);
            },
      report: report.add,
      emit: emitted.add,
      makeWorkdir: () => Directory.systemTemp.createTempSync('zci_cov_test_'),
    ).run(arguments).whenComplete(() {
      if (cacheDir == null) cache.deleteSync(recursive: true);
    });
  }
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

Directory fixturePackage({bool flutter = false}) {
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
${flutter ? 'dependencies:\n  flutter:\n    sdk: flutter\n' : ''}''');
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
  write(
    '.dart_tool/package_config.json',
    jsonEncode(<String, Object?>{
      'configVersion': 2,
      'packages': <Object?>[
        <String, Object?>{
          'name': 'demo',
          'rootUri': '../',
          'packageUri': 'lib/',
          'languageVersion': '3.5',
        },
      ],
    }),
  );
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

/// A raw file's content, or the marker when the test made it unreadable.
String readRawFile(File file) {
  try {
    return file.readAsStringSync();
  } on FileSystemException {
    return '<unreadable>';
  }
}

/// The script sources a raw VM hit-map document names.
List<String> rawSources(String content) {
  final Object? decoded;
  try {
    decoded = jsonDecode(content);
  } on FormatException {
    return const <String>[];
  }
  if (decoded is! Map) return const <String>[];
  final entries = decoded['coverage'];
  if (entries is! List) return const <String>[];
  return <String>[
    for (final entry in entries)
      if (entry is Map && entry['source'] is String) entry['source'] as String,
  ];
}

/// A raw VM hit-map document in the VM service's shape.
String rawHitMap(List<Object?> entries) =>
    jsonEncode(<String, Object?>{'type': 'CodeCoverage', 'coverage': entries});

/// The `file:` URI source of a path in the fixture tree.
String fileSource(Directory root, String relative) =>
    Uri.file(p.join(root.path, relative)).toString();

/// More test lines than the 20-line tail keeps, so anything above them is
/// visible only when the report surfaces it by marker.
String passingStream([int count = 25]) => <String>[
  for (var i = 0; i < count; i++) '00:01 +$i: test/a_test.dart: passing $i',
].join('\n');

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
    test('lives outside the checkout and leaves the tree byte-identical', () async {
      // `dart test --coverage` records only COMPILED files, so a lib source no
      // test imports is absent from the report and would pass vacuously. The
      // bootstrap closes that hole — and it must not edit the tree it measures.
      final before = snapshot(root);
      await harness.run(root, <String>['--min', '0']);
      final after = snapshot(root);

      expect(after, before, reason: 'the checkout must be byte-identical');
      expect(harness.bootstrapPath, isNotNull);
      expect(
        p.isWithin(root.path, harness.bootstrapPath!),
        isFalse,
        reason: 'the bootstrap must live in a temp dir, not the checkout',
      );
      expect(
        File(harness.bootstrapPath!).existsSync(),
        isFalse,
        reason: 'and it must be gone afterwards',
      );
    });

    test('imports every non-generated, non-part lib source', () async {
      await harness.run(root, <String>['--min', '0']);
      final bootstrap = harness.bootstrapText!;
      expect(bootstrap, contains("import 'package:demo/demo.dart';"));
      expect(bootstrap, contains("import 'package:demo/src/a.dart';"));
      expect(bootstrap, contains("import 'package:demo/src/anchors.dart';"));
      expect(
        bootstrap,
        isNot(contains('package:demo/src/part.dart')),
        reason: 'a part belongs to another library and cannot be imported',
      );
      expect(
        bootstrap,
        isNot(contains('package:demo/src/a.g.dart')),
        reason: 'a generated artifact is not a hand-written source',
      );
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

    test('a web-only source is imported when no policy exempts it', () async {
      // The `*_web.dart` half of a conditional import holds dart:js_interop,
      // which the VM cannot compile. The bootstrap is what imports it, so the
      // exemption below has to reach the bootstrap, not just the report.
      File(p.join(root.path, 'lib/src/foo_web.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync("import 'dart:js_interop';\nint webOnly() => 1;\n");

      await harness.run(root, <String>['--min', '0']);

      expect(
        harness.bootstrapText,
        contains("import 'package:demo/src/foo_web.dart';"),
      );
    });

    test('--exempt-file keeps the source out of the import set', () async {
      // zuraffa_ci#157: an exempted web-only file must not be compiled by the
      // bootstrap, or an otherwise-green suite dies with exit 3.
      File(p.join(root.path, 'lib/src/foo_web.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync("import 'dart:js_interop';\nint webOnly() => 1;\n");

      await harness.run(root, <String>[
        '--min',
        '0',
        '--exempt-file',
        'src/**/*_web.dart',
      ]);

      expect(
        harness.bootstrapText,
        isNot(contains('package:demo/src/foo_web.dart')),
      );
      expect(
        harness.bootstrapText,
        contains("import 'package:demo/src/a.dart';"),
        reason: 'a source the policy does not exempt is still imported',
      );
    });

    test('--exempt-marker keeps the source out of the import set', () async {
      File(
        p.join(root.path, 'lib/src/b.dart'),
      ).writeAsStringSync('// GENERATED BY zuraffa_codegen\nint b() => 2;\n');

      await harness.run(root, <String>[
        '--min',
        '0',
        '--exempt-marker',
        '// GENERATED BY zuraffa_codegen',
      ]);

      expect(harness.bootstrapText, isNot(contains('package:demo/src/b.dart')));
      expect(
        harness.bootstrapText,
        contains("import 'package:demo/src/a.dart';"),
      );
    });

    test('--no-exempt imports an otherwise exempted source', () async {
      await harness.run(root, <String>[
        '--min',
        '0',
        '--exempt-file',
        'src/a.dart',
        '--no-exempt',
      ]);

      expect(
        harness.bootstrapText,
        contains("import 'package:demo/src/a.dart';"),
      );
    });

    test('the file glob matches the path under lib/', () async {
      // `src/a.dart` is the spelling the lcov records carry, so the policy
      // matches there too; a pattern anchored at the package path must not.
      await harness.run(root, <String>[
        '--min',
        '0',
        '--exempt-file',
        'lib/src/a.dart',
      ]);
      expect(
        harness.bootstrapText,
        contains("import 'package:demo/src/a.dart';"),
      );

      await harness.run(root, <String>[
        '--min',
        '0',
        '--exempt-file',
        'src/a.dart',
      ]);
      expect(
        harness.bootstrapText,
        isNot(contains("import 'package:demo/src/a.dart';")),
      );
    });
  });

  group('flutter packages', () {
    test('a Flutter package runs flutter test with a coverage path', () async {
      root.deleteSync(recursive: true);
      root = fixturePackage(flutter: true);

      expect(await harness.run(root, <String>['--json', '--min', '0']), 0);

      final call = harness.calls.single;
      expect(call.first, 'flutter');
      expect(call[1], 'test');
      expect(call, contains('--coverage'));
      expect(call, contains('--coverage-path'));
      // `flutter test` spells the flag `--concurrency`; the `-j` short form is
      // the `dart test` spelling (CI-10) and must not ride along a second time.
      final concurrency = call.indexOf('--concurrency');
      expect(concurrency, greaterThan(0), reason: 'the flag is present');
      expect(call[concurrency + 1], '2', reason: 'the shared-host cap');
      expect(call, isNot(contains('-j')));
      expect(
        harness.bootstrapText,
        contains("import 'package:flutter_test/flutter_test.dart';"),
      );
      expect(
        harness.calls.where(
          (call) => call.contains('coverage:format_coverage'),
        ),
        isEmpty,
        reason: 'flutter test writes lcov itself',
      );
      expect(harness.json['lines'], 6);
    });

    test('--sdk dart forces the dart runner on a Flutter package', () async {
      root.deleteSync(recursive: true);
      root = fixturePackage(flutter: true);

      expect(
        await harness.run(root, <String>['--sdk', 'dart', '--min', '0']),
        0,
      );
      expect(harness.calls.first.first, 'dart');
      expect(harness.calls.first, anyElement(startsWith('--coverage=')));
    });

    test('--sdk flutter forces flutter on a plain package', () async {
      expect(
        await harness.run(root, <String>['--sdk', 'flutter', '--min', '0']),
        0,
      );
      expect(harness.calls.single.first, 'flutter');
    });

    test('an unknown --sdk value is a usage error', () async {
      expect(await harness.run(root, <String>['--sdk', 'node']), 2);
      expect(harness.calls, isEmpty);
    });

    test('--sdk and --runner disagreeing is a usage error', () async {
      expect(
        await harness.run(root, <String>[
          '--sdk',
          'dart',
          '--runner',
          'flutter',
        ]),
        2,
      );
      expect(
        harness.calls,
        isEmpty,
        reason: 'a conflicting choice must stop before the suite runs',
      );
      expect(harness.report.join('\n'), contains('conflicts'));
    });

    test('--sdk and --runner agreeing run the one choice', () async {
      expect(
        await harness.run(root, <String>[
          '--sdk',
          'dart',
          '--runner',
          'dart',
          '--min',
          '0',
        ]),
        0,
      );
      expect(harness.calls.first.first, 'dart');
    });

    test('--runner applies when --sdk is left auto', () async {
      expect(
        await harness.run(root, <String>[
          '--sdk',
          'auto',
          '--runner',
          'dart',
          '--min',
          '0',
        ]),
        0,
      );
      expect(harness.calls.first.first, 'dart');
    });
  });

  group('the measurement', () {
    test(
      'a root reached through a symlink still matches its lcov paths',
      () async {
        // format_coverage writes resolved absolute paths; a package reached
        // through a symlink must still be measured, never silently empty.
        final linkDir = Directory.systemTemp.createTempSync('zci_link_');
        final link = Link(p.join(linkDir.path, 'pkg'))..createSync(root.path);
        addTearDown(() {
          if (link.existsSync()) link.deleteSync();
          linkDir.deleteSync(recursive: true);
        });

        expect(
          await harness.run(Directory(link.path), <String>[
            '--json',
            '--min',
            '0',
          ]),
          0,
        );
        expect(harness.measuredPaths, contains('lib/src/a.dart'));
      },
    );

    test('an lcov spelled through a symlinked root is reconciled', () async {
      // format_coverage can spell the tree through the path the caller gave
      // (`/var` vs `/private/var` on macOS, a linked checkout anywhere):
      // reconcile maps that spelling onto the resolved root, and the record
      // must survive it.
      final linkDir = Directory.systemTemp.createTempSync('zci_link2_');
      final link = Link(p.join(linkDir.path, 'pkg'))..createSync(root.path);
      addTearDown(() {
        if (link.existsSync()) link.deleteSync();
        linkDir.deleteSync(recursive: true);
      });
      final throughLink = Harness(
        lcovText: <String>[
          'SF:${p.join(link.path, 'lib', 'src', 'a.dart')}',
          'DA:1,1',
          'DA:2,1',
          'DA:3,0',
          'end_of_record',
        ].join('\n'),
      );

      expect(
        await throughLink.run(Directory(link.path), <String>[
          '--json',
          '--min',
          '0',
        ]),
        0,
      );
      expect(throughLink.measuredPaths, contains('lib/src/a.dart'));
    });

    test('a root reached through a symlink reconciles lcov paths spelled '
        'through the link', () async {
      // The lcov may spell the tree through the path as given while the
      // filesystem resolves it (`/var` -> `/private/var` on macOS): the given
      // spelling must reconcile to the resolved root, or the record is
      // silently dropped.
      final linkDir = Directory.systemTemp.createTempSync('zci_link_given_');
      final link = Link(p.join(linkDir.path, 'pkg'))..createSync(root.path);
      addTearDown(() {
        if (link.existsSync()) link.deleteSync();
        linkDir.deleteSync(recursive: true);
      });
      final given = link.path.replaceAll(Platform.pathSeparator, '/');
      final harness = Harness(
        lcovText: 'SF:$given/lib/src/a.dart\nDA:1,1\nDA:2,1\nend_of_record\n',
      );

      expect(
        await harness.run(Directory(link.path), <String>[
          '--json',
          '--min',
          '0',
        ]),
        0,
      );
      expect(harness.measuredPaths, contains('lib/src/a.dart'));
    });

    test('counts only the package\'s own lib/, not pub-cache or tests', () async {
      // The lcov carries ~200 pub-cache records and the suite itself; measuring
      // them would make the floor meaningless.
      expect(await harness.run(root, <String>['--json', '--min', '0']), 0);
      final document = harness.json;
      expect(
        document['lines'],
        6,
        reason: 'a(3) + b(2) + anchors(3 minus 2 exempted)',
      );
      expect(document['covered'], 5);
      expect(
        harness.measuredPaths,
        containsAll(<String>['lib/src/a.dart', 'lib/src/b.dart']),
      );
      expect(
        harness.measuredPaths.any((path) => path.contains('pub-cache')),
        isFalse,
      );
      expect(
        harness.measuredPaths.any((path) => path.startsWith('test/')),
        isFalse,
      );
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
      expect(
        harness.reportText,
        contains('exempt: lib/src/anchors.dart:6 (\$Anchor)'),
      );
      expect(
        harness.reportText,
        contains('exempt: lib/src/anchors.dart:7 (\$Anchor)'),
      );
      expect(
        harness.reportText,
        contains(
          '2 exempted line(s) left out by policy — every one is '
          'named above',
        ),
      );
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
        await harness.run(root, <String>['--min', '100', '--no-exempt']),
        1,
      );
      expect(harness.reportText, contains('lib/src/anchors.dart: 1/3 covered'));
    });

    test('a file glob leaves a whole path out', () async {
      // Without a.dart's uncovered line the tree is at 100%.
      expect(
        await harness.run(root, <String>[
          '--min',
          '100',
          '--exempt-file',
          'src/a.dart',
        ]),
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
      expect(
        harness.reportText,
        contains('1 generated file(s) not measured (.g.dart, .zorphy.dart)'),
      );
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
      expect(
        harness.calls,
        hasLength(1),
        reason: 'a red suite stops before formatting a report',
      );
    });

    test('names the failing tests a 20-line tail would drop', () async {
      // The GitHub reporter names each failure in a group ABOVE the passing
      // stream and the final counters: keeping only the last 20 lines keeps
      // the count and loses every name.
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '::group::Failed tests',
          '  test/a_test.dart: the first failing test',
          '  test/a_test.dart: the second failing test',
          '::endgroup::',
          passingStream(),
          '::error::25 tests passed, 2 failed.',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('coverage: failing tests:'));
      expect(harness.reportText, contains('the first failing test'));
      expect(harness.reportText, contains('the second failing test'));
    });

    test('names a failed test from its GitHub group title', () async {
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '::group::❌ test/a_test.dart: the failing test (failed)',
          '  Expected: <1>',
          '  Actual: <2>',
          '::endgroup::',
          passingStream(),
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.reportText,
        contains('test/a_test.dart: the failing test'),
      );
      expect(
        harness.reportText,
        isNot(contains('(failed)')),
        reason: 'the reporter suffix is not part of the test name',
      );
    });

    test('names the tests in the expanded reporter summary', () async {
      // The expanded reporter ends with a `Failing tests:` block followed by
      // one blank line; the block sits above the tail like everything else.
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '00:01 +1 -1: Some tests failed.',
          '',
          'Failing tests:',
          '  test/a_test.dart: the first failing test',
          '  test/a_test.dart: the second failing test',
          '',
          passingStream(),
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('the first failing test'));
      expect(harness.reportText, contains('the second failing test'));
    });

    test('names a failing test from its [E] progress line', () async {
      // The compact and expanded reporters suffix each failure with a
      // (colorized) [E]; the name precedes it on the same line.
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '00:01 +1 -1: test/a_test.dart: the failing test '
              '\x1b[1m\x1b[31m[E]\x1b[0m',
          '  Expected: <1>',
          '  Actual: <2>',
          passingStream(),
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.report,
        contains('  test/a_test.dart: the failing test'),
        reason: 'the progress prefix, the [E] marker and its color are gone',
      );
    });

    test('names a failing test from its -N: line', () async {
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '-1: test/a_test.dart: the failing test',
          passingStream(),
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.reportText,
        contains('test/a_test.dart: the failing test'),
      );
    });

    test('keeps the error lines of an [E] block, not just its name', () async {
      // The header is one line; the assertion and the API frame under it are
      // what triages the red, and they match no marker of their own
      // (zuraffa_ci#132).
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '00:01 +1 -1: test/a_test.dart: the failing test [E]',
          '  Expected: <1>',
          '  Actual: <2>',
          '  package:test_api  src/expect.dart 12:3',
          '00:02 +2 -2: test/b_test.dart: the second failing test [E]',
          '  Expected: <3>',
          passingStream(),
          '::error::25 tests passed, 1 failed.',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('the failing test'));
      expect(harness.reportText, contains('Expected: <1>'));
      expect(harness.reportText, contains('Actual: <2>'));
      expect(harness.reportText, contains('package:test_api'));
      expect(harness.reportText, contains('the second failing test'));
      expect(harness.reportText, contains('Expected: <3>'));
    });

    test('keeps a GitHub failure group whole', () async {
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '::group::❌ test/a_test.dart: the failing test (failed)',
          '  Expected: <1>',
          '  Actual: <2>',
          '00:01 +5 -1: a nested progress record',
          '::endgroup::',
          passingStream(),
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('Expected: <1>'));
      expect(harness.reportText, contains('Actual: <2>'));
      expect(
        harness.reportText,
        contains('00:01 +5 -1: a nested progress record'),
        reason: 'only ::endgroup:: ends a GitHub failure group',
      );
      expect(
        harness.reportText,
        isNot(contains('00:01 +1: test/a_test.dart: passing 1')),
        reason: 'the group end stops the block',
      );
    });

    test('a group does not leak its shape into the next [E] block', () async {
      // A `❌` group's block ends at its `::endgroup::`; the `[E]` block after
      // it is not a group block and must still end at the next progress
      // record, or the rest of the stream is swallowed into the diagnostics.
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '::group::❌ test/a_test.dart: the grouped failure (failed)',
          '  Expected: <1>',
          '::endgroup::',
          '00:05 +0 -1: test/b_test.dart: b [E]',
          '  Expected: <2>',
          '00:06 +1: test/c_test.dart: passing after b',
          '  not part of the b block',
          passingStream(),
          '::error::25 tests passed, 1 failed.',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('Expected: <1>'));
      expect(harness.reportText, contains('Expected: <2>'));
      expect(
        harness.reportText,
        isNot(contains('not part of the b block')),
        reason: 'the [E] block ends where the next progress record starts',
      );
    });

    test('a passing progress line ends the [E] block', () async {
      harness = Harness(
        suiteExit: 1,
        suiteOutput: <String>[
          '00:01 +1 -1: test/a_test.dart: the failing test [E]',
          '  Expected: <1>',
          '00:02 +2 -2: test/b_test.dart: another failing test [E]',
          '  Expected: <2>',
          '00:03 +3: test/b_test.dart: next passing',
          '  not part of the failure block',
          passingStream(),
          '::error::25 tests passed, 1 failed.',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('Expected: <1>'));
      expect(harness.reportText, contains('Expected: <2>'));
      expect(
        harness.reportText,
        isNot(contains('not part of the failure block')),
        reason: 'the block ends where the next progress record starts',
      );
    });

    test('a red suite that names nothing gets no empty heading', () async {
      harness = Harness(suiteExit: 1, suiteOutput: passingStream());
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, isNot(contains('coverage: failing tests:')));
    });

    test('names the failing tests the tail drops (GitHub reporter)', () async {
      // The GitHub reporter prints the failure block ABOVE the skipped group
      // and the count line, so the last-20 window keeps the counters and
      // loses every name (issue #67).
      final output = <String>[
        for (var i = 1; i <= 10; i++) '00:0$i +$i: loading test/file_$i.dart',
        '::group::Failed tests',
        '  test/a_test.dart: the first broken thing',
        '',
        '  test/b_test.dart: the second broken thing',
        '::endgroup::',
        '::group::⏭️ Skipped tests',
        for (var i = 1; i <= 22; i++) '  test/skip_$i.dart: (skipped)',
        '::endgroup::',
        '::error::267 tests passed, 2 failed, 1 skipped.',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      // --min 0 does not soften a red suite: the verdict is 3, not a pass.
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.reportText, contains('coverage: failing tests:'));
      expect(harness.reportText, contains('the first broken thing'));
      expect(harness.reportText, contains('the second broken thing'));
      expect(
        harness.reportText,
        contains('::error::267 tests passed, 2 failed, 1 skipped.'),
        reason: 'the tail still prints below the named block',
      );
      expect(
        harness.report.where((line) => line.trim().isEmpty),
        isEmpty,
        reason: 'the blank line inside the group is not a name',
      );
    });

    test('names the failing tests after Failing tests:', () async {
      // The expanded reporter closes with a `Failing tests:` list; the list
      // ends at the next blank line.
      final output = <String>[
        for (var i = 1; i <= 25; i++) '00:0$i +$i: running test/file_$i.dart',
        'Failing tests:',
        '  test/c_test.dart: the expanded reporter names it',
        '',
        for (var i = 1; i <= 25; i++) '00:0$i +$i: cleanup line $i',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>[]), 3);
      expect(harness.reportText, contains('the expanded reporter names it'));
      expect(
        harness.reportText,
        isNot(contains('  00:01 +1: cleanup line 1')),
        reason: 'the list stops at the blank line',
      );
    });

    test('names [E] and -N: lines the tail drops', () async {
      final output = <String>[
        for (var i = 1; i <= 10; i++) '00:0$i +$i: running test/file_$i.dart',
        '00:10 +10 -1: test/d_test.dart: the [E] fallback names it [E]',
        '00:10 +10 -1: test/d_test.dart: the [E] fallback names it [E]',
        '  -1: test/e_test.dart: the dash fallback names it',
        for (var i = 1; i <= 25; i++) '00:1$i +$i: more output $i',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>[]), 3);
      expect(harness.reportText, contains('the [E] fallback names it'));
      expect(harness.reportText, contains('the dash fallback names it'));
      expect(
        harness.report
            .where((line) => line.contains('the [E] fallback names it'))
            .length,
        1,
        reason: 'a repeated line is named once',
      );
    });

    test(
      'an exception line the tail drops is reported, never a crash',
      () async {
        // The marker and its message sit ABOVE the stack frames: the tail keeps
        // the frames, so only the marker extraction can surface the reason.
        final output = <String>[
          for (var i = 1; i <= 25; i++) '00:0$i +$i: running test/file_$i.dart',
          'Unhandled exception:',
          'FormatException: the crash reason',
          for (var i = 0; i < 25; i++)
            '#$i      frame$i (dart:io/file_impl.dart:$i:$i)',
        ].join('\n');
        harness = Harness(suiteExit: 1, suiteOutput: output);
        expect(await harness.run(root, <String>[]), 3);
        expect(harness.report, contains('  Unhandled exception:'));
        expect(harness.report, contains('  FormatException: the crash reason'));
      },
    );

    test(
      'a line in both windows prints once, the counters still print',
      () async {
        // The named block can sit inside the 20-line tail: printing both
        // windows verbatim repeats every shared line (issue #86).
        final output = <String>[
          '::group::Failed tests',
          '  test/a_test.dart: the overlapping failing test',
          '::endgroup::',
          for (var i = 1; i <= 5; i++) '00:0$i +$i: running test/file_$i.dart',
          '',
          '::error::10 tests passed, 1 failed.',
        ].join('\n');
        harness = Harness(suiteExit: 1, suiteOutput: output);
        expect(await harness.run(root, <String>['--min', '0']), 3);
        expect(
          harness.report.where(
            (line) => line.contains('the overlapping failing test'),
          ),
          hasLength(1),
          reason: 'the diagnostics and the tail do not both print the name',
        );
        expect(
          harness.reportText,
          contains('::error::10 tests passed, 1 failed.'),
        );
        expect(
          harness.report.where((line) => line.trim().isEmpty),
          isEmpty,
          reason: 'the blank line is not output',
        );
      },
    );

    test('a rewritten [E] line in the window prints once', () async {
      // _diagnostics names the [E] line by its test name, not by the raw
      // progress line: the tail must not print the raw line a second time.
      final output = <String>[
        '00:01 +1: running test/file_1.dart',
        '00:02 +2 -1: test/d_test.dart: the E fallback names it [E]',
        '00:03 +3: running test/file_3.dart',
        '::error::3 tests passed, 1 failed.',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.report.where(
          (line) => line.contains('the E fallback names it'),
        ),
        hasLength(1),
        reason: 'the named line and the raw line are the same finding',
      );
    });

    test('a rewritten -N: line in the window prints once', () async {
      // The named form drops the `-N:` marker: the raw line must be excluded
      // by its own text, not by the named text it contains.
      final output = <String>[
        '-1: test/e_test.dart: the dash fallback names it',
        '00:03 +3: running test/file_3.dart',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.report.where(
          (line) => line.contains('the dash fallback names it'),
        ),
        hasLength(1),
      );
    });

    test('a rewritten group title in the window prints once', () async {
      // The ❌ group title is named without its marker and `(failed)` suffix:
      // the raw group line must not survive in the tail beside it.
      final output = <String>[
        '::group::❌ test/a_test.dart: the group title (failed)',
        '  Expected: <1>',
        '::endgroup::',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.report.where((line) => line.contains('the group title')),
        hasLength(1),
      );
    });

    test('an ansi-colored copy of a diagnostic is not repeated', () async {
      // _diagnostics strips the color escapes before naming a line; the tail
      // compares the same way or the colored copy prints twice.
      final output = <String>[
        '\x1b[31mUnhandled exception:\x1b[0m',
        'FormatException: the colored reason',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(
        harness.report.where((line) => line.contains('Unhandled exception:')),
        hasLength(1),
      );
    });

    test('an exception without a stack trace stops at the cap', () async {
      // The message block ends at the first `#N` frame; without a trace (or
      // with one truncated away) it must not swallow the rest of the output
      // (issue #86).
      final output = <String>[
        'Unhandled exception:',
        for (var i = 1; i <= 20; i++) '  message line $i',
        '-1: test/f_test.dart: the named line after the block',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>['--min', '0']), 3);
      expect(harness.report, contains('  message line 20'));
      expect(
        harness.report,
        contains('  test/f_test.dart: the named line after the block'),
        reason: 'the block is capped, so the next line is parsed again',
      );
    });

    test('an exception block with no stack frame stops at its cap', () async {
      // A truncated trace (or one printed without frames) would otherwise
      // classify every following line as part of the exception.
      final output = <String>[
        'Unhandled exception:',
        'FormatException: the crash reason',
        for (var i = 0; i < 30; i++) '  detail line $i',
        for (var i = 1; i <= 25; i++) '00:0$i +$i: running test/file_$i.dart',
      ].join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: output);
      expect(await harness.run(root, <String>[]), 3);
      expect(harness.report, contains('  detail line 18'));
      expect(
        harness.report,
        isNot(contains('  detail line 19')),
        reason: 'the block is capped: it cannot swallow the rest of the output',
      );
    });
  });

  group('a formatter failure', () {
    test('surfaces its diagnostics, not only their tail', () async {
      // An uncaught exception prints its message BEFORE the stack trace: a
      // 20-line tail keeps the frames and drops the reason.
      harness = Harness(
        formatExit: 1,
        formatOutput: <String>[
          'Unhandled exception:',
          'FormatException: the coverage record is malformed',
          for (var i = 0; i < 25; i++)
            '#$i      frame$i (package:coverage/src/lcov.dart:$i:1)',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 2);
      expect(harness.reportText, contains('coverage: formatter diagnostics:'));
      expect(harness.reportText, contains('the coverage record is malformed'));
      expect(
        harness.reportText,
        isNot(contains('frame0')),
        reason:
            'the stack frames are not diagnostics: the message ends the block',
      );
    });

    test('surfaces its exception, not only the stack tail', () async {
      // `dart run` prints the exception ABOVE the stack: the tail keeps the
      // frames and loses the reason.
      harness = Harness(
        formatExit: 1,
        formatOutput: <String>[
          'Unhandled exception:',
          'FormatException: the formatter could not read the raw report',
          for (var i = 0; i < 30; i++)
            '#$i  _File.open (dart:io/file_impl.dart:$i:$i)',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>[]), 2);
      expect(
        harness.reportText,
        contains(
          'FormatException: the formatter could not read the raw report',
        ),
      );
    });

    test('a formatter diagnostic is not repeated by its tail', () async {
      // A short formatter output is entirely inside the 20-line tail: the
      // diagnostics and the tail are the same lines, printed once (issue #86).
      harness = Harness(
        formatExit: 1,
        formatOutput: <String>[
          'Unhandled exception:',
          'FormatException: the coverage record is malformed',
          '#0      frame0 (package:coverage/src/lcov.dart:0:1)',
        ].join('\n'),
      );
      expect(await harness.run(root, <String>['--min', '0']), 2);
      expect(
        harness.report.where(
          (line) => line.contains('the coverage record is malformed'),
        ),
        hasLength(1),
      );
      expect(
        harness.reportText,
        contains('frame0'),
        reason: 'the tail still prints the lines the diagnostics did not name',
      );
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
      expect(harness.reportText, contains('no .dart source under lib/'));
      expect(
        harness.emitted,
        isEmpty,
        reason: 'without --json nothing is written on stdout',
      );

      final asJson = Harness();
      expect(await asJson.run(empty, <String>['--min', '100', '--json']), 0);
      expect(asJson.json['vacuous'], isTrue);
      expect(
        asJson.json['percent'],
        100,
        reason: 'nothing to cover is a 100% vacuous pass, never a negative',
      );
    });

    test(
      'an empty lcov under a non-empty lib/ fails closed against a floor',
      () async {
        // The instrument ran and wrote nothing: with lib/ sources present and
        // a floor required, 0 measured lines is a failure, never a vacuous
        // pass — the gate cannot know the suite covered anything.
        final harness = Harness(lcovText: '');
        expect(
          await harness.run(root, <String>['--min', '80', '--no-exempt']),
          1,
        );
        expect(harness.reportText, contains('coverage: FAIL'));
        expect(harness.reportText, isNot(contains('VACUOUS PASS')));

        final asJson = Harness(lcovText: '');
        expect(
          await asJson.run(root, <String>[
            '--min',
            '80',
            '--no-exempt',
            '--json',
          ]),
          1,
        );
        expect(asJson.json['vacuous'], isFalse);
        expect(asJson.json['passed'], isFalse);
        expect(
          asJson.json['percent'],
          0,
          reason: 'nothing was measured — the report must not claim 100%',
        );
      },
    );

    test(
      'a 0-line lcov still passes vacuously when no floor is required',
      () async {
        final harness = Harness(lcovText: '');
        expect(
          await harness.run(root, <String>['--min', '0', '--no-exempt']),
          0,
        );
        expect(harness.reportText, contains('VACUOUS PASS'));
      },
    );
  });

  group('the report', () {
    test('--lcov writes where it is told', () async {
      final out = p.join(root.path, 'build', 'lcov.info');
      await harness.run(root, <String>['--min', '0', '--lcov', out]);
      expect(harness.calls.last, contains('--out=$out'));
      expect(File(out).existsSync(), isTrue);
    });

    test('--json names the package, the totals and the floor', () async {
      await harness.run(root, <String>[
        '--json',
        '--min',
        '100',
        '--no-exempt',
      ]);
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

    test('a --lib outside the package is refused', () async {
      final outside = Directory('${root.path}-outside')..createSync();
      addTearDown(() => outside.deleteSync(recursive: true));

      expect(
        await harness.run(root, <String>[
          '--lib',
          '../${p.basename(outside.path)}',
        ]),
        2,
      );
      expect(
        harness.reportText,
        contains('coverage: --lib must live inside the package'),
      );
    });

    test('a --test-dir outside the package is refused', () async {
      expect(
        await harness.run(root, <String>['--test-dir', '../elsewhere']),
        2,
      );
      expect(
        harness.reportText,
        contains('coverage: --test-dir must live inside the package'),
      );
    });

    test('a formatter that cannot run names the remedy', () async {
      harness = Harness(formatExit: 1);
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('coverage package'));
    });

    test('--help exits 0 and documents the exit codes', () async {
      expect(await harness.run(root, <String>['--help']), 0);
    });

    test('--help prints the usage on stdout', () async {
      // The help branch writes straight to stdout, which the in-process
      // harness cannot capture, so this one runs the CLI for real. Without
      // the print the process still exits 0, which is why the exit-code test
      // above cannot see the difference.
      final result = await Process.run(Platform.resolvedExecutable, <String>[
        'run',
        'bin/zci.dart',
        'coverage',
        '--help',
      ]);
      expect(result.exitCode, 0);
      expect(result.stdout, contains(coverageHelp));
    });

    test(
      '--lcov help names the package-root resolution for relative paths',
      () async {
        expect(await harness.run(root, <String>['--not-a-flag']), 2);
        expect(
          harness.reportText,
          contains('A relative path resolves against the package root.'),
        );
      },
    );

    test('a parse error prints the whole usage, pinned', () async {
      // One pin covers every line of the usage text: a mutant that alters any
      // character of it (or drops the report call that prints it) fails here.
      expect(await harness.run(root, <String>['--not-a-flag']), 2);
      expect(harness.reportText, contains(coverageHelp));
    });

    test('--min below 0 is a usage error and names the range', () async {
      expect(await harness.run(root, <String>['--min=-1']), 2);
      expect(
        harness.reportText,
        contains('coverage: --min needs a percentage between 0 and 100'),
      );
    });

    test('--test-concurrency below 1 is a usage error', () async {
      expect(await harness.run(root, <String>['--test-concurrency', '0']), 2);
      expect(
        harness.reportText,
        contains('coverage: --test-concurrency needs a number, 1 or more'),
      );
    });
  });

  group('the evidence behind the verdict', () {
    test('the bootstrap test body really asserts', () async {
      await harness.run(root, <String>['--min', '0']);
      expect(harness.bootstrapText, contains('expect(true, isTrue);'));
    });

    test('the raw coverage directory hangs off the workdir', () async {
      await harness.run(root, <String>['--min', '0']);
      expect(harness.coverageArg, endsWith('/raw'));
    });

    test('the workdir leaves the abort cleanup when the run ends', () async {
      await harness.run(root, <String>['--min', '0']);
      expect(CleanupRegistry.instance.hasCallbacks, isFalse);
    });

    test('a formatter that wrote no report is a usage error', () async {
      harness = Harness(writeLcov: false);
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('was not produced'));
    });

    test('a malformed report is a FAIL, never a green', () async {
      harness = Harness(lcovText: 'DA:1,1\n');
      expect(await harness.run(root, <String>[]), 1);
      expect(harness.reportText, contains('coverage: FAIL'));
    });

    test('a measured source missing on disk is a FAIL', () async {
      // The exemption scanner reads each measured source: a report naming a
      // file that is not there is stale, and that is a hard error, not a skip.
      final at = root.resolveSymbolicLinksSync();
      harness = Harness(
        lcovText:
            '''
SF:$at/lib/src/missing.dart
DA:1,1
end_of_record
''',
      );
      expect(await harness.run(root, <String>[]), 1);
      expect(harness.reportText, contains('coverage: FAIL'));
      expect(harness.reportText, contains('measured source missing on disk'));
    });

    test('a custom --exempt-declaration pattern is read', () async {
      expect(
        await harness.run(root, <String>[
          '--min',
          '0',
          '--exempt-declaration',
          r'^Plain$',
        ]),
        0,
      );
      expect(
        harness.reportText,
        contains('exempt: lib/src/anchors.dart:2 (Plain)'),
      );
    });

    test('records are sorted by path before they are reported', () async {
      final at = root.resolveSymbolicLinksSync();
      final sep = Platform.pathSeparator;
      String path(String relative) => '$at$sep${relative.replaceAll('/', sep)}';
      harness = Harness(
        lcovText:
            '''
SF:${path('lib/src/b.dart')}
DA:1,1
end_of_record
SF:${path('lib/src/a.dart')}
DA:1,1
end_of_record
''',
      );
      expect(await harness.run(root, <String>['--json', '--min', '0']), 0);
      expect(harness.measuredPaths, <String>[
        'lib/src/a.dart',
        'lib/src/b.dart',
      ]);
    });

    test('a Windows-shaped path in the report is normalised', () async {
      // format_coverage on Windows writes backslashes; the measured path and
      // the generated/exemption checks all read forward-slash paths. The file
      // really exists under its literal backslash name, so only the reported
      // path shape is under test.
      File(p.join(root.path, 'lib', 'src', r'a\b.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('int q() => 1;\n');
      final at = root.resolveSymbolicLinksSync();
      harness = Harness(
        lcovText:
            '''
SF:$at/lib/src/a\\b.dart
DA:1,1
end_of_record
''',
      );
      expect(await harness.run(root, <String>['--json', '--min', '0']), 0);
      expect(harness.measuredPaths, contains('lib/src/a/b.dart'));
    });

    test('a fully covered file is not listed as short', () async {
      expect(await harness.run(root, <String>['--min', '100']), 1);
      expect(harness.reportText, contains('lib/src/a.dart: 2/3 covered'));
      expect(harness.reportText, isNot(contains('lib/src/b.dart')));
    });

    test('the summary names the package, the ratio and the percent', () async {
      await harness.run(root, <String>['--no-exempt', '--min', '100']);
      expect(
        harness.reportText,
        contains('coverage: demo 5 / 8 executable lines covered (62.50%)'),
      );
    });

    test('a floor met exactly is a pass, said with >=', () async {
      expect(
        await harness.run(root, <String>['--no-exempt', '--min', '62.5']),
        0,
      );
      expect(
        harness.reportText,
        contains('coverage: pass — 62.50% >= required 62.5%'),
      );
    });

    test('--json passed follows the same floor boundary', () async {
      await harness.run(root, <String>[
        '--json',
        '--no-exempt',
        '--min',
        '62.5',
      ]);
      expect(
        harness.json['passed'],
        isTrue,
        reason: 'equal to the floor passes',
      );

      final below = Harness();
      await below.run(root, <String>['--json', '--no-exempt', '--min', '63']);
      expect(below.json['passed'], isFalse);

      final above = Harness();
      await above.run(root, <String>['--json', '--no-exempt', '--min', '50']);
      expect(
        above.json['passed'],
        isTrue,
        reason: 'above the floor passes too',
      );
    });

    test('the floor compares exact rationals, not floored doubles', () async {
      // 9/11 = 81.8181…% sits strictly below an 81.82% floor, but
      // `81.82 * 100` floors down to 8181.0 in IEEE-754, so the old
      // `(percent * 100).floor()` comparison let the shortfall through.
      final at = root.resolveSymbolicLinksSync();
      final lcovText = <String>[
        'SF:$at/lib/src/a.dart',
        'DA:1,1',
        'DA:2,1',
        'DA:3,1',
        'DA:4,1',
        'DA:5,1',
        'DA:6,1',
        'DA:7,1',
        'DA:8,1',
        'DA:9,0',
        'LF:11',
        'LH:9',
        'end_of_record',
        'SF:$at/lib/src/b.dart',
        'DA:1,1',
        'DA:2,0',
        'LF:2',
        'LH:1',
        'end_of_record',
      ].join('\n');

      final below = Harness(lcovText: lcovText);
      expect(
        await below.run(root, <String>['--min', '81.82', '--no-exempt']),
        1,
      );
      expect(below.reportText, contains('coverage: FAIL'));

      final asJson = Harness(lcovText: lcovText);
      expect(
        await asJson.run(root, <String>[
          '--min',
          '81.82',
          '--no-exempt',
          '--json',
        ]),
        1,
      );
      expect(asJson.json['passed'], isFalse);

      // One basis point of slack passes: the boundary itself is exact.
      final above = Harness(lcovText: lcovText);
      expect(
        await above.run(root, <String>['--min', '81.81', '--no-exempt']),
        0,
      );
      expect(above.reportText, contains('coverage: pass'));

      // Exact equality meets the floor: 1/2 covered against a 50% floor is a
      // pass, so the comparison is inclusive on the boundary itself.
      final equalityLcov = <String>[
        'SF:$at/lib/src/a.dart',
        'DA:1,1',
        'DA:2,0',
        'LF:2',
        'LH:1',
        'end_of_record',
      ].join('\n');
      final exact = Harness(lcovText: equalityLcov);
      expect(await exact.run(root, <String>['--min', '50', '--no-exempt']), 0);
      expect(exact.reportText, contains('coverage: pass'));
    });

    test('zero lines after exemptions is a vacuous pass, said twice', () async {
      expect(
        await harness.run(root, <String>['--exempt-file', '**', '--json']),
        0,
      );
      expect(harness.reportText, contains('VACUOUS PASS — 0 executable lines'));
      expect(
        harness.reportText,
        contains('the 100.0% gate enforces from the first executable line'),
      );
      expect(harness.json['vacuous'], isTrue);
    });

    test('a non-string package name is a usage error, never a crash', () async {
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: 42\nversion: 1.0.0\n');
      expect(await harness.run(root, <String>[]), 2);
      expect(harness.reportText, contains('no package name'));
    });

    test('a red suite reports the last 20 lines of its output', () async {
      final output = List<String>.generate(
        25,
        (index) => 'line ${index + 1}',
      ).join('\n');
      harness = Harness(suiteExit: 1, suiteOutput: '$output\n');
      expect(await harness.run(root, <String>[]), 3);
      expect(harness.reportText, contains('line 25'));
      expect(harness.reportText, contains('line 6'));
      expect(harness.reportText, isNot(contains('line 5')));
    });
  });

  group('the Flutter runner', () {
    void declareFlutter() {
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
version: 1.0.0
environment:
  sdk: ^3.8.0
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
''');
    }

    test(
      '--runner flutter runs flutter test and removes its coverage dir',
      () async {
        final before = snapshot(root);

        expect(
          await harness.run(root, <String>[
            '--min',
            '0',
            '--runner',
            'flutter',
            '--json',
          ]),
          0,
        );

        expect(
          harness.calls.first,
          containsAllInOrder(<String>[
            'flutter',
            'test',
            '--coverage',
            '--concurrency',
            '2',
            'test',
          ]),
        );
        expect(
          p.isWithin(root.path, harness.bootstrapPath!),
          isFalse,
          reason: 'the bootstrap must stay outside the checkout',
        );
        expect(
          Directory(p.join(root.path, 'coverage')).existsSync(),
          isFalse,
          reason: 'the coverage dir flutter test wrote is not left behind',
        );
        expect(snapshot(root), before);
        expect(harness.json['package'], 'demo');
      },
    );

    test('a relative SF: report is measured, never a vacuous pass', () async {
      // `flutter test --coverage` writes SF paths relative to the package
      // root (SF:lib/src/a.dart), not absolute ones. Matching only absolute
      // paths dropped every record and reported a VACUOUS PASS while the
      // lcov was full.
      final at = root.resolveSymbolicLinksSync();
      final prefix = 'SF:$at${Platform.pathSeparator}';
      harness = Harness(
        lcovText: lcov(root)
            .split('\n')
            .map(
              (line) => line.startsWith(prefix)
                  ? 'SF:${line.substring(prefix.length).replaceAll(Platform.pathSeparator, '/')}'
                  : line,
            )
            .join('\n'),
      );

      expect(
        await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--json',
        ]),
        0,
      );
      expect(harness.json['lines'], 6, reason: 'the lib records were kept');
      expect(harness.json['covered'], 5, reason: 'the hits are pinned too');
      expect(
        harness.measuredPaths,
        containsAll(<String>['lib/src/a.dart', 'lib/src/b.dart']),
      );
      expect(harness.reportText, isNot(contains('VACUOUS PASS')));
    });

    test('a relative SF: with a . segment is normalized, not dropped', () async {
      // `p.join` does not normalize, so `SF:./lib/src/a.dart` would resolve to
      // `<root>/./lib/src/a.dart` and still miss the `<root>/lib/` prefix check
      // — the same vacuous pass this PR fixes, one `.` away.
      final at = root.resolveSymbolicLinksSync();
      final prefix = 'SF:$at${Platform.pathSeparator}';
      harness = Harness(
        lcovText: lcov(root)
            .split('\n')
            .map(
              (line) => line.startsWith(prefix)
                  ? 'SF:./${line.substring(prefix.length).replaceAll(Platform.pathSeparator, '/')}'
                  : line,
            )
            .join('\n'),
      );

      expect(
        await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--json',
        ]),
        0,
      );
      expect(harness.json['lines'], 6, reason: 'the lib records were kept');
      expect(
        harness.measuredPaths,
        containsAll(<String>['lib/src/a.dart', 'lib/src/b.dart']),
      );
      expect(harness.reportText, isNot(contains('VACUOUS PASS')));
    });

    test('--runner auto picks flutter when the pubspec declares it', () async {
      declareFlutter();

      expect(await harness.run(root, <String>['--min', '0']), 0);

      expect(harness.calls.first.first, 'flutter');
    });

    test('--runner dart stays dart even for a Flutter package', () async {
      declareFlutter();

      expect(
        await harness.run(root, <String>['--min', '0', '--runner', 'dart']),
        0,
      );

      expect(harness.calls.first.first, 'dart');
    });

    test('a pre-existing coverage dir is reported, not deleted', () async {
      final existing = Directory(p.join(root.path, 'coverage'))
        ..createSync(recursive: true);
      File(p.join(existing.path, 'keep.txt')).writeAsStringSync('mine\n');

      expect(
        await harness.run(root, <String>['--min', '0', '--runner', 'flutter']),
        0,
      );

      expect(
        File(p.join(existing.path, 'keep.txt')).existsSync(),
        isTrue,
        reason: 'a directory the run did not create is never deleted',
      );
      expect(harness.reportText, contains('pre-existing'));
    });

    test('the overwrite diagnostic requires a changed Flutter checkout report', () async {
      for (final flutterWritesCheckout in <bool>[true, false]) {
        root.deleteSync(recursive: true);
        root = fixturePackage(flutter: true);
        final checkoutReport = File(p.join(root.path, 'coverage', 'lcov.info'))
          ..parent.createSync(recursive: true);
        checkoutReport.writeAsStringSync('pre-existing report\n');
        harness = Harness(
          lcovText: lcov(root),
          flutterWritesCheckout: flutterWritesCheckout,
        );

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          'artifacts/lcov.info',
        ]);

        expect(
          code,
          0,
          reason:
              'flutterWritesCheckout=$flutterWritesCheckout\n${harness.reportText}',
        );
        expect(
          harness.reportText.contains('flutter test overwrote its lcov.info'),
          flutterWritesCheckout,
          reason:
              'only the legacy writer changes the checkout report\n${harness.reportText}',
        );
      }
    });

    test('a Flutter --lcov aliases its checkout report and keeps the requested output', () async {
      for (final flutterWritesCheckout in <bool>[true, false]) {
        root.deleteSync(recursive: true);
        root = fixturePackage(flutter: true);
        final requested = File(p.join(root.path, 'coverage', 'lcov.info'));
        expect(requested.parent.existsSync(), isFalse);
        final expected = lcov(root);
        harness = Harness(
          lcovText: expected,
          flutterWritesCheckout: flutterWritesCheckout,
        );

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          'coverage/lcov.info',
        ]);

        expect(
          code,
          0,
          reason:
              'flutterWritesCheckout=$flutterWritesCheckout\n${harness.reportText}',
        );
        expect(requested.existsSync(), isTrue);
        expect(requested.readAsStringSync(), expected);
        expect(harness.reportText, isNot(contains('was not produced')));
      }
    });

    test('normalized Flutter --lcov aliases preserve the report and existing files', () async {
      for (final flutterWritesCheckout in <bool>[true, false]) {
        root.deleteSync(recursive: true);
        root = fixturePackage(flutter: true);
        final coverage = Directory(p.join(root.path, 'coverage'))
          ..createSync(recursive: true);
        final keep = File(p.join(coverage.path, 'keep.txt'))
          ..writeAsStringSync('mine\n');
        final expected = lcov(root);
        harness = Harness(
          lcovText: expected,
          flutterWritesCheckout: flutterWritesCheckout,
        );

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          p.join(root.path, 'coverage', '.', 'lcov.info'),
        ]);

        expect(
          code,
          0,
          reason:
              'flutterWritesCheckout=$flutterWritesCheckout\n${harness.reportText}',
        );
        expect(
          File(p.join(coverage.path, 'lcov.info')).readAsStringSync(),
          expected,
        );
        expect(keep.readAsStringSync(), 'mine\n');
      }
    });

    test(
      'a red Flutter suite removes an undelivered requested report',
      () async {
        final before = snapshot(root);
        harness = Harness(suiteExit: 1);

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          'coverage/lcov.info',
        ]);

        expect(code, 3);
        expect(Directory(p.join(root.path, 'coverage')).existsSync(), isFalse);
        expect(snapshot(root), before);
      },
    );

    test('cleanup preserves unrelated files beside the requested report', () async {
      for (final flutterWritesCheckout in <bool>[true, false]) {
        root.deleteSync(recursive: true);
        root = fixturePackage(flutter: true);
        final requested = File(p.join(root.path, 'coverage', 'lcov.info'));
        harness = Harness(
          flutterWritesCheckout: flutterWritesCheckout,
          afterFlutterWrite: (_) {
            File(p.join(root.path, 'coverage', 'other.tmp'))
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('keep me\n');
          },
        );

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          'coverage/lcov.info',
        ]);

        expect(
          code,
          0,
          reason:
              'flutterWritesCheckout=$flutterWritesCheckout\n${harness.reportText}',
        );
        expect(requested.existsSync(), isTrue);
        expect(
          File(p.join(root.path, 'coverage', 'other.tmp')).readAsStringSync(),
          'keep me\n',
        );
      }
    });

    test('a stale checkout report is not accepted as new Flutter output', () async {
      for (final flutterWritesCheckout in <bool>[true, false]) {
        root.deleteSync(recursive: true);
        root = fixturePackage(flutter: true);
        final existing = File(p.join(root.path, 'coverage', 'lcov.info'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(lcov(root));
        final before = existing.readAsStringSync();
        harness = Harness(
          writeLcov: false,
          flutterWritesCheckout: flutterWritesCheckout,
        );

        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--runner',
          'flutter',
          '--lcov',
          'coverage/lcov.info',
        ]);

        expect(
          code,
          2,
          reason:
              'flutterWritesCheckout=$flutterWritesCheckout\n${harness.reportText}',
        );
        expect(existing.readAsStringSync(), before);
      }
    });

    test('a flutter run that writes no lcov is a usage error', () async {
      harness = Harness(writeLcov: false);

      expect(
        await harness.run(root, <String>['--min', '0', '--runner', 'flutter']),
        2,
      );
      expect(harness.reportText, contains('wrote no coverage/lcov.info'));
    });

    test('a red flutter suite is exit 3 and leaves no coverage dir', () async {
      final before = snapshot(root);
      harness = Harness(suiteExit: 1);

      expect(
        await harness.run(root, <String>['--min', '0', '--runner', 'flutter']),
        3,
      );
      expect(harness.reportText, contains('cannot be trusted'));
      expect(
        Directory(p.join(root.path, 'coverage')).existsSync(),
        isFalse,
        reason: 'flutter test wrote coverage/ before the suite went red',
      );
      expect(snapshot(root), before);
    });
  });

  group('content exemptions', () {
    test('--exempt-marker leaves a whole file out', () async {
      File(
        p.join(root.path, 'lib/src/b.dart'),
      ).writeAsStringSync('// GENERATED BY zuraffa_codegen\nint b() => 2;\n');

      expect(
        await harness.run(root, <String>[
          '--min',
          '0',
          '--json',
          '--exempt-marker',
          '// GENERATED BY zuraffa_codegen',
        ]),
        0,
      );

      expect(
        harness.json['exempted'],
        containsPair('files', contains('lib/src/b.dart')),
      );
      expect(harness.measuredPaths, isNot(contains('lib/src/b.dart')));
      expect(harness.reportText, contains('not measured by policy'));
    });

    test('a marked file missing on disk is a hard error', () async {
      final text =
          '${lcov(root)}'
          'SF:${root.path}/lib/src/ghost.dart\n'
          'DA:1,1\n'
          'end_of_record\n';
      final failing = Harness(lcovText: text);

      expect(
        await failing.run(root, <String>[
          '--min',
          '0',
          '--exempt-marker',
          '// GENERATED BY',
        ]),
        1,
      );
      expect(failing.reportText, contains('measured source missing on disk'));
    });
  });

  group('per-OS floors and off-platform calibration', () {
    File floorFile(String contents) =>
        File(p.join(root.path, 'coverage-floor.txt'))
          ..writeAsStringSync(contents);

    test('grades against the host entry, not another OS entry', () async {
      // The fixture measures 5/6 = 83.33% with the default exemptions.
      floorFile('linux 80.0\ndarwin 99.0\n');
      // A floor file is per-OS and graded against the host's entry, so the
      // host is an input: pin it or this test grades the real machine.
      final host = Harness(hostOs: 'linux');

      expect(
        await host.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        0,
      );
      expect(
        host.reportText,
        contains('coverage: pass — 83.33% >= required 80.0%'),
      );
    });

    test('a host entry above the measurement fails', () async {
      floorFile('linux 99.0\ndarwin 10.0\n');
      final host = Harness(hostOs: 'linux');

      expect(
        await host.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        1,
      );
      expect(
        host.reportText,
        contains('coverage: FAIL — 83.33% < required 99.0%'),
      );
    });

    test('a bare number stays the calibrated default', () async {
      floorFile('92.0\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        1,
      );
      expect(harness.reportText, contains('required 92.0%'));
      expect(
        harness.reportText,
        isNot(contains('no entry for')),
        reason: 'a one-number file is the calibrated floor for every host',
      );
    });

    test('a bare number warns when the run is off-platform', () async {
      floorFile('92.0\n');
      final off = Harness(hostOs: 'macos', offPlatformOs: 'linux');

      await off.run(root, <String>['--floor-file', 'coverage-floor.txt']);

      expect(off.reportText, contains('no entry for darwin'));
      expect(off.reportText, contains('calibrated default 92.0'));
    });

    test('a floor format error names the line and the range', () async {
      // The second line is the offender: the message counts from one.
      floorFile('linux 80.0\nlinux nope\n');
      final host = Harness();

      expect(
        await host.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(
        host.reportText,
        contains('line 2 ("linux nope")'),
        reason: 'a format error names the line it read, 1-based',
      );
    });

    test('a percentage outside 0..100 is a usage error', () async {
      for (final value in <String>['-1', '101']) {
        floorFile('linux $value\n');
        final host = Harness();
        expect(
          await host.run(root, <String>['--floor-file', 'coverage-floor.txt']),
          2,
          reason: '$value is not a percentage',
        );
        expect(
          host.reportText,
          contains('is not a percentage between 0 and 100'),
          reason: 'the message states the accepted range',
        );
      }
    });

    test('a tie for the highest floor keeps the first entry', () async {
      // Neither host nor linux has an entry and no default is declared, so it
      // grades against the highest: on a tie, the first declared one, not the
      // last.
      floorFile('darwin 80.0\nwindows 80.0\n');
      final host = Harness(hostOs: 'linux');

      await host.run(root, <String>['--floor-file', 'coverage-floor.txt']);

      expect(host.reportText, contains('highest declared floor 80.0 (darwin)'));
    });

    test('ambient off-platform env does not change a direct command', () async {
      final probe = Directory.systemTemp.createTempSync('zci_off_platform_');
      addTearDown(() => probe.deleteSync(recursive: true));
      final script = File(p.join(probe.path, 'probe.dart'))
        ..writeAsStringSync('''
import 'dart:io';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  final command = CoverageCommand(root: Directory.current.path);
  stdout.write(command.offPlatformOs ?? 'on-platform');
}
''');
      final resolved = await Isolate.resolvePackageUri(
        Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
      );
      final packageRoot = Directory(resolved!.toFilePath()).parent.parent.path;
      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          '--packages=${p.join(packageRoot, '.dart_tool', 'package_config.json')}',
          script.path,
        ],
        environment: <String, String>{'ZCI_OFF_PLATFORM': 'linux'},
      );

      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, 'on-platform');
    });

    test(
      'a host with no entry warns and grades against the calibrated entry',
      () async {
        floorFile('darwin 99.0\n');
        // On darwin there WOULD be an entry, and on Windows the fallback
        // warning names the highest entry: pin the host this fixture assumes.
        final host = Harness(hostOs: 'linux');

        expect(
          await host.run(root, <String>['--floor-file', 'coverage-floor.txt']),
          1,
        );
        expect(host.reportText, contains('no entry for linux'));
        expect(
          host.reportText,
          contains('grading against'),
          reason: 'the warning must name the floor it used, not just complain',
        );
        expect(host.reportText, contains('(darwin)'));
      },
    );

    test(
      'the off-platform target is the calibrated entry when known',
      () async {
        floorFile('linux 40.0\ndarwin 60.0\n');
        final off = Harness(hostOs: 'windows', offPlatformOs: 'linux');

        // 83.33% clears both, so the resolved floor is read from the report.
        expect(
          await off.run(root, <String>['--floor-file', 'coverage-floor.txt']),
          0,
        );
        expect(
          off.reportText,
          contains('required 40.0%'),
          reason:
              'the job targets linux, so the linux entry is the calibrated one',
        );
      },
    );

    test('comments and blank lines are not entries', () async {
      floorFile('# calibrated on CI\n\nlinux 80.0\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        0,
      );
    });

    test('an unparseable line is a usage error', () async {
      floorFile('linux high\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('coverage-floor'));
    });

    test('a duplicate OS entry is a usage error', () async {
      floorFile('linux 80.0\nlinux 81.0\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('twice'));
    });

    test('a line with more than two fields is a usage error', () async {
      // Inline comments are not part of the format: a parse that quietly took
      // the first field would read `80.0` here and hide the stray text.
      floorFile('linux 80.0 stale\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('<os> <percent>'));
    });

    test('a default floor declared twice is a usage error', () async {
      floorFile('92.0\n93.0\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('declared twice'));
    });

    test('a floor file with no entry is a usage error', () async {
      floorFile('# only a comment\n\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('no floor declared'));
    });

    test('a NaN floor is a usage error', () async {
      // NaN passes `< 0` and `> 100` as false and later crashes the percentage
      // formatting; it must be refused as a usage error instead.
      floorFile('linux NaN\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        2,
      );
      expect(harness.reportText, contains('not a percentage'));
    });

    test(
      'a host with no entry and no default grades against the highest',
      () async {
        floorFile('darwin 60.0\nwindows 10.0\n');
        final unknown = Harness(hostOs: 'freebsd');

        expect(
          await unknown.run(root, <String>[
            '--floor-file',
            'coverage-floor.txt',
          ]),
          0,
          reason: '83.33% clears the highest declared floor, 60.0',
        );
        expect(
          unknown.reportText,
          contains('highest declared floor 60.0 (darwin)'),
        );
      },
    );

    test('a missing floor file is a usage error', () async {
      expect(await harness.run(root, <String>['--floor-file', 'nope.txt']), 2);
      expect(harness.reportText, contains('nope.txt'));
    });

    test('an explicit --min wins over the floor file', () async {
      floorFile('linux 99.0\n');

      expect(
        await harness.run(root, <String>[
          '--floor-file',
          'coverage-floor.txt',
          '--min',
          '80',
        ]),
        0,
      );
    });

    test('an off-platform shortfall names the calibrated platform', () async {
      // The zuraffa case: a Linux floor, the job written for Linux, run on macOS.
      floorFile('linux 92.0\n');
      final off = Harness(hostOs: 'macos', offPlatformOs: 'linux');

      expect(
        await off.run(root, <String>[
          '--floor-file',
          'coverage-floor.txt',
          '--no-exempt',
        ]),
        1,
      );
      expect(off.reportText, contains('zci-off-platform-inconclusive'));
      expect(off.reportText, contains('calibrated for linux'));
      expect(off.reportText, contains('host darwin'));
      expect(
        off.reportText,
        contains('no entry for darwin'),
        reason: 'the host has no entry, so the warning names the mismatch',
      );
    });

    test(
      'an off-platform shortfall with a host floor still names it',
      () async {
        floorFile('darwin 99.0\n');
        final off = Harness(hostOs: 'macos', offPlatformOs: 'linux');

        expect(
          await off.run(root, <String>['--floor-file', 'coverage-floor.txt']),
          1,
        );
        expect(off.reportText, contains('zci-off-platform-inconclusive'));
        expect(off.reportText, contains('floor from darwin'));
      },
    );

    test('an on-platform shortfall carries no off-platform marker', () async {
      floorFile('linux 99.0\n');

      expect(
        await harness.run(root, <String>['--floor-file', 'coverage-floor.txt']),
        1,
      );
      expect(
        harness.reportText,
        isNot(contains('zci-off-platform-inconclusive')),
      );
    });

    test('--test-timeout is passed to the suite', () async {
      expect(
        await harness.run(root, <String>[
          '--min',
          '0',
          '--test-timeout',
          '90s',
        ]),
        0,
      );
      expect(
        harness.calls.first,
        containsAllInOrder(<String>['test', '--timeout', '90s']),
      );
    });

    test(
      'an off-platform run lifts the suite timeout to 90s by default',
      () async {
        final off = Harness(offPlatformOs: 'linux');

        await off.run(root, <String>['--min', '0']);

        expect(
          off.calls.first,
          containsAllInOrder(<String>['test', '--timeout', '90s']),
        );
      },
    );

    test(
      'a declared suite timeout wins over the off-platform default',
      () async {
        final off = Harness(offPlatformOs: 'linux');

        await off.run(root, <String>['--min', '0', '--test-timeout', '2m']);

        expect(
          off.calls.first,
          containsAllInOrder(<String>['test', '--timeout', '2m']),
        );
      },
    );

    test('an on-platform run passes no timeout of its own', () async {
      await harness.run(root, <String>['--min', '0']);

      expect(harness.calls.first, isNot(contains('--timeout')));
    });
  });

  group('progress', () {
    test('a coverage run emits start and one event per phase', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteLines: <String>['00:05 +3: test/a_test.dart: a'],
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 0);
      final lines = harness.report;
      expect(
        lines.any((line) => line.startsWith('[coverage] prepare:')),
        isTrue,
      );
      expect(lines.any((line) => line.startsWith('[coverage] suite:')), isTrue);
      expect(
        lines.any((line) => line.startsWith('[coverage] format:')),
        isTrue,
      );
      expect(
        lines.any((line) => line.startsWith('[coverage] measure:')),
        isTrue,
      );
      expect(lines.last, startsWith('[coverage] summary:'));
    });

    test(
      'compact reporter lines update the counts and the current file',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        var elapsed = Duration.zero;
        final harness = Harness(
          clock: () => elapsed += const Duration(minutes: 1),
          suiteLines: <String>['00:02 +3 -1 ~2: test/a_test.dart: passes'],
        );

        final code = await harness.run(root, <String>['--min', '50']);

        expect(code, 0);
        final updates = harness.report
            .where((line) => line.startsWith('[coverage] suite:'))
            .toList();
        expect(
          updates.any(
            (line) => line.contains(
              '3 passed, 1 failed, 2 skipped: test/a_test.dart',
            ),
          ),
          isTrue,
          reason: updates.join('\n'),
        );
      },
    );

    test('ETA uses the test-file denominator once a file completed', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteLines: <String>[
          '00:02 +1: test/a_test.dart: first',
          '00:04 +2: test/b_test.dart: second',
        ],
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 0);
      final updates = harness.report
          .where(
            (line) =>
                line.startsWith('[coverage] suite:') && line.contains('passed'),
          )
          .toList();
      expect(updates.first, contains('0/2 test files'));
      expect(updates.first, contains('ETA unknown'));
      expect(updates.last, contains('1/2 test files'));
      expect(updates.last, isNot(contains('ETA unknown')));
    });

    test('a malformed runner line is ignored and the gate continues', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteLines: <String>[
          'not a runner line at all',
          '00:02 +1: test/a_test.dart: first',
        ],
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 0);
      expect(harness.report.any((line) => line.contains('1 passed')), isTrue);
    });

    test('the suite carries --fail-fast by default', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final harness = Harness();

      await harness.run(root, <String>['--min', '50']);
      expect(harness.calls.first, contains('--fail-fast'));

      final optOut = Harness();
      await optOut.run(root, <String>['--min', '50', '--no-fail-fast']);
      expect(optOut.calls.first, isNot(contains('--fail-fast')));
    });

    test('--progress none produces the old report and exit code', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final harness = Harness();

      final code = await harness.run(root, <String>[
        '--min',
        '50',
        '--progress',
        'none',
      ]);

      expect(code, 0);
      expect(
        harness.report.where((line) => line.startsWith('[coverage]')),
        isEmpty,
      );
      expect(harness.reportText, contains('coverage: pass'));
    });

    test('--progress json --json keeps the report alone on stdout', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final harness = Harness();

      final code = await harness.run(root, <String>[
        '--min',
        '50',
        '--progress',
        'json',
        '--json',
      ]);

      expect(code, 0);
      expect(harness.json['percent'], isNotNull);
      final progressLines = harness.report
          .where((line) => line.trimLeft().startsWith('{'))
          .toList();
      expect(progressLines, isNotEmpty);
      for (final line in progressLines) {
        expect(jsonDecode(line), isA<Map<String, Object?>>());
      }
      expect(
        harness.report.where((line) => line.startsWith('[coverage]')),
        isEmpty,
      );
    });

    test('a red suite ends with a terminal event and exit 3', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        suiteExit: 1,
        suiteOutput: '00:02 +0 -1: test/a_test.dart: fails [E]\n',
        clock: () => elapsed += const Duration(minutes: 1),
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 3);
      final summary = harness.report
          .where((line) => line.startsWith('[coverage] summary:'))
          .toList();
      expect(summary, isNotEmpty);
      expect(summary.last, contains('exit 3'));
    });

    test('a silent suite is kept alive by heartbeats', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final gate = Completer<void>();
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteGate: gate,
        heartbeatInterval: const Duration(milliseconds: 10),
      );

      final running = harness.run(root, <String>['--min', '50']);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!harness.report.any(
            (line) => line.startsWith('[coverage] heartbeat:'),
          ) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      gate.complete();

      expect(await running, 0);
      expect(
        harness.report.any((line) => line.startsWith('[coverage] heartbeat:')),
        isTrue,
        reason: harness.report.join('\n'),
      );
    });

    test(
      'a measured run records its duration in the user-cache history',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_history_');
        addTearDown(() => cache.deleteSync(recursive: true));
        var elapsed = Duration.zero;
        final harness = Harness(
          clock: () => elapsed += const Duration(minutes: 1),
          cacheDir: cache,
        );

        expect(await harness.run(root, <String>['--min', '50']), 0);

        final historyFile = File(p.join(cache.path, 'progress-history.json'));
        expect(historyFile.existsSync(), isTrue);
        final entries =
            jsonDecode(historyFile.readAsStringSync()) as Map<String, Object?>;
        final key = progressHistoryKey('coverage', root.path);
        expect(entries.keys, contains(key));
        expect(
          (entries[key] as Map<String, Object?>)['durationMs'],
          isA<int>(),
        );
        expect(
          File(p.join(root.path, 'progress-history.json')).existsSync(),
          isFalse,
          reason: 'the measured checkout is never written to',
        );
      },
    );

    test('a below-min run records nothing', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_history_');
      addTearDown(() => cache.deleteSync(recursive: true));
      final harness = Harness(cacheDir: cache);

      expect(await harness.run(root, <String>['--min', '100']), 1);

      expect(
        File(p.join(cache.path, 'progress-history.json')).existsSync(),
        isFalse,
        reason: 'a red verdict is not an ETA predictor',
      );
    });

    test('a recorded run feeds the ETA fallback', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_history_');
      addTearDown(() => cache.deleteSync(recursive: true));
      final key = progressHistoryKey('coverage', root.path);
      File(p.join(cache.path, 'progress-history.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          key: <String, Object?>{
            'durationMs': 1800000,
            'recordedAt': '2026-12-18T00:00:00.000Z',
          },
        }),
      );
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        cacheDir: cache,
        suiteLines: <String>['00:02 +1: test/a_test.dart: first'],
      );

      expect(await harness.run(root, <String>['--min', '50']), 0);

      final updates = harness.report
          .where(
            (line) =>
                line.startsWith('[coverage] suite:') && line.contains('passed'),
          )
          .toList();
      expect(updates, isNotEmpty);
      expect(updates.first, contains('ETA '));
      expect(updates.first, isNot(contains('ETA unknown')));
    });

    test('a red suite records nothing', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_history_');
      addTearDown(() => cache.deleteSync(recursive: true));
      final harness = Harness(
        suiteExit: 1,
        suiteOutput: '00:02 +0 -1: test/a_test.dart: fails [E]\n',
        cacheDir: cache,
      );

      expect(await harness.run(root, <String>['--min', '50']), 3);
      expect(
        File(p.join(cache.path, 'progress-history.json')).existsSync(),
        isFalse,
      );
    });

    test('a heartbeat repeats the latest test counters', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final gate = Completer<void>();
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteGate: gate,
        heartbeatInterval: const Duration(milliseconds: 10),
        suiteLines: <String>['00:02 +3 -1 ~2: test/a_test.dart: passes'],
      );

      final running = harness.run(root, <String>['--min', '50']);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      bool carriesCounters() => harness.report.any(
        (line) =>
            line.startsWith('[coverage] heartbeat:') &&
            line.contains('3 passed, 1 failed, 2 skipped') &&
            line.contains('test/a_test.dart'),
      );
      while (!carriesCounters() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      gate.complete();

      expect(await running, 0);
      expect(carriesCounters(), isTrue, reason: harness.report.join('\n'));
    });

    test('an unexpected exception still emits the terminal event', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final harness = Harness(suiteThrows: true);

      await expectLater(
        harness.run(root, <String>['--min', '50', '--progress', 'json']),
        throwsA(isA<ProcessException>()),
      );
      final events = harness.report
          .where((line) => line.trimLeft().startsWith('{'))
          .map((line) => jsonDecode(line) as Map<String, Object?>)
          .toList();
      expect(events, isNotEmpty);
      expect(events.last['event'], 'end');
      expect(events.last['outcome'], 'interrupted');
    });
  });

  group('reuse', () {
    test(
      '--reuse-coverage reuses an unchanged measurement and re-runs on change',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));

        final first = Harness(cacheDir: cache);
        expect(
          await first.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(first.calls, isNotEmpty);

        final second = Harness(cacheDir: cache);
        expect(
          await second.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(second.calls, isEmpty, reason: 'the suite was not re-run');
        expect(second.reportText, contains('reusing the previous measurement'));

        File(p.join(root.path, 'lib', 'src', 'a.dart'))
            .writeAsStringSync('int a() => 11;\n');
        final third = Harness(cacheDir: cache);
        expect(
          await third.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(third.calls, isNotEmpty, reason: 'a changed input re-runs');
      },
    );

    test(
      'a non-.dart fixture under test/ invalidates --reuse-coverage',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        File(p.join(root.path, 'test', 'fixtures', 'data.json'))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"v": 1}');

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(seeded.calls, isNotEmpty);

        File(p.join(root.path, 'test', 'fixtures', 'data.json'))
            .writeAsStringSync('{"v": 2}');
        final miss = Harness(cacheDir: cache);
        expect(
          await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          miss.calls,
          isNotEmpty,
          reason: 'a non-.dart fixture under test/ is part of the reuse key',
        );
      },
    );

    test('editing dart_test.yaml invalidates --reuse-coverage', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_cache_');
      addTearDown(() => cache.deleteSync(recursive: true));
      File(p.join(root.path, 'dart_test.yaml'))
          .writeAsStringSync('# coverage fixture\n');

      final seeded = Harness(cacheDir: cache);
      expect(
        await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(seeded.calls, isNotEmpty);

      File(p.join(root.path, 'dart_test.yaml'))
          .writeAsStringSync('# coverage fixture\n# touched\n');
      final miss = Harness(cacheDir: cache);
      expect(
        await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(
        miss.calls,
        isNotEmpty,
        reason: 'dart_test.yaml is part of the reuse key',
      );
    });

    test(
      'editing pubspec_overrides.yaml invalidates --reuse-coverage',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        File(p.join(root.path, 'pubspec_overrides.yaml'))
            .writeAsStringSync('dependency_overrides: {}\n');

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(seeded.calls, isNotEmpty);

        File(p.join(root.path, 'pubspec_overrides.yaml'))
            .writeAsStringSync('dependency_overrides:\n  demo: 1.0.1\n');
        final miss = Harness(cacheDir: cache);
        expect(
          await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          miss.calls,
          isNotEmpty,
          reason: 'pubspec_overrides.yaml is part of the reuse key',
        );
      },
    );

    test(
      'a different hostOs produces a distinct reuse key (no cross-OS reuse)',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));

        final linux = Harness(cacheDir: cache, hostOs: 'linux');
        expect(
          await linux.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(linux.calls, isNotEmpty);

        final macos = Harness(cacheDir: cache, hostOs: 'macos');
        expect(
          await macos.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          macos.calls,
          isNotEmpty,
          reason: 'a cached linux measurement is never reused on macOS',
        );
      },
    );

    test(
      'a binary fixture under test/ is hashed as bytes and invalidates',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        final binary = File(p.join(root.path, 'test', 'fixtures', 'blob.bin'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(<int>[0xFF, 0xFE, 0x00, 0x01, 0x0D, 0x0A]);

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
          reason: 'a binary fixture must not crash the reuse key',
        );
        expect(seeded.calls, isNotEmpty);

        binary.writeAsBytesSync(<int>[0xFF, 0xFE, 0x00, 0x02, 0x0D, 0x0A]);
        final miss = Harness(cacheDir: cache);
        expect(
          await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          miss.calls,
          isNotEmpty,
          reason: 'a binary fixture under test/ is part of the reuse key',
        );
      },
    );

    test('a non-.dart file under lib/ does not affect the key (lib stays .dart-only)', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_cache_');
      addTearDown(() => cache.deleteSync(recursive: true));

      final seeded = Harness(cacheDir: cache);
      expect(
        await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(seeded.calls, isNotEmpty);

      File(p.join(root.path, 'lib', 'data.json')).writeAsStringSync('{"v": 1}');
      final unchanged = Harness(cacheDir: cache);
      expect(
        await unchanged.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(
        unchanged.calls,
        isEmpty,
        reason:
            'lib/ is .dart-only in the reuse key; a non-Dart file there '
            'does not invalidate',
      );
    });

    test(
      'a symlinked directory under test/ invalidates --reuse-coverage',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        // A symlinked directory under test/ holding a non-Dart fixture: the key
        // must cover its content, so changing the target must miss (review:
        // "Reuse key drops symlinked directories").
        final target = Directory.systemTemp.createTempSync(
          'zci_symlink_target_',
        );
        addTearDown(() => target.deleteSync(recursive: true));
        final link = Link(p.join(root.path, 'test', 'linked'))
          ..createSync(target.path);
        addTearDown(() => link.deleteSync());
        File(p.join(target.path, 'data.json'))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"v": 1}');

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(seeded.calls, isNotEmpty);

        File(p.join(target.path, 'data.json')).writeAsStringSync('{"v": 2}');
        final miss = Harness(cacheDir: cache);
        expect(
          await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          miss.calls,
          isNotEmpty,
          reason: 'a symlinked directory under test/ is part of the reuse key',
        );
      },
    );

    test('a symlinked file under test/ invalidates --reuse-coverage', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_cache_');
      addTearDown(() => cache.deleteSync(recursive: true));
      final targetDir = Directory.systemTemp.createTempSync(
        'zci_symlink_file_',
      );
      addTearDown(() => targetDir.deleteSync(recursive: true));
      final target = File(p.join(targetDir.path, 'data.json'))
        ..writeAsStringSync('{"v": 1}');
      final link = Link(p.join(root.path, 'test', 'linked.json'))
        ..createSync(target.path);
      addTearDown(() => link.deleteSync());

      final seeded = Harness(cacheDir: cache);
      expect(
        await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(seeded.calls, isNotEmpty);

      target.writeAsStringSync('{"v": 2}');
      final miss = Harness(cacheDir: cache);
      expect(
        await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(
        miss.calls,
        isNotEmpty,
        reason: 'a symlinked file under test/ is part of the reuse key',
      );
    });

    test(
      'a symlink cycle under test/ does not hang and keeps one stable key',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        final link = Link(p.join(root.path, 'test', 'loop'))
          ..createSync(p.join(root.path, 'test'));
        addTearDown(() => link.deleteSync());

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
          reason: 'a symlink cycle must not hang or fail the run',
        );
        expect(seeded.calls, isNotEmpty);

        // The cycle is present in both runs: the key must be stable, so the
        // measurement is reused and the run did not loop on the cycle.
        final reuse = Harness(cacheDir: cache);
        expect(
          await reuse.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(
          reuse.calls,
          isEmpty,
          reason: 'a symlink cycle must not change the reuse key',
        );
      },
    );

    test(
      'a broken symlink under test/ is skipped and contributes no key entry',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(seeded.calls, isNotEmpty);

        // Add a broken symlink: it cannot contribute a key entry, so the key
        // (and the cached measurement) must be unchanged — no crash, no miss.
        final broken = Link(p.join(root.path, 'test', 'broken.json'))
          ..createSync('/nonexistent/zci-target-1');
        addTearDown(() => broken.deleteSync());
        final unchanged = Harness(cacheDir: cache);
        expect(
          await unchanged.run(root, <String>[
            '--min',
            '50',
            '--reuse-coverage',
          ]),
          0,
        );
        expect(
          unchanged.calls,
          isEmpty,
          reason: 'a broken symlink contributes no key entry',
        );
      },
    );
  });

  group('acceptance', () {
    test('a coverage run streams suite progress before the verdict', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
        suiteLines: <String>['00:02 +3 -1 ~2: test/a_test.dart: passes'],
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 0);
      final lines = harness.report;
      final progress = lines.lastIndexWhere(
        (line) =>
            line.startsWith('[coverage] suite:') && line.contains('passed'),
      );
      final verdict = lines.indexWhere(
        (line) => line.contains('coverage: pass'),
      );
      expect(progress, isNonNegative);
      expect(
        verdict,
        greaterThan(progress),
        reason: 'the suite progress must be reported before the verdict',
      );
    });

    test('the summary names the verdict and phases', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      var elapsed = Duration.zero;
      final harness = Harness(
        clock: () => elapsed += const Duration(minutes: 1),
      );

      final code = await harness.run(root, <String>['--min', '50']);

      expect(code, 0);
      final summary = harness.report.lastWhere(
        (line) => line.startsWith('[coverage] summary:'),
      );
      expect(summary, contains('pass (exit 0)'));
      expect(summary, contains('suite'));

      final quiet = Harness();
      final quietCode = await quiet.run(root, <String>[
        '--min',
        '50',
        '--progress',
        'none',
      ]);
      expect(quietCode, 0);
      expect(
        quiet.report.where((line) => line.startsWith('[coverage]')),
        isEmpty,
      );
    });

    test('JSON progress events end in the snapshot', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final dir = Directory.systemTemp.createTempSync('zci_progress_file_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final snapshot = p.join(dir.path, 'status.json');
      final harness = Harness();

      final code = await harness.run(root, <String>[
        '--min',
        '50',
        '--progress',
        'json',
        '--progress-file',
        snapshot,
      ]);

      expect(code, 0);
      final events = harness.report
          .where((line) => line.trimLeft().startsWith('{'))
          .map((line) => jsonDecode(line) as Map<String, Object?>)
          .toList();
      expect(events, isNotEmpty);
      final onDisk =
          jsonDecode(File(snapshot).readAsStringSync()) as Map<String, Object?>;
      expect(onDisk, events.last);
      expect(onDisk['event'], 'end');
    });

    test('a red suite keeps exit 3 and reuse labels a cached run', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory.systemTemp.createTempSync('zci_cache_');
      addTearDown(() => cache.deleteSync(recursive: true));

      final red = Harness(
        suiteExit: 1,
        suiteOutput: '00:02 +0 -1: test/a_test.dart: fails [E]\n',
        cacheDir: cache,
      );
      expect(
        await red.run(root, <String>['--min', '50', '--reuse-coverage']),
        3,
      );
      expect(red.calls.first, contains('--fail-fast'));

      final seeded = Harness(cacheDir: cache);
      expect(
        await seeded.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );

      final reused = Harness(cacheDir: cache);
      expect(
        await reused.run(root, <String>['--min', '50', '--reuse-coverage']),
        0,
      );
      expect(reused.calls, isEmpty);
      expect(reused.reportText, contains('reusing the previous measurement'));
    });

    test(
      'batch mode emits the suite/batches phase once, before the batch loop',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        // Three test files plus the bootstrap batch: --batch-size 1 yields four
        // batches, so the old per-batch phase would fire four times.
        for (final name in <String>[
          'b_test.dart',
          'c_test.dart',
          'd_test.dart',
        ]) {
          File(p.join(root.path, 'test', name))
              .writeAsStringSync('void main() {}\n');
        }
        final harness = Harness();
        final code = await harness.run(root, <String>[
          '--min',
          '0',
          '--batch-size',
          '1',
          '--progress',
          'json',
        ]);
        expect(code, 0, reason: harness.reportText);
        final events = harness.report
            .where((line) => line.trimLeft().startsWith('{'))
            .map((line) => jsonDecode(line) as Map<String, Object?>)
            .toList();
        final batchPhaseStarts = events.where(
          (event) => event['phase'] == 'suite' && event['unit'] == 'batches',
        );
        expect(
          batchPhaseStarts,
          hasLength(1),
          reason:
              'the suite/batches phase opens once before the batch loop, '
              'not once per batch',
        );
      },
    );
  });

  group('fast and bounded coverage (#149)', () {
    test(
      'format_coverage receives the measured root, scoped packages and lib',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final harness = Harness();

        expect(await harness.run(root, <String>['--min', '50']), 0);
        final formatCall = harness.calls.singleWhere(
          (call) => call.contains('coverage:format_coverage'),
        );
        expect(formatCall, contains('--package=${root.absolute.path}'));
        expect(
          formatCall.any((argument) => argument.startsWith('--packages=')),
          isTrue,
        );
        expect(formatCall, contains('--report-on=lib'));

        // Custom --lib path is forwarded to --report-on.
        Directory(p.join(root.path, 'pkg', 'lib')).createSync(recursive: true);
        File(p.join(root.path, 'pkg', 'lib', 'x.dart'))
            .writeAsStringSync('int x() => 1;\n');
        final custom = Harness(lcovText: '');
        expect(
          await custom.run(root, <String>['--lib', 'pkg/lib', '--min', '0']),
          0,
        );
        final customFormat = custom.calls.singleWhere(
          (call) => call.contains('coverage:format_coverage'),
        );
        expect(customFormat, contains('--package=${root.absolute.path}'));
        expect(customFormat, contains('--report-on=pkg/lib'));
        final customConfig = custom.formattedPackageConfigs.single;
        final customPackage =
            (customConfig['packages']! as List<Object?>).single!
                as Map<String, Object?>;
        // A measured tree outside lib/ is the package root the formatter
        // resolves package: URIs against; a hardcoded lib/ would map every
        // measured source to a path that does not exist and drop it.
        expect(customPackage['packageUri'], 'pkg/lib/');
        expect(
          Uri.parse(customPackage['rootUri']! as String)
              .resolve(customPackage['packageUri']! as String)
              .resolve('x.dart')
              .toFilePath(),
          p.join(root.path, 'pkg', 'lib', 'x.dart'),
        );
      },
    );

    test(
      'forwards --exclude-tags and --tags to dart and flutter test',
      () async {
        final dartRoot = fixturePackage();
        addTearDown(() => dartRoot.deleteSync(recursive: true));
        final dartHarness = Harness();

        expect(
          await dartHarness.run(dartRoot, <String>[
            '--min',
            '50',
            '--exclude-tags',
            'proof-chain,slow',
            '--exclude-tags',
            'integration',
            '--tags',
            'unit',
          ]),
          0,
        );
        final dartTestCall = dartHarness.calls.first;
        expect(
          dartTestCall,
          containsAllInOrder(<String>['--exclude-tags', 'proof-chain']),
        );
        expect(
          dartTestCall,
          containsAllInOrder(<String>['--exclude-tags', 'slow']),
        );
        expect(
          dartTestCall,
          containsAllInOrder(<String>['--exclude-tags', 'integration']),
        );
        expect(dartTestCall, containsAllInOrder(<String>['--tags', 'unit']));

        final flutterRoot = fixturePackage(flutter: true);
        addTearDown(() => flutterRoot.deleteSync(recursive: true));
        final flutterHarness = Harness();

        expect(
          await flutterHarness.run(flutterRoot, <String>[
            '--min',
            '50',
            '--exclude-tags',
            'golden',
            '--tags',
            'fast',
          ]),
          0,
        );
        final flutterTestCall = flutterHarness.calls.first;
        expect(
          flutterTestCall,
          containsAllInOrder(<String>['--exclude-tags', 'golden']),
        );
        expect(flutterTestCall, containsAllInOrder(<String>['--tags', 'fast']));
      },
    );

    test(
      'rejects blank entries in --exclude-tags and --tags with exit 2',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));

        for (final args in <List<String>>[
          <String>['--exclude-tags', ''],
          <String>['--exclude-tags', 'proof-chain,'],
          <String>['--tags', '  '],
        ]) {
          final harness = Harness();
          expect(await harness.run(root, args), 2, reason: args.join(' '));
          expect(harness.calls, isEmpty);
        }
      },
    );

    test(
      '--reuse-coverage cache key varies with --exclude-tags and --tags',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final cache = Directory.systemTemp.createTempSync('zci_tag_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));

        final seeded = Harness(cacheDir: cache);
        expect(
          await seeded.run(root, <String>[
            '--min',
            '50',
            '--exclude-tags',
            'proof-chain',
            '--reuse-coverage',
          ]),
          0,
        );
        expect(seeded.calls, isNotEmpty);

        final hit = Harness(cacheDir: cache);
        expect(
          await hit.run(root, <String>[
            '--min',
            '50',
            '--exclude-tags',
            'proof-chain',
            '--reuse-coverage',
          ]),
          0,
        );
        expect(hit.calls, isEmpty);

        final miss = Harness(cacheDir: cache);
        expect(
          await miss.run(root, <String>['--min', '50', '--reuse-coverage']),
          0,
        );
        expect(miss.calls, isNotEmpty);

        final missTags = Harness(cacheDir: cache);
        expect(
          await missTags.run(root, <String>[
            '--min',
            '50',
            '--exclude-tags',
            'proof-chain',
            '--tags',
            'unit',
            '--reuse-coverage',
          ]),
          0,
        );
        expect(missTags.calls, isNotEmpty);
      },
    );

    test(
      '--lcov-input grades an existing lcov without running suite or formatter',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final existing = File(p.join(root.path, 'existing.info'))
          ..writeAsStringSync(lcov(root));

        final passHarness = Harness();
        expect(
          await passHarness.run(root, <String>[
            '--lcov-input',
            'existing.info',
            '--min',
            '80',
            '--json',
          ]),
          0,
        );
        expect(passHarness.calls, isEmpty);
        expect(passHarness.json['passed'], isTrue);
        expect(passHarness.json['covered'], 5);
        expect(passHarness.json['lines'], 6);

        final failHarness = Harness();
        expect(
          await failHarness.run(root, <String>[
            '--lcov-input',
            existing.path,
            '--min',
            '100',
          ]),
          1,
        );
        expect(failHarness.calls, isEmpty);
      },
    );

    test(
      '--lcov-input exits 2 on missing file or combined with --batch-size',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        final existing = File(p.join(root.path, 'existing.info'))
          ..writeAsStringSync(lcov(root));

        final missing = Harness();
        expect(
          await missing.run(root, <String>['--lcov-input', 'nope.info']),
          2,
        );
        expect(missing.calls, isEmpty);

        final conflict = Harness();
        expect(
          await conflict.run(root, <String>[
            '--lcov-input',
            existing.path,
            '--batch-size',
            '2',
          ]),
          2,
        );
        expect(conflict.calls, isEmpty);
      },
    );

    test(
      '--lcov-input grades the host floor entry from --floor-file',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        File(p.join(root.path, 'existing.info')).writeAsStringSync(lcov(root));
        final floor = File(p.join(root.path, 'coverage-floor.txt'))
          ..writeAsStringSync('linux 80.0\ndarwin 99.0\n');

        // The fixture measures 5/6 = 83.33%, so the host entry decides.
        final passHarness = Harness(hostOs: 'linux');
        expect(
          await passHarness.run(root, <String>[
            '--lcov-input',
            'existing.info',
            '--floor-file',
            'coverage-floor.txt',
          ]),
          0,
        );
        expect(passHarness.calls, isEmpty);
        expect(passHarness.reportText, contains('required 80.0%'));

        floor.writeAsStringSync('linux 99.0\ndarwin 10.0\n');
        final failHarness = Harness(hostOs: 'linux');
        expect(
          await failHarness.run(root, <String>[
            '--lcov-input',
            'existing.info',
            '--floor-file',
            'coverage-floor.txt',
          ]),
          1,
        );
        expect(failHarness.reportText, contains('required 99.0%'));
      },
    );

    test('--lcov-input surfaces the floor entry it grades against', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'existing.info')).writeAsStringSync(lcov(root));
      File(p.join(root.path, 'coverage-floor.txt'))
          .writeAsStringSync('darwin 80.0\n');

      final harness = Harness(hostOs: 'linux');
      expect(
        await harness.run(root, <String>[
          '--lcov-input',
          'existing.info',
          '--floor-file',
          'coverage-floor.txt',
        ]),
        0,
      );
      expect(harness.reportText, contains('no entry for linux'));
      expect(harness.reportText, contains('(darwin)'));
    });

    test('--lcov-input applies exemptions like a measured run', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'existing.info')).writeAsStringSync(lcov(root));

      final defaulted = Harness();
      expect(
        await defaulted.run(root, <String>[
          '--lcov-input',
          'existing.info',
          '--min',
          '80',
          '--json',
        ]),
        0,
      );
      expect((defaulted.json['exempted']! as Map<String, Object?>)['lines'], 2);
      expect(
        defaulted.reportText,
        contains('2 exempted line(s) left out by policy'),
      );

      final strict = Harness();
      expect(
        await strict.run(root, <String>[
          '--lcov-input',
          'existing.info',
          '--no-exempt',
          '--min',
          '100',
        ]),
        1,
      );
      expect(strict.reportText, contains('lib/src/anchors.dart: 1/3 covered'));

      final globbed = Harness();
      expect(
        await globbed.run(root, <String>[
          '--lcov-input',
          'existing.info',
          '--exempt-file',
          'src/a.dart',
          '--min',
          '100',
        ]),
        0,
      );
      expect(globbed.reportText, contains('not measured by policy'));
      expect(globbed.reportText, contains('lib/src/a.dart'));
    });

    test('--lcov-input rejects a malformed report with exit 1', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'existing.info')).writeAsStringSync('DA:1,1\n');

      final harness = Harness();
      expect(
        await harness.run(root, <String>['--lcov-input', 'existing.info']),
        1,
      );
      expect(harness.calls, isEmpty);
      expect(harness.reportText, contains('coverage: FAIL'));
    });

    test('--batch-size validates integer >= 1', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));

      for (final value in <String>['0', '-2', 'abc']) {
        final harness = Harness();
        expect(
          await harness.run(root, <String>['--batch-size', value]),
          2,
          reason: '--batch-size $value',
        );
        expect(harness.calls, isEmpty);
      }
    });

    test('--batch-size refuses a custom dart_test.yaml filename instead of a subset', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'test', 'b_spec.dart'))
          .writeAsStringSync('void main() {}\n');
      File(p.join(root.path, 'dart_test.yaml'))
          .writeAsStringSync('filename: "*_spec.dart"\n');

      final harness = Harness();
      expect(await harness.run(root, <String>['--batch-size', '1']), 2);
      expect(harness.calls, isEmpty);
      expect(harness.reportText, contains('*_spec.dart'));
    });

    test('--batch-size follows dart_test.yaml include for filename', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'dart_test.yaml'))
          .writeAsStringSync('include: test_settings.yaml\n');
      File(p.join(root.path, 'test_settings.yaml'))
          .writeAsStringSync('filename: "test_*.dart"\n');

      final harness = Harness();
      expect(await harness.run(root, <String>['--batch-size', '1']), 2);
      expect(harness.calls, isEmpty);
      expect(harness.reportText, contains('test_*.dart'));
    });

    test('--batch-size accepts the default filename written out', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'dart_test.yaml'))
          .writeAsStringSync('filename: "*_test.dart"\n');

      final harness = Harness();
      expect(
        await harness.run(root, <String>['--batch-size', '2', '--min', '80']),
        0,
      );
      expect(harness.calls, isNotEmpty);
    });

    test('--batch-size reports an unreadable test directory', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      if (Process.runSync('id', <String>['-u']).stdout.toString().trim() ==
          '0') {
        // root ignores the permission bits, so there is nothing to assert.
        return;
      }
      final locked = Directory(p.join(root.path, 'test', 'locked'))
        ..createSync();
      Process.runSync('chmod', <String>['000', locked.path]);
      addTearDown(() => Process.runSync('chmod', <String>['755', locked.path]));

      final harness = Harness();
      expect(await harness.run(root, <String>['--batch-size', '1']), 2);
      expect(harness.calls, isEmpty);
      expect(harness.reportText, contains('cannot list'));
    });

    test('--batch-size chunks tests, isolates bootstrap, deletes raw dirs, and merges lcov', () async {
      final root = fixturePackage();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'test', 'b_test.dart'))
          .writeAsStringSync('void main() {}\n');
      File(p.join(root.path, 'test', 'c_test.dart'))
          .writeAsStringSync('void main() {}\n');
      final outLcov = p.join(root.path, 'merged.info');
      final abs = root.resolveSymbolicLinksSync();
      final aPath = p.join(abs, 'lib', 'src', 'a.dart');
      final bPath = p.join(abs, 'lib', 'src', 'b.dart');

      final rawDirsAtFormat = <String>[];
      final rawDirsExistAfterNextStart = <bool>[];
      final testInvocations = <List<String>>[];
      final report = <String>[];
      final emitted = <String>[];
      final cache = Directory.systemTemp.createTempSync('zci_batch_cache_');
      addTearDown(() => cache.deleteSync(recursive: true));
      var batchIndex = 0;

      final code =
          await CoverageCommand(
            root: root.path,
            makeCacheDir: () => cache,
            makeWorkdir: () =>
                Directory.systemTemp.createTempSync('zci_batch_work_'),
            report: report.add,
            emit: emitted.add,
            runProcess: (executable, argv, directory) async {
              if (executable == 'dart' && argv.first == 'test') {
                if (rawDirsAtFormat.isNotEmpty) {
                  rawDirsExistAfterNextStart.add(
                    Directory(rawDirsAtFormat.last).existsSync(),
                  );
                }
                testInvocations.add(argv);
                final covDir = argv
                    .firstWhere((a) => a.startsWith('--coverage='))
                    .substring('--coverage='.length);
                Directory(covDir).createSync(recursive: true);
                File(p.join(covDir, 'hit.vm.json')).writeAsStringSync(
                  rawHitMap(<Object?>[
                    <String, Object?>{
                      'source': 'package:demo/src/a.dart',
                      'hits': <Object?>[1, 1],
                    },
                    <String, Object?>{
                      'source': 'package:coverage/src/hitmap.dart',
                      'hits': <Object?>[1, 1],
                    },
                  ]),
                );
                return ProcessResult(0, 0, '', '');
              }
              if (executable == 'dart' &&
                  argv.contains('coverage:format_coverage')) {
                final inDir = argv
                    .firstWhere((a) => a.startsWith('--in='))
                    .substring('--in='.length);
                final out = argv
                    .firstWhere((a) => a.startsWith('--out='))
                    .substring('--out='.length);
                rawDirsAtFormat.add(inDir);
                expect(argv, contains('--package=${root.absolute.path}'));
                expect(argv.any((a) => a.startsWith('--packages=')), isTrue);
                expect(argv, contains('--report-on=lib'));
                batchIndex += 1;
                final content = switch (batchIndex) {
                  1 => 'SF:$aPath\nDA:1,1\nDA:2,0\nDA:3,0\nend_of_record\n',
                  2 => 'SF:$aPath\nDA:1,0\nDA:2,2\nDA:3,0\nend_of_record\n',
                  _ =>
                    'SF:$aPath\nDA:1,0\nDA:2,0\nDA:3,1\nend_of_record\n'
                        'SF:$bPath\nDA:1,1\nDA:2,1\nend_of_record\n',
                };
                File(out)
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync(content);
                return ProcessResult(0, 0, '', '');
              }
              return ProcessResult(2, 64, '', 'unexpected command');
            },
          ).run(<String>[
            '--min',
            '100',
            '--batch-size',
            '2',
            '--lcov',
            outLcov,
            '--json',
          ]);

      expect(code, 0, reason: report.join('\n'));
      expect(testInvocations, hasLength(3));
      expect(
        testInvocations[0].sublist(testInvocations[0].length - 2),
        <String>['test/a_test.dart', 'test/b_test.dart'],
      );
      expect(testInvocations[1].last, 'test/c_test.dart');
      expect(
        testInvocations[2].last,
        endsWith('_zci_coverage_bootstrap_test.dart'),
      );
      expect(rawDirsExistAfterNextStart, everyElement(isFalse));
      final json = jsonDecode(emitted.single) as Map<String, Object?>;
      expect(json['covered'], 5);
      expect(json['lines'], 5);
      expect(File(outLcov).existsSync(), isTrue);
      expect(File(outLcov).readAsStringSync(), contains('DA:2,2'));
    });

    test(
      '--batch-size stops at the first red batch and returns exit 3',
      () async {
        final root = fixturePackage();
        addTearDown(() => root.deleteSync(recursive: true));
        File(p.join(root.path, 'test', 'b_test.dart'))
            .writeAsStringSync('void main() {}\n');
        var testCalls = 0;
        final report = <String>[];

        final code = await CoverageCommand(
          root: root.path,
          makeWorkdir: () =>
              Directory.systemTemp.createTempSync('zci_batch_red_'),
          report: report.add,
          runProcess: (executable, argv, directory) async {
            if (argv.first == 'test') {
              testCalls += 1;
              return ProcessResult(
                0,
                1,
                '00:01 +0 -1: test/a_test.dart: boom [E]\n',
                '',
              );
            }
            return ProcessResult(2, 64, '', 'should not format');
          },
        ).run(<String>['--min', '100', '--batch-size', '1']);

        expect(code, 3);
        expect(testCalls, 1);
        expect(report.join('\n'), contains('test/a_test.dart: boom'));
      },
    );

    test('--batch-size merges flutter batches including coverage/lcov.info fallback', () async {
      final root = fixturePackage(flutter: true);
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'test', 'b_test.dart'))
          .writeAsStringSync('void main() {}\n');
      final abs = root.resolveSymbolicLinksSync();
      final aPath = p.join(abs, 'lib', 'src', 'a.dart');
      var call = 0;
      final emitted = <String>[];

      final code =
          await CoverageCommand(
            root: root.path,
            makeWorkdir: () =>
                Directory.systemTemp.createTempSync('zci_fbatch_'),
            report: (_) {},
            emit: emitted.add,
            runProcess: (executable, argv, directory) async {
              expect(executable, 'flutter');
              call += 1;
              if (call == 1) {
                // Simulate older Flutter writing into checkout coverage/lcov.info.
                File(p.join(root.path, 'coverage', 'lcov.info'))
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync(
                    'SF:$aPath\nDA:1,1\nDA:2,0\nend_of_record\n',
                  );
              } else {
                final out = argv[argv.indexOf('--coverage-path') + 1];
                File(out)
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync(
                    'SF:$aPath\nDA:1,0\nDA:2,1\nend_of_record\n',
                  );
              }
              return ProcessResult(0, 0, '', '');
            },
          ).run(<String>[
            '--min',
            '100',
            '--batch-size',
            '2',
            '--lcov',
            'coverage/lcov.info',
            '--json',
          ]);

      expect(code, 0);
      expect(call, 2);
      final requested = File(p.join(root.path, 'coverage', 'lcov.info'));
      expect(requested.existsSync(), isTrue);
      expect(requested.readAsStringSync(), contains('DA:2,1'));
      final json = jsonDecode(emitted.single) as Map<String, Object?>;
      expect(json['covered'], 2);
      expect(json['lines'], 2);
    });

    test('a later Flutter batch cannot reuse the previous batch report', () async {
      final root = fixturePackage(flutter: true);
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'test', 'b_test.dart'))
          .writeAsStringSync('void main() {}\n');
      final abs = root.resolveSymbolicLinksSync();
      final aPath = p.join(abs, 'lib', 'src', 'a.dart');
      File(p.join(root.path, 'coverage', 'lcov.info'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('stale before the run\n');
      var call = 0;
      final report = <String>[];

      final code = await CoverageCommand(
        root: root.path,
        makeWorkdir: () => Directory.systemTemp.createTempSync('zci_fbatch_'),
        report: report.add,
        runProcess: (executable, argv, directory) async {
          expect(executable, 'flutter');
          call += 1;
          if (call == 1) {
            File(p.join(root.path, 'coverage', 'lcov.info'))
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('SF:$aPath\nDA:1,1\nDA:2,0\nend_of_record\n');
          }
          // The second and bootstrap batches model an SDK that writes no new
          // report. Their output must not be filled from batch one's leftover.
          return ProcessResult(0, 0, '', '');
        },
      ).run(<String>['--min', '0', '--batch-size', '2']);

      expect(code, 2, reason: report.join('\n'));
      expect(call, 2);
      expect(report.join('\n'), contains('wrote no coverage/lcov.info'));
    });
  });

  group('coverage resolver package scope (#165)', () {
    test('the formatter receives only the measured package config', () async {
      final harness = Harness();
      File(p.join(root.path, '.dart_tool', 'package_config.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'configVersion': 2,
            'packages': <Object?>[
              <String, Object?>{
                'name': 'demo',
                'rootUri': root.uri.toString(),
                'packageUri': 'lib/',
                'languageVersion': '3.8',
              },
              <String, Object?>{
                'name': 'unrelated_dependency',
                'rootUri': Directory.systemTemp.uri.toString(),
                'packageUri': 'lib/',
                'languageVersion': '3.8',
              },
            ],
          }),
        );

      expect(await harness.run(root, <String>['--min', '0']), 0);
      final formatCall = harness.calls.singleWhere(
        (call) => call.contains('coverage:format_coverage'),
      );
      expect(formatCall, contains('--package=${root.absolute.path}'));
      expect(
        formatCall.any((argument) => argument.startsWith('--packages=')),
        isTrue,
        reason: 'the formatter must receive an explicit scoped package map',
      );
      expect(harness.formattedPackageConfigs, hasLength(1));
      final config = harness.formattedPackageConfigs.single;
      final packages = config['packages']! as List<Object?>;
      expect(packages, hasLength(1));
      final measured = packages.single! as Map<String, Object?>;
      expect(measured['name'], 'demo');
      expect(measured['rootUri'], root.absolute.uri.toString());
      expect(measured['packageUri'], 'lib/');
      expect(config.toString(), isNot(contains('unrelated_dependency')));
    });

    test(
      'consumer package JSON is not parsed to build the scoped map',
      () async {
        File(p.join(root.path, '.dart_tool', 'package_config.json'))
            .writeAsStringSync('{not json');

        expect(await harness.run(root, <String>['--min', '0']), 0);
        final measured =
            (harness.formattedPackageConfigs.single['packages']!
                        as List<Object?>)
                    .single!
                as Map<String, Object?>;
        expect(measured['name'], 'demo');
        expect(measured['rootUri'], root.absolute.uri.toString());
        expect(measured['packageUri'], 'lib/');
      },
    );
  });

  group('dependency hit maps are filtered before parsing (#160)', () {
    test('a dependency raw hit map never reaches format_coverage', () async {
      final target = fileSource(root, 'lib/src/a.dart');
      final harness = Harness(
        rawHitMaps: <String, String>{
          'test/a_test.dart.vm.json': rawHitMap(<Object?>[
            <String, Object?>{
              'source': target,
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'package:coverage/src/hitmap.dart',
              'hits': <Object?>[2, 1],
            },
            <String, Object?>{
              'source': 'package:demo/src/b.dart',
              'hits': <Object?>[3, 1],
            },
          ]),
        },
      );

      expect(await harness.run(root, <String>['--min', '0']), 0);
      expect(harness.formattedSources, contains(target));
      expect(harness.formattedSources, contains('package:demo/src/b.dart'));
      expect(
        harness.formattedSources,
        isNot(contains('package:coverage/src/hitmap.dart')),
        reason: 'the dependency hit map must be excluded before parsing',
      );
    });

    test('keeps only scripts inside the measured library', () async {
      final targetFile = fileSource(root, 'lib/src/a.dart');
      final testFile = fileSource(root, 'test/a_test.dart');
      final harness = Harness(
        rawHitMaps: <String, String>{
          'test/a_test.dart.vm.json': rawHitMap(<Object?>[
            <String, Object?>{
              'source': targetFile,
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'package:demo/demo.dart',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'package:demo_extra/x.dart',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'package:coverage/src/hitmap.dart',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'dart:core',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'http://example.com/x.dart',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'junk',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'http://[::1',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': testFile,
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 42,
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'hits': <Object?>[1, 1],
            },
            'not a map',
          ]),
          'test/skipped.vm.json': '{}',
          'test/list.vm.json': '[]',
          'test/unshaped.vm.json': jsonEncode(<String, Object?>{
            'type': 'CodeCoverage',
            'coverage': 42,
          }),
          'test/malformed.vm.json': '{not json',
          'test/notes.json': rawHitMap(<Object?>[
            <String, Object?>{
              'source': 'package:coverage/x.dart',
              'hits': <Object?>[1, 1],
            },
          ]),
        },
      );

      expect(await harness.run(root, <String>['--min', '0']), 0);
      expect(
        harness.formattedSources,
        containsAll(<String>[targetFile, 'package:demo/demo.dart']),
      );
      for (final dropped in <String>[
        'package:demo_extra/x.dart',
        'package:coverage/src/hitmap.dart',
        'dart:core',
        'http://example.com/x.dart',
        'junk',
        'http://[::1',
        testFile,
      ]) {
        expect(
          harness.formattedSources,
          isNot(contains(dropped)),
          reason: dropped,
        );
      }
      // Documents the filter cannot classify pass through for the formatter
      // to report, and a non-vm.json file is never rewritten.
      expect(harness.formattedRaw['test/skipped.vm.json'], '{}');
      expect(harness.formattedRaw['test/list.vm.json'], '[]');
      expect(harness.formattedRaw['test/malformed.vm.json'], '{not json');
      expect(
        harness.formattedRaw['test/unshaped.vm.json'],
        contains('"coverage":42'),
      );
      expect(
        harness.formattedRaw['test/notes.json'],
        contains('package:coverage/x.dart'),
      );
    });

    test(
      'the folded bootstrap hit map is measured, not filtered away',
      () async {
        final harness = Harness(
          bootstrapRaw: rawHitMap(<Object?>[
            <String, Object?>{
              'source': 'package:demo/demo.dart',
              'hits': <Object?>[1, 1],
            },
            <String, Object?>{
              'source': 'package:coverage/src/hitmap.dart',
              'hits': <Object?>[1, 1],
            },
          ]),
        );

        expect(await harness.run(root, <String>['--min', '0']), 0);
        expect(harness.formattedSources, contains('package:demo/demo.dart'));
        expect(
          harness.formattedSources,
          isNot(contains('package:coverage/src/hitmap.dart')),
        );
      },
    );

    test(
      'a root reached through a symlink keeps its measured entries',
      () async {
        final linkDir = Directory.systemTemp.createTempSync('zci_cov_link_');
        final link = Link(p.join(linkDir.path, 'pkg'))..createSync(root.path);
        addTearDown(() {
          if (link.existsSync()) link.deleteSync();
          linkDir.deleteSync(recursive: true);
        });
        final throughLink = Uri.file(p.join(link.path, 'lib', 'src', 'a.dart'))
            .toString();
        final throughReal = Uri.file(
          p.join(root.resolveSymbolicLinksSync(), 'lib', 'src', 'a.dart'),
        ).toString();
        final harness = Harness(
          rawHitMaps: <String, String>{
            'test/a_test.dart.vm.json': rawHitMap(<Object?>[
              <String, Object?>{
                'source': throughLink,
                'hits': <Object?>[1, 1],
              },
              <String, Object?>{
                'source': throughReal,
                'hits': <Object?>[1, 1],
              },
            ]),
          },
        );

        expect(
          await harness.run(Directory(link.path), <String>['--min', '0']),
          0,
        );
        expect(
          harness.formattedSources,
          containsAll(<String>[throughLink, throughReal]),
        );
      },
    );

    test('an unreadable raw hit map does not fail the run', () async {
      final harness = Harness(
        rawHitMaps: <String, String>{
          'test/locked.vm.json': rawHitMap(<Object?>[
            <String, Object?>{
              'source': 'package:demo/src/b.dart',
              'hits': <Object?>[1, 1],
            },
          ]),
        },
        afterRawWrite: (coverage) {
          Process.runSync('chmod', <String>[
            '000',
            p.join(coverage, 'test', 'locked.vm.json'),
          ]);
        },
      );

      expect(await harness.run(root, <String>['--min', '0']), 0);
      expect(harness.formattedRaw['test/locked.vm.json'], '<unreadable>');
    });
  });
}
