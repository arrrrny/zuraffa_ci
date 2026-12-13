import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void write(String root, String relative, String content) {
  final file = File(p.join(root, relative));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}

void main() {
  late Directory root;
  late List<String> lines;

  ManifestCheck check() => ManifestCheck(root: root.path, emit: lines.add);

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_manifest_');
    lines = <String>[];
  });

  tearDown(() => root.deleteSync(recursive: true));

  String output() => lines.join('\n');

  group('profile matrix and dependency rules', () {
    test('a clean tree passes every profile', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'lib/demo.dart', 'int answer() => 42;\n');

      for (final profile in ManifestCheck.profiles) {
        expect(await check().run(<String>['--profile', profile]), 0,
            reason: profile);
      }
    });

    test(
        'ecosystem-dart rejects zuraffa, get_it, provider and flutter_test '
        'in production dependencies', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^1.0.0
  get_it: ^7.0.0
  provider: ^6.0.0
  flutter_test:
    sdk: flutter
''');

      expect(await check().run(<String>['--profile', 'ecosystem-dart']), 1);
      expect(output(), contains('zuraffa_core'));
      expect(output(), contains('get_it'));
      expect(output(), contains('provider'));
      expect(output(), contains('flutter_test'));
    });

    test('ecosystem-flutter applies the same dependency rules', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  get_it: ^7.0.0
''');

      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 1);
      expect(output(), contains('get_it'));
    });

    test('flutter_test is fine in dev_dependencies', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dev_dependencies:
  flutter_test:
    sdk: flutter
''');

      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 0);
    });

    test('kernel and app do not apply the ecosystem dependency bans', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^1.0.0
  get_it: ^7.0.0
''');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
      expect(await check().run(<String>['--profile', 'app']), 0);
    });

    test('a dependency that appears twice is reported once per pubspec',
        () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  get_it: ^7.0.0
''');
      write(root.path, 'packages/a/pubspec.yaml', '''
name: a
dependencies:
  get_it: ^7.0.0
''');

      expect(await check().run(<String>['--profile', 'ecosystem-dart']), 1);
      final getItLines =
          lines.where((line) => line.contains("'get_it'")).length;
      expect(getItLines, 2);
    });
  });

  group('federated version lockstep', () {
    test('differing versions across workspace members fail', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/a
  - packages/b
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: b\nversion: 1.1.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('1.0.0'));
      expect(output(), contains('1.1.0'));
      expect(output(), contains(p.join('packages', 'b', 'pubspec.yaml')));
    });

    test('an internal constraint that excludes the member version fails',
        () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/a
dependencies:
  a: ^2.0.0
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('^2.0.0'));
      expect(output(), contains('a'));
    });

    test('a consistent constraint passes', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/a
dependencies:
  a: ^1.0.0
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });
  });

  group('zorphy .g.dart ban and v7 symbol guard', () {
    test('a @Zorphy file with a part .g.dart directive fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/entity.dart', '''
@Zorphy()
class Entity {}
part 'entity.g.dart';
''');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('entity.dart'));
      expect(output(), contains('.g.dart'));
    });

    test('a part .g.dart without @Zorphy is not the zorphy generated file',
        () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/other.dart', '''
class Other {}
part 'other.g.dart';
''');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });

    test('banned v7 and DI symbols fail', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/a.dart', "import 'package:get_it/get_it.dart';\n");
      write(root.path, 'lib/b.dart', 'final token = CancelToken();\n');
      write(root.path, 'lib/c.dart', 'final params = QueryParams();\n');
      write(root.path, 'lib/d.dart', 'final ok = Result.success(1);\n');
      write(root.path, 'lib/e.dart', 'final bad = Result.failure(err);\n');
      write(root.path, 'lib/f.dart', 'final e = UnauthorizedFailure();\n');
      write(root.path, 'lib/g.dart', 'final locator = GetIt.instance;\n');

      expect(await check().run(<String>['--profile', 'app']), 1);
      for (final name in <String>[
        'package:get_it',
        'CancelToken',
        'QueryParams',
        'Result.success',
        'Result.failure',
        'UnauthorizedFailure',
        'GetIt.instance',
      ]) {
        expect(output(), contains(name), reason: name);
      }
    });

    test('substrings of unrelated identifiers are not banned symbols',
        () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/a.dart', 'final ok = ApiResult.success(1);\n');
      write(root.path, 'lib/b.dart', 'final token = MyCancelToken();\n');
      write(root.path, 'lib/c.dart', 'final params = SearchQueryParams();\n');
      write(root.path, 'lib/d.dart', 'final cancel = CancellationToken();\n');

      expect(await check().run(<String>['--profile', 'app']), 0,
          reason: output());
    });

    test('an unreadable source file does not abort the scan', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/a.dart', 'final token = CancelToken();\n');
      File(p.join(root.path, 'lib', 'binary.dart'))
          .writeAsBytesSync(<int>[0xff, 0xfe, 0x00]);

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('a clean lib passes', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/a.dart', 'int answer() => 42;\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });
  });

  group('proof.v2 header skew', () {
    test('a header naming a different zuraffa_core version fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec.lock', '''
packages:
  zuraffa_core:
    dependency: "direct main"
    description:
      name: zuraffa_core
      url: "https://pub.dev"
    source: hosted
    version: "1.2.3"
''');
      write(root.path, 'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@1.2.2\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('1.2.2'));
      expect(output(), contains('1.2.3'));
    });

    test('a matching header passes', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec.lock', '''
packages:
  zuraffa_core:
    version: "1.2.3"
''');
      write(root.path, 'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@1.2.3\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });

    test('a header with no resolved zuraffa_core fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec.lock', 'packages: {}\n');
      write(root.path, 'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@1.2.3\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
    });
  });

  group('usage', () {
    test('an unknown profile is a usage error', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      expect(await check().run(<String>['--profile', 'nope']), 2);
    });

    test('a missing profile is a usage error', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      expect(await check().run(<String>[]), 2);
    });
  });

  test('this package keeps zero package:analyzer dependency', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, isNot(contains('analyzer')));
  });

  test('the scanner is clean on its own source', () async {
    final local = <String>[];
    final self = ManifestCheck(root: Directory.current.path, emit: local.add);
    expect(await self.run(<String>['--profile', 'kernel']), 0,
        reason: local.join('\n'));
  });

  group('emitted verdict lines', () {
    test('a clean tree emits the OK line', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      expect(await check().run(<String>['--profile', 'kernel']), 0);
      expect(lines, <String>['manifest-check[kernel]: OK']);
    });

    test('a failing tree emits the count then each violation', () async {
      write(root.path, 'pubspec.yaml',
          'name: demo\ndependencies:\n  get_it: ^7.0.0\n');
      expect(await check().run(<String>['--profile', 'ecosystem-dart']), 1);
      expect(lines.first, 'manifest-check[ecosystem-dart]: 1 violation(s)');
      expect(lines[1], contains("'get_it' - "));
    });
  });

  group('CLI surface', () {
    Future<ProcessResult> runCli(List<String> arguments) => Process.run(
          Platform.resolvedExecutable,
          <String>['run', 'bin/local_ci.dart', ...arguments],
        );

    test('--help prints the usage text', () async {
      final result = await runCli(<String>['manifest-check', '--help']);
      final out = result.stdout.toString();

      expect(result.exitCode, 0);
      expect(out, contains('Usage: zci manifest-check --profile'));
      expect(out, contains('Scans every pubspec.yaml and lib/ source'));
      expect(out, contains('YAML + text matching'));
      expect(out, contains('kernel             lockstep, zorphy/.g.dart'));
      expect(out, contains('ecosystem-dart     kernel + banned'));
      expect(out, contains('ecosystem-flutter  kernel + banned'));
    });

    test('a missing profile writes the error and the usage to stderr',
        () async {
      final result = await runCli(<String>['manifest-check']);
      final err = result.stderr.toString();

      expect(result.exitCode, 2);
      expect(err, contains('manifest-check: --profile is required'));
      expect(err, contains('Usage: zci manifest-check --profile'));
    });

    test('a malformed argument names the bad option on stderr', () async {
      final result = await runCli(<String>['manifest-check', '--bogus']);

      expect(result.exitCode, 2);
      expect(result.stderr.toString(), contains('manifest-check:'));
      expect(result.stderr.toString(), contains('bogus'));
    });
  });

  test('check() rejects a profile outside the matrix', () {
    expect(
      () => check().check('nope'),
      throwsA(isA<ArgumentError>()
          .having((error) => error.name, 'name', 'profile')
          .having((error) => error.invalidValue, 'invalidValue', 'nope')
          .having((error) => error.message, 'message', 'unknown profile')),
    );
  });

  group('scan boundaries', () {
    test('dot and build directories are not scanned', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/.hidden/a.dart', 'final t = CancelToken();\n');
      write(root.path, 'lib/build/b.dart', 'final t = CancelToken();\n');
      write(root.path, 'lib/ok.dart', 'int answer() => 42;\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0,
          reason: output());
    });
  });

  group('version lockstep edge cases', () {
    test('the root version is the reference even when outvoted', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 9.9.9
workspace:
  - packages/a
  - packages/b
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: b\nversion: 1.0.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains("with '9.9.9'"));
      expect(output(), isNot(contains("with '1.0.0'")));
    });

    test('with no root version the most common version wins', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
workspace:
  - packages/a
  - packages/b
  - packages/c
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: b\nversion: 1.0.0\n');
      write(root.path, 'packages/c/pubspec.yaml', 'name: c\nversion: 2.0.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains("with '1.0.0'"));
      expect(output(), contains('packages/c/pubspec.yaml'));
      expect(output(), isNot(contains('packages/a/pubspec.yaml')));
    });

    test('two unparseable versions compare as text', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec.lock', '''
packages:
  zuraffa_core:
    version: "not-a-version"
''');
      write(root.path, 'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@not-a-version\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0,
          reason: output());
    });
  });

  group('failure paths that must not be skipped', () {
    test('the get_it ban names the sanctioned wiring', () async {
      write(root.path, 'pubspec.yaml',
          'name: demo\ndependencies:\n  get_it: ^7.0.0\n');

      expect(await check().run(<String>['--profile', 'ecosystem-dart']), 1);
      expect(
        output(),
        contains(
          'get_it is banned; wire dependencies via compile-time '
          'AppCompositionFactory and ZfaModule',
        ),
      );
    });

    test('an unreadable pubspec is a violation, not a skip', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'packages/a/pubspec.yaml', 'name: [unclosed\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('packages/a/pubspec.yaml'));
      expect(output(), contains('not readable YAML'));
    });

    test('an unparseable internal constraint is a named violation', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/a
  - packages/b
''');
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\nversion: 1.0.0\n');
      write(root.path, 'packages/b/pubspec.yaml',
          'name: b\nversion: 1.0.0\ndependencies:\n  a: not-a-constraint\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(),
          contains("unparseable constraint 'not-a-constraint' on internal"));
    });

    test('an unparseable member version is not a constraint target', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: not-a-version
workspace:
  - packages/a
  - packages/b
''');
      write(root.path, 'packages/a/pubspec.yaml',
          'name: a\nversion: not-a-version\n');
      write(root.path, 'packages/b/pubspec.yaml',
          'name: b\nversion: not-a-version\ndependencies:\n  a: ^1.0.0\n');

      expect(await check().run(<String>['--profile', 'kernel']), 0,
          reason: output());
    });
  });
}
