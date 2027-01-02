import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

// This test is the scanner's own data: it must name what it bans.
// zci-manifest-check: ignore-file
void write(String root, String relative, String content) {
  final file = File(p.join(root, relative));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}

void main() {
  late Directory root;
  late List<String> lines;

  ManifestCheck check({
    http.Client? client,
    Duration liveProbeTimeout = const Duration(seconds: 10),
  }) => ManifestCheck(
    root: root.path,
    client: client,
    emit: lines.add,
    liveProbeTimeout: liveProbeTimeout,
  );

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
        expect(
          await check().run(<String>['--profile', profile]),
          0,
          reason: profile,
        );
      }
    });

    test('ecosystem-dart rejects zuraffa, get_it, provider and flutter_test '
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
      expect(
        output(),
        contains(
          'get_it is banned; wire dependencies via compile-time '
          'AppCompositionFactory and ZfaModule',
        ),
      );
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

    test('zuraffa_flutter may declare flutter_test in production '
        'dependencies', () async {
      write(root.path, 'pubspec.yaml', '''
name: zuraffa_flutter
dependencies:
  flutter_test:
    sdk: flutter
''');

      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 0);
    });

    test('a non-family package still fails on flutter_test in production '
        'dependencies', () async {
      write(root.path, 'pubspec.yaml', '''
name: zuraffa_ui_testing
dependencies:
  flutter_test:
    sdk: flutter
''');

      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 1);
    });

    test('kernel does not apply the dependency bans', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^1.0.0
  get_it: ^7.0.0
''');

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });

    test('app allows zuraffa but applies its own legacy bans', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^1.0.0
''');
      expect(await check().run(<String>['--profile', 'app']), 0);

      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^1.0.0
  get_it: ^7.0.0
''');
      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(output(), contains('get_it'));
    });

    test(
      'a dependency that appears twice is reported once per pubspec',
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
        final getItLines = lines
            .where((line) => line.contains("'get_it'"))
            .length;
        expect(getItLines, 2);
      },
    );

    test('a zuraffa-family facade may depend on the zuraffa umbrella, a '
        'consumer may not', () async {
      // zuraffa_flutter is a Layer-3 family member that legitimately
      // depends on the zuraffa umbrella (lib/ imports package:zuraffa);
      // the zuraffa_core substitution rule must not hold it.
      write(root.path, 'pubspec.yaml', '''
name: zuraffa_flutter
version: 8.0.0-dev.66
description: Layer 3 runtime facade generated from zuraffa_core by zuraffa_codegen.
dependencies:
  zuraffa: ^8.0.0-dev.66
