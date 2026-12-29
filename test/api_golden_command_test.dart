import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'help_texts.dart';

/// The committed golden: a package section with a method, an enum constant and
/// a cross-package annotation, over the resolved environment/dependencies
/// blocks api_summary opens with.
const String apiGolden = '''environment:
  sdk: ^3.11.0
dependencies:
  zuraffa_flutter: ^8.0.0-dev.40
executables:
  zci: local_ci
package:example/example.dart:
  class Greeter:
    Greeter greet (method: String Function(String))
    constant red (enum constant: Color)
  package:zorphy_annotation/src/archetype_bases.dart (^3.9.1):
    ArchetypeBase archetypeBase (getter: ArchetypeBase)''';

const String greetLine = '    Greeter greet (method: String Function(String))';
const String redLine = '    constant red (enum constant: Color)';

/// A family bump: no declaration moves, only resolved versions.
String bumped(String golden) => golden
    .replaceAll('^8.0.0-dev.40', '^8.0.0-dev.45')
    .replaceAll('^3.9.1', '^3.9.5');

/// A fixture package on disk plus a recorded api_summary process, so every
/// verdict below is asserted without resolving the package or running the
/// real analyzer.
class Harness {
  Harness({
    String? fresh,
    this.exit = 0,
    this.writesOutput = true,
    this.processOutput = 'process stdout',
    this.processError = 'process stderr',
  }) : fresh = fresh ?? apiGolden;

  /// What the api_summary process writes: the package's current API.
  final String fresh;
  final int exit;

  /// When false the process "succeeds" but writes no summary.
  final bool writesOutput;
  final String processOutput;
  final String processError;

  final List<List<String>> calls = <List<String>>[];
  final List<String> report = <String>[];

  String get reportText => report.join('\n');

  List<String> get invocation => calls.single;

  Future<int> run(String rootPath, List<String> arguments) => ApiGoldenCommand(
    root: rootPath,
    runProcess: (executable, argv, directory) async {
      calls.add(<String>[executable, ...argv, '@$directory']);
      if (writesOutput) {
        final output = argv.indexOf('--output');
        if (output >= 0) {
          File(argv[output + 1]).writeAsStringSync(fresh);
        } else if (argv.contains('--write')) {
          File(p.join(directory, 'api.txt')).writeAsStringSync(fresh);
        }
      }
      return ProcessResult(0, exit, processOutput, processError);
    },
    report: report.add,
  ).run(arguments);
}

void main() {
  /// The shared tail of every stale-golden verdict: the exact FAIL header
  /// (path and flavour) and the exact fix hint.
  void expectStaleFailure(Harness harness, String rootPath, {String? flavour}) {
    expect(
      harness.report.first,
      'api-golden: FAIL ${p.join(rootPath, 'api.txt')} '
      '(${flavour ?? 'normalized contract'})',
    );
    expect(
      harness.report.last,
      'api-golden: regenerate with `zci api-golden write`',
    );
  }

  group('normalizeApiGolden', () {
    test('drops environment and dependencies, keeps every other block', () {
      expect(normalizeApiGolden(apiGolden), '''executables:
  zci: local_ci
package:example/example.dart:
  class Greeter:
$greetLine
$redLine
  package:zorphy_annotation/src/archetype_bases.dart (^<resolved>):
    ArchetypeBase archetypeBase (getter: ArchetypeBase)''');
    });

    test('rewrites every resolved annotation on one line', () {
      expect(
        normalizeApiGolden('  a (^1.0.0) b (^2.0.0-dev.3)'),
        '  a (^<resolved>) b (^<resolved>)',
      );
    });

    test('a caret annotation needs a version to count', () {
      expect(normalizeApiGolden('  a (^3)'), '  a (^<resolved>)');
      expect(normalizeApiGolden('  a (^)'), '  a (^)');
    });

    test('leaves a caret that is not a resolved annotation alone', () {
      expect(
        normalizeApiGolden("  a (function: String Function({String x = '^1'})"),
        "  a (function: String Function({String x = '^1'})",
      );
    });

    test('a blank line inside a dropped block is dropped with it', () {
      expect(
        normalizeApiGolden('environment:\n  sdk: ^3.0.0\n\nexecutables:\n'),
        'executables:\n',
      );
    });

    test('preserves the blank separator after a dependencies block', () {
      expect(
        normalizeApiGolden(
          'environment:\n  sdk: ^3.0.0\n'
          'dependencies:\n  foo: ^1.0.0\n\nexecutables:\n',
        ),
        '\nexecutables:\n',
      );
    });

    test(
      'an interior blank in the dependencies block does not leak later lines',
      () {
        expect(
          normalizeApiGolden(
            'environment:\n  sdk: ^3.0.0\n'
            'dependencies:\n  foo: ^1.0.0\n\n  bar: ^2.0.0\n'
            '\nexecutables:\n',
          ),
          '\nexecutables:\n',
        );
      },
    );

    test('normalizes non-caret dependency constraints like caret ones', () {
      final golden = '''
environment:
  sdk: ^3.0.0
dependencies:
  foo: >=3.8.0 <4.0.0
package:example/example.dart:
  class Greeter (>=3.9.0 <4.0.0):
    Greeter greet (method: String Function(String))
  anyPkg (any):
    Any any (getter: Any)
  exactPkg (1.2.3):
    Exact exact (getter: Exact)
  gitPkg ({git: 'https://example.com/x.git'}):
    Git git (getter: Git)''';
      final fresh = golden
          .replaceAll('>=3.9.0 <4.0.0', '>=3.10.0 <4.0.0')
          .replaceAll('^3.0.0', '^3.0.1');
      expect(
        apiGoldenDiff(normalizeApiGolden(golden), normalizeApiGolden(fresh)),
        isEmpty,
      );
      expect(
        normalizeApiGolden(golden),
        contains('class Greeter (^<resolved>):'),
      );
      expect(normalizeApiGolden(golden), contains('anyPkg (^<resolved>):'));
      expect(normalizeApiGolden(golden), contains('exactPkg (^<resolved>):'));
      expect(normalizeApiGolden(golden), contains('gitPkg (^<resolved>):'));
    });

    test('does not modify Dart signatures or record types', () {
      const golden = '''
  String greet(int count)
  makePair ({int a})
  take ({int a, String b})
''';
      expect(normalizeApiGolden(golden), golden);
    });
  });

  group('apiGoldenDiff', () {
    test('pairs lines by multiplicity', () {
      expect(apiGoldenDiff('a\na\nb', 'a\nc'), <String>['- a', '- b', '+ c']);
    });

    test('a trailing newline is not a difference', () {
      expect(apiGoldenDiff('a\n\n', 'a'), isEmpty);
    });

    test('a pure reorder yields no isolated lines', () {
      expect(apiGoldenDiff('a\nb', 'b\na'), isEmpty);
    });
  });

  group('check', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('zci_api_golden_test_');
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: example\n');
      File(p.join(root.path, 'api.txt')).writeAsStringSync(apiGolden);
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('a version-only bump passes the normalized compare', () async {
      final harness = Harness(fresh: bumped(apiGolden));
      expect(await harness.run(root.path, <String>['check']), 0);
      expect(harness.report, <String>[
        'api-golden: OK ${p.join(root.path, 'api.txt')}',
        'api-golden: only resolved-version lines differ; --strict pins them',
      ]);
    });

    test('an identical golden passes without the version note', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check']), 0);
      expect(harness.report, <String>[
        'api-golden: OK ${p.join(root.path, 'api.txt')}',
      ]);
    });

    test('--normalize is the explicit spelling of the default', () async {
      final harness = Harness(fresh: bumped(apiGolden));
      expect(await harness.run(root.path, <String>['check', '--normalize']), 0);
    });

    test('--no-normalize is the raw compare, like --strict', () async {
      final harness = Harness(fresh: bumped(apiGolden));
      expect(
        await harness.run(root.path, <String>['check', '--no-normalize']),
        1,
      );
      expectStaleFailure(harness, root.path, flavour: 'strict');
    });

    test(
      '--strict pins the resolved graph and flags the version bump',
      () async {
        final harness = Harness(fresh: bumped(apiGolden));
        expect(await harness.run(root.path, <String>['check', '--strict']), 1);
        expectStaleFailure(harness, root.path, flavour: 'strict');
        expect(
          harness.reportText,
          contains('-   zuraffa_flutter: ^8.0.0-dev.40'),
        );
        expect(
          harness.reportText,
          contains('+   zuraffa_flutter: ^8.0.0-dev.45'),
        );
        expect(harness.reportText, contains('(^3.9.1)'));
        expect(harness.reportText, contains('(^3.9.5)'));
      },
    );

    test('a renamed method fails, naming both declarations', () async {
      final harness = Harness(fresh: apiGolden.replaceAll('greet', 'welcome'));
      expect(await harness.run(root.path, <String>['check']), 1);
      expectStaleFailure(harness, root.path);
      expect(harness.reportText, contains('- $greetLine'));
      expect(
        harness.reportText,
        contains('+ ${greetLine.replaceAll('greet', 'welcome')}'),
      );
    });

    test('a changed return type fails, naming the line', () async {
      final harness = Harness(
        fresh: apiGolden.replaceAll(
          'String Function(String)',
          'int Function(String)',
        ),
      );
      expect(await harness.run(root.path, <String>['check']), 1);
      expectStaleFailure(harness, root.path);
      expect(harness.reportText, contains('- $greetLine'));
      expect(
        harness.reportText,
        contains(
          '+ ${greetLine.replaceAll('String Function', 'int Function')}',
        ),
      );
    });

    test('an added public class fails, naming it', () async {
      final harness = Harness(
        fresh:
            '$apiGolden\n  class Extra:\n    Extra extra (constructor: Extra Function())',
      );
      expect(await harness.run(root.path, <String>['check']), 1);
      expectStaleFailure(harness, root.path);
      expect(harness.reportText, contains('+   class Extra:'));
    });

    test('an added enum constant fails, naming it', () async {
      final harness = Harness(
        fresh: apiGolden.replaceAll(
          redLine,
          '$redLine\n    constant blue (enum constant: Color)',
        ),
      );
      expect(await harness.run(root.path, <String>['check']), 1);
      expectStaleFailure(harness, root.path);
      expect(
        harness.reportText,
        contains('+     constant blue (enum constant: Color)'),
      );
    });

    test('a pure reorder fails as a reorder, not as isolated lines', () async {
      final harness = Harness(
        fresh: apiGolden.replaceAll(
          '$greetLine\n$redLine',
          '$redLine\n$greetLine',
        ),
      );
      expect(await harness.run(root.path, <String>['check']), 1);
      expectStaleFailure(harness, root.path);
      expect(harness.reportText, contains('different order'));
      expect(harness.reportText, isNot(contains('+ ')));
    });

    test('an api_summary failure is reported with its output', () async {
      final harness = Harness(exit: 1);
      expect(await harness.run(root.path, <String>['check']), 1);
      expect(harness.report.first, 'api-golden: api_summary failed (exit 1)');
      expect(harness.reportText, contains('  process stdout'));
      expect(harness.reportText, contains('  process stderr'));
    });

    test('a silent api_summary failure quotes nothing', () async {
      final harness = Harness(exit: 1, processOutput: '', processError: '');
      expect(await harness.run(root.path, <String>['check']), 1);
      expect(harness.report, <String>[
        'api-golden: api_summary failed (exit 1)',
      ]);
    });

    test('a process that writes no summary fails', () async {
      final harness = Harness(writesOutput: false);
      expect(await harness.run(root.path, <String>['check']), 1);
      expect(
        harness.report.single,
        startsWith('api-golden: api_summary wrote no summary to '),
      );
    });

    test('a missing api.txt is a usage error', () async {
      File(p.join(root.path, 'api.txt')).deleteSync();
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check']), 2);
      expect(
        harness.report.single,
        'api-golden: no api.txt golden under ${root.path} — run '
        '`zci api-golden write` first',
      );
    });

    test('a missing pubspec.yaml is a usage error', () async {
      File(p.join(root.path, 'pubspec.yaml')).deleteSync();
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check']), 2);
      expect(
        harness.report.single,
        'api-golden: no pubspec.yaml under ${root.path}',
      );
    });

    test('--package-path resolves against the root', () async {
      final nested = Directory(p.join(root.path, 'sub'))..createSync();
      File(p.join(nested.path, 'pubspec.yaml'))
          .writeAsStringSync('name: example\n');
      File(p.join(nested.path, 'api.txt')).writeAsStringSync(apiGolden);
      final harness = Harness();
      expect(
        await harness.run(root.path, <String>[
          'check',
          '--package-path',
          'sub',
        ]),
        0,
      );
      // The executable resolves from the invocation root (the vendored
      // zuraffa_ci:api_summary, or a standalone api_summary), and names the
      // package.
      expect(harness.invocation.last, '@${root.path}');
      expect(harness.invocation, contains('--package-path'));
      expect(harness.invocation, contains(nested.path));
    });

    test('--package-path is normalized before it is used', () async {
      final nested = Directory(p.join(root.path, 'sub'))..createSync();
      File(p.join(nested.path, 'pubspec.yaml'))
          .writeAsStringSync('name: example\n');
      File(p.join(nested.path, 'api.txt')).writeAsStringSync(apiGolden);
      final harness = Harness();
      expect(
        await harness.run(root.path, <String>[
          'check',
          '--package-path',
          'sub/../sub',
        ]),
        0,
      );
      expect(harness.invocation, contains(nested.path));
      expect(harness.invocation.any((arg) => arg.contains('..')), isFalse);
    });

    test('a relative root resolves to an absolute package path', () async {
      final harness = Harness();
      final relativeRoot = p.relative(root.path);
      expect(await harness.run(relativeRoot, <String>['check']), 0);
      // The package path api_summary is pointed at is absolute even when the
      // invocation root is relative.
      expect(harness.invocation, contains(root.path));
    });

    test('--allow-non-public-types is refused: the generation path runs no '
        'type-exposure validation to waive', () async {
      // api_summary accepts the flag only with --check; this command always
      // generates with --output, and generation never validates type
      // exposure, so forwarding it could only ever fail.
      final harness = Harness();
      expect(
        await harness.run(root.path, <String>[
          'check',
          '--allow-non-public-types',
        ]),
        2,
      );
      expect(harness.calls, isEmpty);
      expect(
        harness.report.single,
        startsWith(
          'api-golden: Could not find an option named '
          '"--allow-non-public-types".\n',
        ),
      );
    });

    test('the committed golden is never written by check', () async {
      await Harness(fresh: bumped(apiGolden)).run(root.path, <String>['check']);
      expect(File(p.join(root.path, 'api.txt')).readAsStringSync(), apiGolden);
    });

    test('the temp workdir is removed', () async {
      Set<String> workdirs() => Directory.systemTemp
          .listSync()
          .map((entry) => entry.path)
          .where((path) => p.basename(path).startsWith('zci_api_golden_'))
          .toSet();
      final before = workdirs();
      await Harness().run(root.path, <String>['check']);
      expect(workdirs(), before);
    });

    test('--help prints the usage', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check', '--help']), 0);
      expect(harness.report.single, apiGoldenHelp);
    });

    test('an unknown flag is a usage error', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check', '--nope']), 2);
      expect(
        harness.report.single,
        startsWith('api-golden: Could not find an option named "--nope".\n'),
      );
    });

    test('an extra positional argument is a usage error', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['check', 'extra-arg']), 2);
      expect(
        harness.report.single,
        'api-golden: unexpected argument(s): extra-arg',
      );
    });

    test('--normalize with --strict is a usage error', () async {
      final harness = Harness();
      expect(
        await harness.run(root.path, <String>[
          'check',
          '--normalize',
          '--strict',
        ]),
        2,
      );
      expect(
        harness.report.single,
        'api-golden: --normalize and --strict are alternatives',
      );
    });
  });

  group('write', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('zci_api_golden_test_');
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: example\n');
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('regenerates the golden through api_summary --write', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write']), 0);
      expect(harness.invocation, contains('--package-path'));
      expect(harness.invocation, contains('--write'));
      expect(
        harness.report.single,
        'api-golden: wrote ${p.join(root.path, 'api.txt')}',
      );
    });

    test('a missing pubspec.yaml is a usage error', () async {
      File(p.join(root.path, 'pubspec.yaml')).deleteSync();
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write']), 2);
      expect(
        harness.report.single,
        'api-golden: no pubspec.yaml under ${root.path}',
      );
    });

    test('an api_summary failure is reported with its output', () async {
      final harness = Harness(exit: 1);
      expect(await harness.run(root.path, <String>['write']), 1);
      expect(harness.report.first, 'api-golden: api_summary failed (exit 1)');
      expect(harness.reportText, contains('  process stderr'));
    });

    test('an unknown flag is a usage error', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write', '--nope']), 2);
      expect(
        harness.report.single,
        startsWith('api-golden: Could not find an option named "--nope".\n'),
      );
    });

    test('an extra positional argument is a usage error', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write', 'extra-arg']), 2);
      expect(
        harness.report.single,
        'api-golden: unexpected argument(s): extra-arg',
      );
    });

    test('--help prints the usage', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write', '-h']), 0);
      expect(harness.report.single, apiGoldenHelp);
    });
  });

  group('dispatch', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('zci_api_golden_test_');
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('no subcommand prints the usage and exits 2', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>[]), 2);
      expect(harness.report.single, apiGoldenHelp);
    });

    test('an unknown subcommand is a usage error', () async {
      final harness = Harness();
      expect(await harness.run(root.path, <String>['nope']), 2);
      expect(
        harness.report.single,
        'api-golden: unknown subcommand "nope"\n\n$apiGoldenHelp',
      );
    });

    test('--help, -h and help each print the usage and exit 0', () async {
      for (final spelling in <String>['--help', '-h', 'help']) {
        final harness = Harness();
        expect(await harness.run(root.path, <String>[spelling]), 0);
        expect(harness.report.single, apiGoldenHelp);
      }
    });
  });

  group('api_summary executable resolution', () {
    late Directory root;

    /// Writes [root]/.dart_tool/package_config.json naming [packages], the
    /// way `dart run` resolves executables from the invocation root.
    void writePackageConfig(List<String> packages) {
      final dotDartTool = Directory(p.join(root.path, '.dart_tool'))
        ..createSync();
      File(p.join(dotDartTool.path, 'package_config.json')).writeAsStringSync(
        jsonEncode({
          'packages': [
            for (final name in packages)
              {
                'name': name,
                'rootUri': '../',
                'packageUri': 'lib/',
                'languageVersion': '3.0',
              },
          ],
        }),
      );
    }

    setUp(() {
      root = Directory.systemTemp.createTempSync('zci_api_golden_test_');
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: example\n');
      File(p.join(root.path, 'api.txt')).writeAsStringSync(apiGolden);
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('invokes the vendored zuraffa_ci:api_summary when the root provides '
        'zuraffa_ci', () async {
      writePackageConfig(['zuraffa_ci']);
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write']), 0);
      expect(harness.calls.single[2], 'zuraffa_ci:api_summary');
    });

    test('invokes the standalone api_summary when the root provides only '
        'api_summary', () async {
      writePackageConfig(['api_summary']);
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write']), 0);
      expect(harness.calls.single[2], 'api_summary');
    });

    test('prefers zuraffa_ci when the root provides both', () async {
      writePackageConfig(['api_summary', 'zuraffa_ci']);
      final harness = Harness();
      expect(await harness.run(root.path, <String>['write']), 0);
      expect(harness.calls.single[2], 'zuraffa_ci:api_summary');
    });

    test(
      'falls back to api_summary when the root carries no package config',
      () async {
        final harness = Harness();
        expect(await harness.run(root.path, <String>['write']), 0);
        expect(harness.calls.single[2], 'api_summary');
      },
    );

    test(
      'a corrupt package_config.json falls back cleanly instead of throwing',
      () async {
        final dotDartTool = Directory(p.join(root.path, '.dart_tool'))
          ..createSync();
        File(p.join(dotDartTool.path, 'package_config.json'))
            .writeAsStringSync('{ this is not json');
        final harness = Harness();
        expect(await harness.run(root.path, <String>['write']), 0);
        expect(harness.calls.single[2], 'api_summary');
      },
    );

    test(
      'a package_config.json with a non-list packages falls back cleanly',
      () async {
        final dotDartTool = Directory(p.join(root.path, '.dart_tool'))
          ..createSync();
        File(p.join(dotDartTool.path, 'package_config.json'))
            .writeAsStringSync(jsonEncode({'packages': 'not a list'}));
        final harness = Harness();
        expect(await harness.run(root.path, <String>['write']), 0);
        expect(harness.calls.single[2], 'api_summary');
      },
    );
  });
}