''');
      for (final profile in <String>['ecosystem-flutter', 'federated-plugin']) {
        expect(
          await check().run(<String>['--profile', profile]),
          0,
          reason: '$profile: ${output()}',
        );
      }

      // A consumer outside the zuraffa family is still held to the
      // zuraffa_core substitution.
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependencies:
  zuraffa: ^1.0.0
''');
      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 1);
      expect(output(), contains('zuraffa_core'));
    });

    test('a package with no name is not a zuraffa-family member', () async {
      write(root.path, 'pubspec.yaml', '''
version: 1.0.0
dependencies:
  zuraffa: ^1.0.0
''');
      expect(await check().run(<String>['--profile', 'ecosystem-flutter']), 1);
      expect(output(), contains('zuraffa_core'));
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

    test(
      'an internal constraint that excludes the member version fails',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/a
dependencies:
  a: ^2.0.0
''');
        write(
          root.path,
          'packages/a/pubspec.yaml',
          'name: a\nversion: 1.0.0\n',
        );

        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(output(), contains('^2.0.0'));
        expect(output(), contains('a'));
      },
    );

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
      const zorphyMarker = '@Zorphy';
      write(root.path, 'lib/entity.dart', '''
$zorphyMarker()
class Entity {}
part 'entity.g.dart';
''');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('entity.dart'));
      expect(output(), contains('.g.dart'));
    });

    test(
      'a part .g.dart without @Zorphy is not the zorphy generated file',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'lib/other.dart', '''
class Other {}
part 'other.g.dart';
''');

        expect(await check().run(<String>['--profile', 'kernel']), 0);
      },
    );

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

    test(
      'substrings of unrelated identifiers are not banned symbols',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'lib/a.dart', 'final ok = ApiResult.success(1);\n');
        write(root.path, 'lib/b.dart', 'final token = MyCancelToken();\n');
        write(root.path, 'lib/c.dart', 'final params = SearchQueryParams();\n');
        write(root.path, 'lib/d.dart', 'final cancel = CancellationToken();\n');

        expect(
          await check().run(<String>['--profile', 'app']),
          0,
          reason: output(),
        );
      },
    );

    test(
      'a banned symbol in a comment is not a violation, in code it is',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        // Generated-code explanatory comments, as in zuraffa_flutter's
        // zfa_scope.dart: the file names what it does not use, and has no
        // such import.
        write(
          root.path,
          'lib/generated.dart',
          '// Built with no package:provider or package:get_it dependency.\n'
              '/* likewise no GetIt.instance or CancelToken here */\n'
              'library;\n',
        );
        expect(
          await check().run(<String>['--profile', 'kernel']),
          0,
          reason: output(),
        );

        // The same symbols in real code are still violations.
        write(root.path, 'lib/real.dart', 'final token = CancelToken();\n');
        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(output(), contains('CancelToken'));
      },
    );

    test('a // inside a string literal is not a comment and does not hide '
        'code after it', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      // The URL's // must not start a comment that erases the CancelToken
      // after it on the same line.
      write(
        root.path,
        'lib/url.dart',
        "final u = 'https://example.com/a.dart'; final t = CancelToken();\n",
      );
      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('a block comment between tokens does not join them into a banned '
        'symbol', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/joined.dart',
        'final x = Cancel/* CancelToken */Token();\n',
      );
      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
    });

    test('a // inside a triple-quoted string is not a comment and does not '
        'hide code after it', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/triple.dart',
        "final s = '''https://example.com/a.dart''';"
            ' final t = CancelToken();\n',
      );
      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('an escaped quote inside a string does not terminate it early and '
        'hide code after it', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/escaped.dart',
        "final s = 'it\\'s // ok'; final t = CancelToken();\n",
      );
      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('the reported #285 scenario passes under federated-plugin: a '
        'zuraffa_flutter-shaped facade with an explanatory comment in '
        'generated code', () async {
      write(root.path, 'pubspec.yaml', '''
name: zuraffa_flutter
version: 8.0.0-dev.66
description: Layer 3 runtime facade generated from zuraffa_core by zuraffa_codegen.
dependencies:
  flutter:
    sdk: flutter
  zuraffa: ^8.0.0-dev.66
''');
      write(
        root.path,
        'lib/src/bridges/zfa_scope.dart',
        '// Generated by zuraffa_codegen. Bridges with no package:provider or '
            'package:get_it dependency.\n'
            'library;\n',
      );
      expect(
        await check().run(<String>['--profile', 'federated-plugin']),
        0,
        reason: output(),
      );
    });

    test('a banned symbol in a line comment is not a violation', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/a.dart',
        '// do not import package:get_it/get_it.dart here\n'
            'void wire() {}\n',
      );

      expect(
        await check().run(<String>['--profile', 'app']),
        0,
        reason: output(),
      );
    });

    test('a banned symbol in a block comment is not a violation', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/a.dart',
        '/* The old code used package:provider; this file never did. */\n'
            'void wire() {}\n',
      );

      expect(
        await check().run(<String>['--profile', 'app']),
        0,
        reason: output(),
      );
    });

    test(
      'a banned symbol in code still fails once comments are stripped',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(
          root.path,
          'lib/a.dart',
          '// package:get_it is banned in this repo\n'
              "import 'package:get_it/get_it.dart';\n",
        );

        expect(await check().run(<String>['--profile', 'app']), 1);
        expect(output(), contains('package:get_it'));
      },
    );

    test('a // or /* inside a string literal is not a comment', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/a.dart',
        "const url = 'https://example.com/a?b=c';\n"
            "const block = '/* not a comment */';\n"
            'final token = CancelToken();\n',
      );

      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('a banned symbol on the same line as a string with // or /* is '
        'still flagged', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/a.dart',
        "final url = 'https://example.com/a?b=c'; "
            'final token = CancelToken();\n'
            "final block = '/* not a comment */'; "
            'final params = QueryParams();\n',
      );

      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(output(), contains('CancelToken'));
      expect(output(), contains('QueryParams'));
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
      write(
        root.path,
        'lib/gen.dart',
        '// proof.v2 | abc123 | source:zuraffa'
            '_core@1.2.2\n',
      );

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
      write(
        root.path,
        'lib/gen.dart',
        '// proof.v2 | abc123 | source:zuraffa'
            '_core@1.2.3\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });

    test('a header with no resolved zuraffa_core fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec.lock', 'packages: {}\n');
      write(
        root.path,
        'lib/gen.dart',
        '// proof.v2 | abc123 | source:zuraffa'
            '_core@1.2.3\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 1);
    });

    test(
      'a root package self-header passes via the root pubspec.yaml',
      () async {
        // A root package is never in its own pubspec.lock (pub design), so a
        // proof.v2 self-header on the root package must resolve from the root
        // pubspec.yaml instead of being flagged as unresolved.
        write(
          root.path,
          'pubspec.yaml',
          'name: zuraffa_core\nversion: 1.2.3\n',
        );
        write(root.path, 'pubspec.lock', 'packages: {}\n');
        write(
          root.path,
          'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa'
              '_core@1.2.3\n',
        );

        expect(await check().run(<String>['--profile', 'kernel']), 0);
      },
    );

    test(
      'a root package self-header with a stale version still fails',
      () async {
        write(
          root.path,
          'pubspec.yaml',
          'name: zuraffa_core\nversion: 1.2.3\n',
        );
        write(root.path, 'pubspec.lock', 'packages: {}\n');
        write(
          root.path,
          'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa'
              '_core@1.2.2\n',
        );

        expect(await check().run(<String>['--profile', 'kernel']), 1);
      },
    );

    test(
      'a pubspec.lock change between checks is observed in the same process',
      () async {
        // The resolved zuraffa_core version must not be cached across checks:
        // a pubspec.lock rewrite in one process is visible to the next check,
        // so a bumped lock plus a bumped proof.v2 header stays clean.
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'pubspec.lock', '''
packages:
  zuraffa_core:
    version: "1.2.3"
''');
        write(
          root.path,
          'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@1.2.3\n',
        );

        expect(await check().run(<String>['--profile', 'kernel']), 0);

        // Same process, same lock path, new version: the second check must
        // re-read the lock and agree with the bumped header.
        write(root.path, 'pubspec.lock', '''
packages:
  zuraffa_core:
    version: "1.2.4"
''');
        write(
          root.path,
          'lib/gen.dart',
          '// proof.v2 | abc123 | source:zuraffa_core@1.2.4\n',
        );

        expect(
          await check().run(<String>['--profile', 'kernel']),
          0,
          reason: output(),
        );
      },
    );
  });

  group('non-app zorphy_annotation floor and dependency_overrides', () {
    const nonAppProfiles = <String>[
      'kernel',
      'ecosystem-dart',
      'ecosystem-flutter',
    ];

    for (final pin in <String>[
      '>=3.6.1 <3.7.0',
      '3.6.2',
      '^3.7.0',
      '<3.8.0',
      'invalid',
    ]) {
      test('zorphy_annotation "$pin" fails every non-app profile', () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation: "$pin"
''');

        for (final profile in nonAppProfiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            1,
            reason: profile,
          );
          expect(output(), contains('zorphy_annotation'), reason: profile);
        }
        lines.clear();
        expect(await check().run(<String>['--profile', 'app']), 0);
      });
    }

    for (final pin in <String>['^3.8.0', '^3.8.2', '>=3.8.2 <4.0.0']) {
      test('zorphy_annotation "$pin" is clean under every profile', () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation: "$pin"
''');

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: '$profile: ${output()}',
          );
        }
      });
    }

    test(
      'a stale zorphy_annotation pin names the floor it must allow',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation: "3.6.2"
''');

        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(
          output(),
          contains(
            'must allow >=3.8.0 - a stale emergency pin blocks solver '
            'alignment',
          ),
        );
      },
    );

    test('a readable pubspec_overrides.yaml override is reported under its '
        'own path', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zikzak_core: ^1.0.0
''');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('remove committed dependency_overrides'));
      expect(output(), contains('pubspec_overrides.yaml'));
    });

    test('an unreadable pubspec_overrides.yaml is a violation', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'pubspec_overrides.yaml',
        'dependency_overrides: [unclosed\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('pubspec_overrides.yaml'));
      expect(output(), contains('not readable YAML'));
    });

    test(
      'an unparseable zorphy_annotation constraint is named as such',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation: "invalid"
''');

        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(output(), contains('unparseable'));
      },
    );

    test('a non-version zorphy_annotation entry is not a constraint', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation:
    path: ../zorphy_annotation
''');

      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
    });

    test(
      'a committed dependency_overrides block that is a bare version override '
      'passes every profile (it cannot reach the registry)',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zorphy_annotation: 3.6.2
''');

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: profile,
          );
          expect(
            output(),
            isNot(contains('zuzu-override-of-pubdev-package')),
            reason: profile,
          );
        }
      },
    );

    test(
      'an app may still override a package that is not pub.dev-only',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependency_overrides:
  zikzak_core:
    path: ../zikzak_core
''');

        expect(
          await check().run(<String>['--profile', 'app']),
          0,
          reason: output(),
        );
      },
    );

    test(
      'dependency_overrides is reported with the pubspec that carries it',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'packages/a/pubspec.yaml', '''
name: a
dependency_overrides:
  get_it: ^7.0.0
''');

        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(output(), contains(p.join('packages', 'a', 'pubspec.yaml')));
      },
    );

    test('empty or absent dependency_overrides is clean', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependency_overrides: {}
''');

      for (final profile in ManifestCheck.profiles) {
        lines.clear();
        expect(
          await check().run(<String>['--profile', profile]),
          0,
          reason: '$profile: ${output()}',
        );
      }
    });

    test(
      'a map-form zorphy_annotation pin is checked through its version',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation:
    hosted: https://pub.dev
    version: 3.6.2
''');

        expect(await check().run(<String>['--profile', 'kernel']), 1);
        expect(output(), contains('zorphy_annotation'));
        expect(output(), contains('3.6.2'));
      },
    );

    test(
      'a clean map-form zorphy_annotation pin passes every profile',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation:
    hosted: https://pub.dev
    version: ^3.8.0
''');

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: '$profile: ${output()}',
          );
        }
      },
    );

    test(
      'a committed pubspec_overrides.yaml bare override of a pub.dev-only '
      'package passes every profile (it cannot reach the registry)',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zorphy_annotation: 3.6.2
''');

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: profile,
          );
          expect(
            output(),
            isNot(contains('zuzu-override-of-pubdev-package')),
            reason: profile,
          );
        }
      },
    );

    test('an empty pubspec_overrides.yaml override is clean', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec_overrides.yaml', 'dependency_overrides: {}\n');

      for (final profile in nonAppProfiles) {
        lines.clear();
        expect(
          await check().run(<String>['--profile', profile]),
          0,
          reason: '$profile: ${output()}',
        );
      }
    });
  });

  group('pubspec_overrides.yaml is repository content only', () {
    void git(List<String> arguments) {
      final result = Process.runSync(
        'git',
        arguments,
        workingDirectory: root.path,
      );
      expect(result.exitCode, 0, reason: 'git ${arguments.join(' ')}');
    }

    // An untracked or git-ignored overrides file is the machine-local sibling
    // resolution a fleet checkout uses; it is not repository content and must
    // not fail the check (issue #77).
    const localOverrides = '''
dependency_overrides:
  zikzak_core:
    path: ../zikzak_core
  zorphy_annotation: 3.6.2
''';

    test(
      'an untracked pubspec_overrides.yaml is ignored by every profile',
      () async {
        git(<String>['init', '-q']);
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'pubspec_overrides.yaml', localOverrides);

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: '$profile: ${output()}',
          );
        }
      },
    );

    test(
      'a git-ignored pubspec_overrides.yaml is ignored by every profile',
      () async {
        git(<String>['init', '-q']);
        write(root.path, '.gitignore', 'pubspec_overrides.yaml\n');
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'pubspec_overrides.yaml', localOverrides);

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: '$profile: ${output()}',
          );
        }
      },
    );

    test('a staged pubspec_overrides.yaml is still checked', () async {
      git(<String>['init', '-q']);
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zikzak_core:
    path: ../zikzak_core
''');
      git(<String>['add', '--', 'pubspec_overrides.yaml']);

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('remove committed dependency_overrides'));
      expect(output(), contains('pubspec_overrides.yaml'));
    });

    test(
      'a staged pubspec_overrides.yaml bare override is not a registry split',
      () async {
        git(<String>['init', '-q']);
        write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
        write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zorphy_annotation: 3.6.2
''');
        git(<String>['add', '--', 'pubspec_overrides.yaml']);

        expect(
          await check().run(<String>['--profile', 'kernel']),
          0,
          reason: output(),
        );
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );

    test(
      'without git on PATH the local overrides file is still checked',
      () async {
        // No git to answer "is it tracked?" - the check stays strict rather
        // than silently dropping a possibly committed overrides file. The
        // empty directory states that premise directly: nothing, git
        // included, can be found on this PATH.
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'pubspec_overrides.yaml', localOverrides);
        final noGit = Directory(p.join(root.path, 'empty-bin'))..createSync();
        final dart = Platform.resolvedExecutable;
        final result = await Process.run(
          dart,
          <String>[
            'run',
            p.join(Directory.current.path, 'bin', 'local_ci.dart'),
            'manifest-check',
            '--profile',
            'kernel',
          ],
          workingDirectory: root.path,
          environment: <String, String>{
            'PATH': noGit.path,
            'HOME': Platform.environment['HOME'] ?? '',
          },
        );

        expect(
          result.exitCode,
          1,
          reason: 'stdout: ${result.stdout}\nstderr: ${result.stderr}',
        );
        expect('${result.stdout}', contains('dependency_overrides'));
      },
    );
  });

  group('registry law', () {
    const zuzu = 'https://pub.zuzu.dev';

    Future<int> runRegistry(
      String profile, {
      String? registry,
      List<String> extra = const <String>[],
    }) => check().run(<String>[
      '--profile',
      profile,
      if (registry != null) ...<String>['--registry', registry],
      ...extra,
    ]);

    test('a name hosted on pub.zuzu.dev must declare publish_to', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\nversion: 1.0.0\n');
      write(root.path, 'registry.yaml', 'pub_zuzu_dev:\n  - zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
      expect(output(), contains('dual-host-drift'));
      expect(output(), contains('zikzak_core'));
      expect(output(), contains('publish_to: $zuzu'));
    });

    test('the same name with publish_to passes', () async {
      write(root.path, 'pubspec.yaml', '''
name: zikzak_core
version: 1.0.0
publish_to: $zuzu
''');
      write(root.path, 'registry.yaml', 'pub_zuzu_dev:\n  - zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        0,
        reason: output(),
      );
    });

    test('a trailing slash on publish_to is the same host', () async {
      write(root.path, 'pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu/
''');
      write(root.path, 'registry.yaml', 'pub_zuzu_dev:\n  - zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        0,
        reason: output(),
      );
    });

    test('a pub.dev-only package must not publish to pub.zuzu.dev', () async {
      write(root.path, 'pubspec.yaml', '''
name: zorphy_annotation
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 1);
      expect(output(), contains('dual-host-drift'));
      expect(
        output(),
        contains(
          "pub.dev-only package 'zorphy_annotation' must not declare "
          'publish_to',
        ),
      );
    });

    test('a pub.dev-only name on the catalogue is named as such', () async {
      write(root.path, 'pubspec.yaml', 'name: zorphy_annotation\n');
      write(
        root.path,
        'registry.yaml',
        'pub_zuzu_dev:\n  - zorphy_annotation\n',
      );

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
      expect(
        output(),
        contains(
          "registry rule 'dual-host-drift': pub.dev-only package "
          "'zorphy_annotation' must not exist on $zuzu",
        ),
      );
    });

    test('a pub.dev-only package may publish to pub.dev', () async {
      write(root.path, 'pubspec.yaml', '''
name: zuraffa_core
publish_to: https://pub.dev
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test(
      'a pub.zuzu.dev-hosted dependency of a pub.dev-only package fails',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa_core:
    hosted: $zuzu
    version: ^1.0.0
''');

        expect(await runRegistry('kernel'), 1);
        expect(output(), contains('zuzu-override-of-pubdev-package'));
        expect(
          output(),
          contains("pub.dev-only package 'zuraffa_core' is hosted on"),
        );
      },
    );

    test('the hosted map form is read through url', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation:
    hosted:
      name: zorphy_annotation
      url: $zuzu
    version: ^3.8.0
''');

      expect(await runRegistry('kernel'), 1);
      expect(output(), contains('zorphy_annotation'));
    });

    test('the private dws packages are consumed from pub.zuzu.dev', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  dws_contract:
    hosted: $zuzu
    version: ^8.0.0-dev.6
  dart_web_scraper:
    hosted: $zuzu
    version: ^8.0.0-dev.6
  dws_testing:
    hosted: $zuzu
    version: ^8.0.0-dev.6
''');

      expect(await runRegistry('app'), 0, reason: output());
    });

    test(
      'a pub.zuzu.dev-hosted dependency of a private package is fine',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    hosted: $zuzu
    version: ^1.0.0
''');

        expect(await runRegistry('kernel'), 0, reason: output());
      },
    );

    test('a bare dependency_overrides entry of a pub.dev-only package passes in app', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zorphy_annotation: 3.8.2
''');

      expect(await runRegistry('app'), 0, reason: output());
      expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
    });

    test('a bare pubspec_overrides.yaml override of a pub.dev-only package '
        'passes in app', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zuraffa_core: ^1.0.0
''');

      expect(await runRegistry('app'), 0, reason: output());
      expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
    });

    test('a pubspec without a name is skipped by the registry law', () async {
      write(root.path, 'pubspec.yaml', 'version: 1.0.0\npublish_to: $zuzu\n');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a dual-host private package may publish to pub.zuzu.dev', () async {
      for (final name in ManifestCheck.dualHostAllowedNames) {
        lines.clear();
        write(
          root.path,
          'packages/$name/pubspec.yaml',
          'name: $name\npublish_to: $zuzu\n',
        );
        expect(await runRegistry('kernel'), 0, reason: '$name: ${output()}');
      }
    });

    test('a dual-host name on the registry needs no publish_to', () async {
      write(root.path, 'pubspec.yaml', 'name: dart_curl\n');
      write(root.path, 'registry.yaml', '- dart_curl\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        0,
        reason: output(),
      );
    });

    test(
      'a dual-host package still consumes zuraffa* from pub.dev only',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: zuraffa_browser_core
publish_to: $zuzu
dependencies:
  zuraffa_core:
    hosted: $zuzu
    version: ^1.0.0
''');

        expect(await runRegistry('kernel'), 1);
        expect(output(), contains('zuzu-override-of-pubdev-package'));
        expect(output(), contains('zuraffa_core'));
      },
    );

    test(
      'a bare override of a pub.dev-only package passes even from a dual-host '
      'package (the override cannot reach the registry)',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: dart_web_scraper
version: 1.0.0
publish_to: $zuzu
dependency_overrides:
  zorphy_annotation: 3.8.2
''');

        expect(await runRegistry('app'), 0, reason: output());
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );

    test('depending on a dual-host package is not reverse leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  dart_curl: ^1.0.0
''');
      write(root.path, 'packages/dart_curl/pubspec.yaml', '''
name: dart_curl
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test(
      'a pub.dev package must not depend on a pub.zuzu.dev package',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core: ^1.0.0
''');
        write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

        expect(await runRegistry('kernel'), 1);
        expect(output(), contains('reverse-registry-leakage'));
        expect(output(), contains('zikzak_core'));
      },
    );

    test('a pub.zuzu.dev package may depend on another', () async {
      write(root.path, 'pubspec.yaml', '''
name: zikzak_app
publish_to: $zuzu
dependencies:
  zikzak_core: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('publish_to: none is not a pub.dev package', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
publish_to: none
dependencies:
  zikzak_core: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a path dependency is not reverse registry leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    path: packages/zikzak_core
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a path dependency carrying a version is not leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    path: packages/zikzak_core
    version: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a git dependency is not reverse registry leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    git: https://github.com/arrrrny/zikzak_core.git
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a git dependency carrying a version is not leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    git: https://github.com/arrrrny/zikzak_core.git
    version: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('an sdk dependency is not reverse registry leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    sdk: zikzak_core
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('an sdk dependency carrying a version is not leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    sdk: zikzak_core
    version: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('a hosted dependency is still reverse registry leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    hosted: $zuzu
    version: ^1.0.0
''');
      write(root.path, 'registry.yaml', '- zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
      expect(output(), contains('reverse-registry-leakage'));
    });

    test('a version dependency is still reverse registry leakage', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zikzak_core:
    version: ^1.0.0
''');
      write(root.path, 'registry.yaml', '- zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
      expect(output(), contains('reverse-registry-leakage'));
    });

    test(
      'a bare null dependency is registry-resolved (reverse-registry-leakage)',
      () async {
        // `private_pkg:` with no value is YAML null; pub resolves it as
        // `private_pkg: any` from the default registry, so it must count as
        // registry-resolved and trip the leak rule when the name is hosted on
        // pub.zuzu.dev.
        write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  private_pkg:
''');
        write(root.path, 'registry.yaml', '- private_pkg\n');

        expect(
          await runRegistry(
            'kernel',
            registry: p.join(root.path, 'registry.yaml'),
          ),
          1,
        );
        expect(output(), contains('reverse-registry-leakage'));
        expect(output(), contains('private_pkg'));
      },
    );

    test(
      'a pub.dev-only name in the catalogue is the reported drift',
      () async {
        write(root.path, 'pubspec.yaml', 'name: zorphy_annotation\n');
        write(root.path, 'registry.yaml', '- zorphy_annotation\n');

        expect(
          await runRegistry(
            'kernel',
            registry: p.join(root.path, 'registry.yaml'),
          ),
          1,
        );
        expect(output(), contains('must not exist on $zuzu'));
        expect(output(), isNot(contains('does not declare publish_to')));
      },
    );

    test(
      'a bare non-app override of a pub.dev-only package is not reported',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zorphy_annotation: 3.8.2
''');

        expect(await runRegistry('kernel'), 0, reason: output());
        final violations = lines
            .where((line) => line.startsWith('  '))
            .toList();
        expect(violations, isEmpty, reason: output());
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );

    test('a dev_dependency leak is reported', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dev_dependencies:
  zikzak_core: ^1.0.0
''');
      write(root.path, 'packages/zikzak_core/pubspec.yaml', '''
name: zikzak_core
publish_to: $zuzu
''');

      expect(await runRegistry('kernel'), 1);
      expect(output(), contains('reverse-registry-leakage'));
    });

    test('the registry snapshot may be a bare list', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      write(root.path, 'registry.yaml', '- zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
    });

    test('the registry path resolves against the scan root', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      write(root.path, 'registry.yaml', '- zikzak_core\n');

      expect(await runRegistry('kernel', registry: 'registry.yaml'), 1);
    });

    test('a registry file that is not a name list is a usage error', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'registry.yaml', 'foo: bar\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        2,
      );
    });

    test('a missing registry file is a usage error', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'missing.yaml'),
        ),
        2,
      );
    });

    test('the registry map may use packages:', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      write(root.path, 'registry.yaml', 'packages:\n  - zikzak_core\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        1,
      );
    });

    test('pub_zuzu_dev takes precedence over packages', () async {
      write(root.path, 'pubspec.yaml', 'name: other_pkg\n');
      write(root.path, 'registry.yaml', '''
pub_zuzu_dev:
  - zikzak_core
packages:
  - other_pkg
''');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        0,
        reason: output(),
      );
    });

    test('a registry entry that is not a name is a usage error', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'registry.yaml', '- 1\n');

      expect(
        await runRegistry(
          'kernel',
          registry: p.join(root.path, 'registry.yaml'),
        ),
        2,
      );
    });

    test('a hosted map without a url is not a registry override', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zorphy_annotation:
    hosted:
      name: zorphy_annotation
    version: ^3.8.0
''');

      expect(await runRegistry('kernel'), 0, reason: output());
    });

    test('check() accepts a known pub.zuzu.dev catalogue', () {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');

      final violations = check().check(
        'kernel',
        pubZuzuDevPackages: {'zikzak_core'},
      );

      expect(violations.single.message, contains('dual-host-drift'));
    });

    test('the pub.dev-only families are the zorphy/zuraffa prefixes', () {
      for (final name in <String>[
        'zorphy',
        'zorphy_annotation',
        'zuraffa',
        'zuraffa_core',
      ]) {
        expect(ManifestCheck.isPubDevExclusive(name), isTrue, reason: name);
      }
      // The private proprietary packages are hosted on pub.zuzu.dev by the
      // registry ruling (issue #25), never classified pub.dev-only.
      for (final name in <String>[
        'zikzak_core',
        'my_zorphy',
        'http',
        'dws_contract',
        'dart_web_scraper',
        'dws_testing',
      ]) {
        expect(ManifestCheck.isPubDevExclusive(name), isFalse, reason: name);
      }
      for (final name in ManifestCheck.dualHostAllowedNames) {
        expect(ManifestCheck.isDualHostAllowed(name), isTrue, reason: name);
      }
      expect(ManifestCheck.isDualHostAllowed('http'), isFalse);
    });
  });

  group('overrides are judged by host, not by section', () {
    test(
      '(a) a path override of a pub.dev-only package passes every profile',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zuraffa_core:
    path: ../zuraffa_core
''');

        for (final profile in ManifestCheck.profiles) {
          lines.clear();
          expect(
            await check().run(<String>['--profile', profile]),
            0,
            reason: '$profile: ${output()}',
          );
          expect(
            output(),
            isNot(contains('zuzu-override-of-pubdev-package')),
            reason: profile,
          );
        }
      },
    );

    test(
      '(b) a pub.zuzu.dev-hosted override of a pub.dev-only package fails',
      () async {
        // 1. the hosted override in the main pubspec.yaml
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zuraffa_core:
    hosted: https://pub.zuzu.dev
    version: ^1.0.0
''');
        expect(
          await check().run(<String>['--profile', 'kernel']),
          1,
          reason: output(),
        );
        expect(output(), contains('zuzu-override-of-pubdev-package'));
        expect(output(), contains("'zuraffa_core' is hosted on"));

        // 2. the same hosted override in a committed pubspec_overrides.yaml is
        // checked too (keeps the "pubspec_overrides.yaml is scanned" coverage)
        final initArgs = <String>['init', '-q'];
        final init = Process.runSync(
          'git',
          initArgs,
          workingDirectory: root.path,
        );
        expect(init.exitCode, 0, reason: 'git ${initArgs.join(' ')}');
        write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
        write(root.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  zuraffa_core:
    hosted: https://pub.zuzu.dev
    version: ^1.0.0
''');
        final addArgs = <String>['add', '--', 'pubspec_overrides.yaml'];
        final add = Process.runSync(
          'git',
          addArgs,
          workingDirectory: root.path,
        );
        expect(add.exitCode, 0, reason: 'git ${addArgs.join(' ')}');
        expect(
          await check().run(<String>['--profile', 'kernel']),
          1,
          reason: output(),
        );
        expect(output(), contains('zuzu-override-of-pubdev-package'));
        expect(output(), contains('pubspec_overrides.yaml'));
      },
    );

    test('(c) a hosted override of a non-pub.dev-only package stays clean '
        '(isPubDevExclusive still gates the rule)', () async {
      // zikzak_core lives on pub.zuzu.dev but is not pub.dev-only, so
      // overriding it (even hosted) is not a zuzu-override violation. app
      // keeps this isolated from the separate committed-overrides removal rule.
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependency_overrides:
  zikzak_core:
    hosted: https://pub.zuzu.dev
    version: ^1.0.0
''');
      expect(
        await check().run(<String>['--profile', 'app']),
        0,
        reason: output(),
      );
      expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
    });
  });

  group('dual-host dependencies are not zuzu overrides', () {
    const zuzu = 'https://pub.zuzu.dev';

    Future<int> runRegistry(String profile) =>
        check().run(<String>['--profile', profile]);

    test(
      'a dualHostAllowedNames dependency hosted on pub.zuzu.dev passes',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
publish_to: $zuzu
dependencies:
  zuraffa_browser_core:
    hosted: $zuzu
    version: ^1.0.0
''');

        expect(await runRegistry('kernel'), 0, reason: output());
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );

    test(
      'a zuraffa_browser_agent dependency hosted on pub.zuzu.dev passes',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
publish_to: $zuzu
dependencies:
  zuraffa_browser_agent:
    hosted: $zuzu
    version: ^1.0.0
''');

        expect(await runRegistry('app'), 0, reason: output());
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );

    test('a non-exempt pub.dev-only dependency hosted on pub.zuzu.dev still '
        'fails', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
publish_to: $zuzu
dependencies:
  zuraffa_core:
    hosted: $zuzu
    version: ^1.0.0
''');

      expect(await runRegistry('kernel'), 1);
      expect(output(), contains('zuzu-override-of-pubdev-package'));
      expect(
        output(),
        contains("pub.dev-only package 'zuraffa_core' is hosted on"),
      );
    });

    test(
      'a dualHostAllowedNames package in dependency_overrides passes',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
publish_to: $zuzu
dependency_overrides:
  zuraffa_browser_core: 1.0.0
''');

        expect(await runRegistry('kernel'), 0, reason: output());
        expect(output(), isNot(contains('zuzu-override-of-pubdev-package')));
      },
    );
  });

  group('live registry probe', () {
    test('the live probe timeout defaults to ten seconds', () {
      expect(
        ManifestCheck(root: root.path).liveProbeTimeout,
        const Duration(seconds: 10),
      );
    });

    test('--live flags a name pub.zuzu.dev answers for', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      final requested = <Uri>[];
      final client = MockClient((request) async {
        requested.add(request.url);
        return http.Response('{}', 200);
      });

      expect(
        await check(client: client)
            .run(<String>['--profile', 'kernel', '--live']),
        1,
      );
      expect(output(), contains('dual-host-drift'));
      expect(
        requested.single.toString(),
        'https://pub.zuzu.dev/api/packages/zikzak_core',
      );
    });

    test('--live skips a pubspec without a name', () async {
      write(root.path, 'pubspec.yaml', 'version: 1.0.0\n');
      var calls = 0;
      final client = MockClient((_) async {
        calls += 1;
        return http.Response('{}', 200);
      });

      expect(
        await check(client: client)
            .run(<String>['--profile', 'kernel', '--live']),
        0,
        reason: output(),
      );
      expect(calls, 0);
    });

    test('--live treats a 404 as not hosted', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      final client = MockClient((_) async => http.Response('', 404));

      expect(
        await check(client: client)
            .run(<String>['--profile', 'kernel', '--live']),
        0,
        reason: output(),
      );
    });

    test('--live fails closed when a probe errors', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      final client = MockClient((_) async {
        throw http.ClientException('offline');
      });

      final code = await check(client: client)
          .run(<String>['--profile', 'kernel', '--live']);
      expect(code, 1, reason: output());
      expect(output(), contains('registry probe unreachable'));
      expect(output(), contains('zikzak_core'));
    });

    test('--live fails closed when a probe times out', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      final client = MockClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return http.Response('{}', 200);
      });

      final code = await check(
        client: client,
        liveProbeTimeout: const Duration(milliseconds: 5),
      ).run(<String>['--profile', 'kernel', '--live']);
      expect(code, 1, reason: output());
      expect(output(), contains('registry probe unreachable'));
      expect(output(), contains('zikzak_core'));
    });

    test('--live fails closed on an HTTP 500 probe', () async {
      write(root.path, 'pubspec.yaml', 'name: zikzak_core\n');
      final client = MockClient((_) async => http.Response('', 500));

      final code = await check(client: client)
          .run(<String>['--profile', 'kernel', '--live']);
      expect(code, 1, reason: output());
      expect(output(), contains('registry probe unreachable'));
      expect(output(), contains('zikzak_core'));
    });

    test('--live probes package names concurrently', () async {
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: b\n');
      var active = 0;
      var peak = 0;
      final client = MockClient((_) async {
        active += 1;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        active -= 1;
        return http.Response('', 404);
      });

      expect(
        await check(client: client)
            .run(<String>['--profile', 'kernel', '--live']),
        0,
        reason: output(),
      );
      expect(peak, 2);
    });

    test('--live probes a repeated package name once', () async {
      write(root.path, 'packages/a/pubspec.yaml', 'name: same\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: same\n');
      var calls = 0;
      final client = MockClient((_) async {
        calls += 1;
        return http.Response('', 404);
      });

      expect(
        await check(client: client)
            .run(<String>['--profile', 'kernel', '--live']),
        0,
        reason: output(),
      );
      expect(calls, 1);
    });
  });

  group('client ownership', () {
    test('close() releases the client this check created', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = server.listen((request) async {
        request.response
          ..statusCode = 200
          ..write('{}');
        await request.response.close();
      });
      final checker = ManifestCheck(root: root.path);
      final uri = Uri.parse('http://127.0.0.1:${server.port}/');

      expect((await checker.client.get(uri)).statusCode, 200);
      checker.close();
      await expectLater(checker.client.get(uri), throwsA(isA<Exception>()));
      await serving.cancel();
      await server.close();
    });

    test('close() leaves an injected client to its owner', () {
      final client = _TrackingClient();

      check(client: client).close();

      expect(client.closed, isFalse);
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

  test('this package carries analyzer only for vendored api_summary', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    // Temporary while upstream dart-lang/tools#3009 awaits release.
    expect(pubspec, contains('api_summary: api_summary'));
    expect(pubspec, contains('analyzer:'));
  });

  test('the scanner is clean on its own source', () async {
    final local = <String>[];
    final self = ManifestCheck(root: Directory.current.path, emit: local.add);
    expect(
      await self.run(<String>['--profile', 'kernel']),
      0,
      reason: local.join('\n'),
    );
  });

  group('emitted verdict lines', () {
    test('a clean tree emits the OK line', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      expect(await check().run(<String>['--profile', 'kernel']), 0);
      expect(lines, <String>['manifest-check[kernel]: OK']);
    });

    test('a failing tree emits the count then each violation', () async {
      write(
        root.path,
        'pubspec.yaml',
        'name: demo\ndependencies:\n  get_it: ^7.0.0\n',
      );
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
      expect(out, contains('dual-host-drift'));
      expect(out, contains('zuzu-override-of-pubdev-package'));
      expect(out, contains('reverse-registry-leakage'));
      expect(out, contains('--registry'));
      expect(out, contains('--live'));
      // The profile table, the floor note and the registry law paragraph.
      expect(
        out,
        contains('zorphy_annotation >=3.8.0, no dependency_overrides'),
      );
      expect(
        out,
        contains(
          'versions below 3.8.0 (a stale emergency pin) and any '
          'committed non-empty',
        ),
      );
      expect(
        out,
        contains('Registry law (every profile) - one package, one registry'),
      );
      expect(out, contains('a pub.dev-only package (zorphy*, zuraffa*'));
      expect(out, contains('target a pub.dev-only package'));
      expect(
        out,
        contains(
          'The dual-host ruling exempts dart_web_scraper, dws_contract, '
          'dws_testing,',
        ),
      );
      expect(
        out,
        contains(
          'zuraffa_browser_core, zuraffa_browser_agent, dart_curl and '
          'dart_curl_flutter from the publish side:',
        ),
      );
      expect(
        out,
        contains(
          'they may declare publish_to: https://pub.zuzu.dev, but must '
          'still consume',
        ),
      );
      expect(out, contains('zorphy*/zuraffa* from pub.dev.'));
    });

    test('a missing profile exits 2 through the dispatcher', () async {
      expect(await runLocalCi(<String>['manifest-check']), 2);
    });

    test('a malformed argument exits 2 through the dispatcher', () async {
      expect(await runLocalCi(<String>['manifest-check', '--bogus']), 2);
    });

    test('a malformed argument names the subcommand on stderr', () async {
      final result = await runCli(<String>['manifest-check', '--bogus']);

      expect(result.exitCode, 2);
      expect(
        result.stderr.toString(),
        contains('manifest-check: Could not find an option named'),
      );
    });

    test(
      'a malformed argument prints parser usage, not Instance of ArgParser',
      () async {
        final result = await runCli(<String>['manifest-check', '--bogus-flag']);
        final err = result.stderr.toString();

        expect(result.exitCode, 2);
        expect(err, isNot(contains("Instance of 'ArgParser'")));
        expect(err, contains('--profile'));
      },
    );

    test('a missing profile names itself on stderr', () async {
      final result = await runCli(<String>['manifest-check']);

      expect(result.exitCode, 2);
      expect(
        result.stderr.toString(),
        contains('manifest-check: --profile is required'),
      );
    });

    test('a bad registry file names the option on stderr', () async {
      write(root.path, 'registry.yaml', 'foo: bar\n');

      final result = await runCli(<String>[
        'manifest-check',
        '--profile',
        'kernel',
        '--registry',
        p.join(root.path, 'registry.yaml'),
      ]);

      expect(result.exitCode, 2);
      expect(result.stderr.toString(), contains('manifest-check: --registry'));
      expect(
        result.stderr.toString(),
        contains('is not a YAML list of package names'),
      );
    });
  });

  test('check() rejects a profile outside the matrix', () {
    expect(
      () => check().check('nope'),
      throwsA(
        isA<ArgumentError>()
            .having((error) => error.name, 'name', 'profile')
            .having((error) => error.invalidValue, 'invalidValue', 'nope')
            .having((error) => error.message, 'message', 'unknown profile'),
      ),
    );
  });

  group('scan boundaries', () {
    test('dot and build directories are not scanned', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'lib/.hidden/a.dart', 'final t = CancelToken();\n');
      write(root.path, 'lib/build/b.dart', 'final t = CancelToken();\n');
      write(root.path, 'lib/ok.dart', 'int answer() => 42;\n');

      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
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
      write(
        root.path,
        'lib/gen.dart',
        '// proof.v2 | abc123 | source:zuraffa'
            '_core@not-a-version\n',
      );

      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
    });
  });

  group('failure paths that must not be skipped', () {
    test('the get_it ban names the sanctioned wiring', () async {
      write(
        root.path,
        'pubspec.yaml',
        'name: demo\ndependencies:\n  get_it: ^7.0.0\n',
      );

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
      write(
        root.path,
        'packages/b/pubspec.yaml',
        'name: b\nversion: 1.0.0\ndependencies:\n  a: not-a-constraint\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(
        output(),
        contains("unparseable constraint 'not-a-constraint' on internal"),
      );
    });

    test('an unparseable member version is not a constraint target', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: not-a-version
workspace:
  - packages/a
  - packages/b
''');
      write(
        root.path,
        'packages/a/pubspec.yaml',
        'name: a\nversion: not-a-version\n',
      );
      write(
        root.path,
        'packages/b/pubspec.yaml',
        'name: b\nversion: not-a-version\ndependencies:\n  a: ^1.0.0\n',
      );

      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
    });
  });

  group('source and lockfile scope', () {
    test('bin/ and test/ sources are scanned too', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'bin/tool.dart', 'final t = CancelToken();\n');
      write(root.path, 'test/a_test.dart', 'final t = QueryParams();\n');

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('bin/tool.dart'));
      expect(output(), contains('test/a_test.dart'));
    });

    test('a file carrying the ignore marker is not scanned', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'test/scanner_data.dart',
        '${ManifestCheck.ignoreMarker}\n'
            'final t = CancelToken();\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });
    test('a nested package is checked against its own pubspec.lock', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'pubspec.lock',
        'packages:\n  zuraffa_core:\n    version: "1.2.3"\n',
      );
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
      write(
        root.path,
        'packages/a/pubspec.lock',
        'packages:\n  zuraffa_core:\n    version: "2.0.0"\n',
      );
      write(
        root.path,
        'packages/a/lib/gen.dart',
        '// proof.v2 | abc123 | source:zuraffa'
            '_core@1.2.3\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('zuraffa_core resolves to 2.0.0'));
    });
  });

  group('federated-plugin profile', () {
    void cleanTree() {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
flutter:
  plugin:
    platforms:
      android:
        default_package: demo_android
      ios:
        default_package: demo_ios
''');
      write(root.path, 'lib/demo.dart', 'library;\n');
      write(root.path, 'api.txt', 'class Demo;\n');
      write(root.path, 'packages/demo_platform_interface/pubspec.yaml', '''
name: demo_platform_interface
version: 1.0.0
dependencies:
  zuraffa_core: ^1.0.0
''');
      write(
        root.path,
        'packages/demo_platform_interface/lib/demo_platform_interface.dart',
        'library;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/api.txt',
        'class DemoPlatformInterface;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/test/conformance_test.dart',
        'void main() { ZfaPlatformConformanceSuite(); }\n',
      );
      write(
        root.path,
        'packages/demo_android/pubspec.yaml',
        'name: demo_android\nversion: 1.0.0\n',
      );
      write(
        root.path,
        'packages/demo_ios/pubspec.yaml',
        'name: demo_ios\nversion: 1.0.0\n',
      );
    }

    Future<int> runProfile([String profile = 'federated-plugin']) =>
        check().run(<String>['--profile', profile]);

    test('a clean federated family passes', () async {
      cleanTree();

      expect(await runProfile(), 0, reason: output());
    });

    test('a tree with nothing federated passes vacuously', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');

      expect(await runProfile(), 0, reason: output());
    });

    test('a platform package without an app-facing package fails', () async {
      write(
        root.path,
        'packages/demo_android/pubspec.yaml',
        'name: demo_android\nversion: 1.0.0\n',
      );

      expect(await runProfile(), 1);
      expect(output(), contains('no package declares'));
      expect(output(), contains('flutter.plugin.platforms'));
    });

    /// An intentionally pure-Dart federated family (zuraffa_auth#74 / PR #72 shape):
    /// a facade with no `flutter.plugin`, a `_platform_interface`, and
    /// pure-Dart adapters that inject their channel seam — no endorsements.
    void cleanPureDartFacadeTree() {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'lib/demo.dart', 'library;\n');
      write(root.path, 'api.txt', 'class Demo;\n');
      write(
        root.path,
        'packages/demo_platform_interface/pubspec.yaml',
        'name: demo_platform_interface\nversion: 1.0.0\n'
            'dependencies:\n  zuraffa_core: ^1.0.0\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/lib/demo_platform_interface.dart',
        'library;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/api.txt',
        'class DemoPlatformInterface;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/test/conformance_test.dart',
        'void main() { ZfaPlatformConformanceSuite(); }\n',
      );
      write(
        root.path,
        'packages/demo_android/pubspec.yaml',
        'name: demo_android\nversion: 1.0.0\n',
      );
      write(
        root.path,
        'packages/demo_ios/pubspec.yaml',
        'name: demo_ios\nversion: 1.0.0\n',
      );
    }

    test(
      'an intentionally pure-Dart facade with no endorsements passes',
      () async {
        cleanPureDartFacadeTree();

        expect(await runProfile(), 0, reason: output());
      },
    );

    test(
      'a plugin facade that endorses nothing still fails (not pure-Dart)',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
flutter:
  plugin:
    platforms:
''');
        write(root.path, 'lib/demo.dart', 'library;\n');
        write(root.path, 'api.txt', 'class Demo;\n');
        write(
          root.path,
          'packages/demo_platform_interface/pubspec.yaml',
          'name: demo_platform_interface\nversion: 1.0.0\n'
              'dependencies:\n  zuraffa_core: ^1.0.0\n',
        );
        write(
          root.path,
          'packages/demo_platform_interface/lib/demo_platform_interface.dart',
          'library;\n',
        );
        write(
          root.path,
          'packages/demo_platform_interface/api.txt',
          'class DemoPlatformInterface;\n',
        );
        write(
          root.path,
          'packages/demo_platform_interface/test/conformance_test.dart',
          'void main() { ZfaPlatformConformanceSuite(); }\n',
        );
        write(
          root.path,
          'packages/demo_android/pubspec.yaml',
          'name: demo_android\nversion: 1.0.0\n',
        );

        expect(await runProfile(), 1);
        expect(output(), contains('no package declares'));
      },
    );

    test('a mixed tree with an endorsing-less plugin facade still fails (the bypass is family-scoped)', () async {
      cleanPureDartFacadeTree();
      write(
        root.path,
        'packages/plugin_fan/pubspec.yaml',
        'name: plugin_fan\nversion: 1.0.0\n'
            'flutter:\n  plugin:\n    platforms: {}\n',
      );
      write(
        root.path,
        'packages/plugin_fan_android/pubspec.yaml',
        'name: plugin_fan_android\nversion: 1.0.0\n',
      );

      expect(await runProfile(), 1);
      expect(output(), contains('no package declares'));
    });

    test('an endorsement naming a missing package fails', () async {
      cleanTree();
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
flutter:
  plugin:
    platforms:
      android:
        default_package: demo_android
      ios:
        default_package: demo_ghost
''');

      expect(await runProfile(), 1);
      expect(output(), contains("endorses 'demo_ghost'"));
      expect(output(), contains('no package of that name'));
    });

    test('an unendorsed implementation package fails', () async {
      cleanTree();
      write(
        root.path,
        'packages/demo_web/pubspec.yaml',
        'name: demo_web\nversion: 1.0.0\n',
      );

      expect(await runProfile(), 1);
      expect(output(), contains("'demo_web' is not endorsed"));
    });

    test('version drift across the family fails', () async {
      cleanTree();
      write(
        root.path,
        'packages/demo_android/pubspec.yaml',
        'name: demo_android\nversion: 1.2.0\n',
      );

      expect(await runProfile(), 1);
      expect(output(), contains("'demo_android' is at version '1.2.0'"));
      expect(output(), contains("out of lockstep with 'demo' at '1.0.0'"));
    });

    test(
      'a platform interface depending on more than zuraffa_core fails',
      () async {
        cleanTree();
        write(root.path, 'packages/demo_platform_interface/pubspec.yaml', '''
name: demo_platform_interface
version: 1.0.0
dependencies:
  zuraffa_core: ^1.0.0
  webview_flutter: ^4.0.0
''');

        expect(await runProfile(), 1);
        expect(output(), contains('must depend on zuraffa_core only'));
        expect(output(), contains("found 'webview_flutter'"));
      },
    );

    test('a platform interface importing Flutter widgets fails', () async {
      cleanTree();
      write(
        root.path,
        'packages/demo_platform_interface/lib/src/view.dart',
        "import 'package:flutter/widgets.dart';\n",
      );

      expect(await runProfile(), 1);
      expect(output(), contains('imports Flutter widgets'));
      expect(output(), contains('package:flutter/widgets.dart'));
    });

    test('a platform interface without an api.txt golden fails', () async {
      cleanTree();
      File(p.join(root.path, 'packages/demo_platform_interface/api.txt'))
          .deleteSync();

      expect(await runProfile(), 1);
      expect(output(), contains('has no api.txt golden'));
    });

    test('an app-facing package without a barrel fails', () async {
      cleanTree();
      File(p.join(root.path, 'lib/demo.dart')).deleteSync();

      expect(await runProfile(), 1);
      expect(output(), contains('has no lib/demo.dart barrel'));
    });

    test('a platform interface without the conformance suite fails', () async {
      cleanTree();
      File(
        p.join(
          root.path,
          'packages/demo_platform_interface/test/conformance_test.dart',
        ),
      ).deleteSync();

      expect(await runProfile(), 1);
      expect(
        output(),
        contains('no test referencing ZfaPlatformConformanceSuite'),
      );
      expect(output(), contains('zuraffa_core#362'));
    });

    test('the conformance suite may live in the app-facing package', () async {
      cleanTree();
      File(
        p.join(
          root.path,
          'packages/demo_platform_interface/test/conformance_test.dart',
        ),
      ).deleteSync();
      write(
        root.path,
        'test/conformance_test.dart',
        'void main() { ZfaPlatformConformanceSuite(); }\n',
      );

      expect(await runProfile(), 0, reason: output());
    });

    test('a banned production dependency fails like ecosystem-dart', () async {
      cleanTree();
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
dependencies:
  get_it: ^7.0.0
flutter:
  plugin:
    platforms:
      android:
        default_package: demo_android
      ios:
        default_package: demo_ios
''');

      expect(await runProfile(), 1);
      expect(output(), contains("'get_it'"));
      expect(output(), contains('get_it is banned'));
    });

    test('a nameless app-facing pubspec reports, never crashes', () async {
      cleanTree();
      write(root.path, 'pubspec.yaml', '''
version: 1.0.0
flutter:
  plugin:
    platforms:
      android:
        default_package: demo_android
      ios:
        default_package: demo_ios
''');

      expect(await runProfile(), 1);
      expect(output(), contains('barrel'));
    });

    test('other profiles do not run the federated rules', () async {
      write(
        root.path,
        'packages/demo_platform_interface/pubspec.yaml',
        'name: demo_platform_interface\nversion: 1.0.0\n',
      );

      expect(await runProfile('kernel'), 0, reason: output());
    });
  });

  group('app profile tightening', () {
    test('every legacy v7 dependency is rejected in production', () async {
      final banned = ManifestCheck.appBannedDependencies.keys
          .map((name) => '  $name: any')
          .join('\n');
      write(root.path, 'pubspec.yaml', 'name: demo\ndependencies:\n$banned\n');

      expect(await check().run(<String>['--profile', 'app']), 1);
      for (final name in ManifestCheck.appBannedDependencies.keys) {
        expect(output(), contains("'$name'"), reason: name);
      }
      expect(
        output(),
        contains(
          "app dependencies must not contain 'get_it' - get_it is banned; "
          'wire dependencies via compile-time AppCompositionFactory and '
          'ZfaModule',
        ),
      );
    });

    test('a legacy dependency message keeps its separator and value', () async {
      // The violation line is operator-facing: the `'<name>' - <reason>`
      // shape and the remediation text are the contract, so both are
      // asserted whole rather than by the bare package name.
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  get_it: ^7.0.0
''');

      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(
        output(),
        contains(
          "app dependencies must not contain 'get_it' - get_it is banned; "
          'wire dependencies via compile-time AppCompositionFactory and '
          'ZfaModule',
        ),
      );
    });

    test(
      'the codegen dependencies are rejected in dev_dependencies too',
      () async {
        write(root.path, 'pubspec.yaml', '''
name: demo
dev_dependencies:
  hive_ce_generator: ^1.0.0
  json_serializable: ^6.0.0
''');

        expect(await check().run(<String>['--profile', 'app']), 1);
        expect(
          output(),
          contains(
            "app dev_dependencies must not contain 'hive_ce_generator' - "
            'hive_ce_generator is banned; zorphy owns the persistence types',
          ),
        );
        expect(
          output(),
          contains("app dev_dependencies must not contain 'json_serializable'"),
        );
      },
    );

    test('zuraffa itself stays allowed for an app', () async {
      write(root.path, 'pubspec.yaml', '''
name: demo
dependencies:
  zuraffa: ^8.0.0
''');

      expect(await check().run(<String>['--profile', 'app']), 0);
    });

    test('a private zuraffa src/ import fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        "import 'package:zuraffa/src/router/router.dart';\n",
      );

      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(output(), contains('private src/ import'));
      expect(output(), contains('package:zuraffa/src/'));
    });

    test('a private zuraffa_core src/ export fails', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        "export 'package:zuraffa_core/src/runtime/context.dart';\n",
      );

      expect(await check().run(<String>['--profile', 'app']), 1);
      expect(output(), contains('package:zuraffa_core/src/'));
    });

    test('the private src/ rule is app-only', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        "import 'package:zuraffa/src/router/router.dart';\n",
      );

      expect(await check().run(<String>['--profile', 'kernel']), 0);
    });

    test('the public barrel is the sanctioned import', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        "import 'package:zuraffa/zuraffa.dart';\n"
            "import 'package:zuraffa_core/zuraffa_core.dart';\n",
      );

      expect(await check().run(<String>['--profile', 'app']), 0);
    });
  });

  group('issue #313 - comments and raw strings in manifest scanning', () {
    Future<int> runFederated() =>
        check().run(<String>['--profile', 'federated-plugin']);

    void cleanFederatedTree() {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
flutter:
  plugin:
    platforms:
      android:
        default_package: demo_android
      ios:
        default_package: demo_ios
''');
      write(root.path, 'lib/demo.dart', 'library;\n');
      write(root.path, 'api.txt', 'class Demo;\n');
      write(
        root.path,
        'packages/demo_platform_interface/pubspec.yaml',
        'name: demo_platform_interface\nversion: 1.0.0\n'
            'dependencies:\n  zuraffa_core: ^1.0.0\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/lib/demo_platform_interface.dart',
        'library;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/api.txt',
        'class DemoPlatformInterface;\n',
      );
      write(
        root.path,
        'packages/demo_platform_interface/test/conformance_test.dart',
        'void main() { ZfaPlatformConformanceSuite(); }\n',
      );
      write(
        root.path,
        'packages/demo_android/pubspec.yaml',
        'name: demo_android\nversion: 1.0.0\n',
      );
      write(
        root.path,
        'packages/demo_ios/pubspec.yaml',
        'name: demo_ios\nversion: 1.0.0\n',
      );
    }

    test(
      'a nested block comment hides what it names (no false positive)',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(
          root.path,
          'lib/nested.dart',
          'library;\n'
              '/* outer /* inner */ package:get_it GetIt.instance CancelToken */\n'
              'int answer() => 42;\n',
        );

        expect(
          await check().run(<String>['--profile', 'kernel']),
          0,
          reason: output(),
        );
      },
    );

    test('a raw string with an escaped quote does not expose a following '
        'comment (no false positive)', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/raw.dart',
        "library;\n"
            "final p = r'C:\\';\n"
            '// no GetIt.instance or CancelToken here\n'
            'final q = 1;\n',
      );

      expect(
        await check().run(<String>['--profile', 'kernel']),
        0,
        reason: output(),
      );
    });

    test('a real banned symbol after a raw string is still flagged', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/raw2.dart',
        "library;\n"
            "final p = r'C:\\';\n"
            'final token = CancelToken();\n',
      );

      expect(await check().run(<String>['--profile', 'kernel']), 1);
      expect(output(), contains('CancelToken'));
    });

    test('_checkPrivateSrcImports skips an ignoreMarker file (no false '
        'positive)', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        '// zci-manifest-check: ignore-file\n'
            "import 'package:zuraffa/src/router/router.dart';\n",
      );

      expect(
        await check().run(<String>['--profile', 'app']),
        0,
        reason: output(),
      );
    });

    test('_checkPrivateSrcImports ignores a private import inside a multiline '
        'string (no false positive)', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(
        root.path,
        'lib/src/home.dart',
        "const docs = '''\n"
            "import 'package:zuraffa/src/router/router.dart';\n"
            "''';\n",
      );

      expect(
        await check().run(<String>['--profile', 'app']),
        0,
        reason: output(),
      );
    });

    test('a multiline string holding a flutter import does not flag the '
        'platform interface (no false positive)', () async {
      cleanFederatedTree();
      write(
        root.path,
        'packages/demo_platform_interface/lib/src/data.dart',
        "const docs = '''\n"
            "import 'package:flutter/material.dart';\n"
            "''';\n"
            'library;\n',
      );

      expect(await runFederated(), 0, reason: output());
    });

    test('a comment mentioning the conformance suite does not satisfy the '
        'federated gate (no false negative)', () async {
      cleanFederatedTree();
      write(
        root.path,
        'packages/demo_platform_interface/test/conformance_test.dart',
        '// ZfaPlatformConformanceSuite is documented, not referenced here.\n'
            'library;\n',
      );

      expect(await runFederated(), 1);
      expect(
        output(),
        contains('no test referencing ZfaPlatformConformanceSuite'),
      );
    });
  });
}

class _TrackingClient extends MockClient {
  _TrackingClient() : super((_) async => http.Response('', 404));

  bool closed = false;

  @override
  void close() {
    closed = true;
  }
}
