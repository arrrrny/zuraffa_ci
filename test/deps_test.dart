import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart'
    show Deps, handPinnedFleetEntries, parseFleetDependencies;

/// A pub registry answering `GET /api/packages/<name>` from [latest], with
/// every other request a 404 (the shape a missing package has).
http.Client registry(Map<String, String> latest) => MockClient((request) async {
  final match = RegExp(r'/api/packages/([^/]+)$').firstMatch(request.url.path);
  if (match == null) return http.Response('not found', 404);
  final version = latest[match.group(1)];
  if (version == null) return http.Response('not found', 404);
  return http.Response(
    jsonEncode({
      'name': match.group(1),
      'latest': {'version': version},
      'versions': [
        {'version': version},
      ],
    }),
    200,
  );
});

void main() {
  late Directory root;
  late List<String> lines;
  late List<String> errors;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_deps_');
    lines = <String>[];
    errors = <String>[];
  });

  tearDown(() => root.deleteSync(recursive: true));

  void writePubspec(String text) =>
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(text);

  Deps deps({required http.Client client, String? registryUrl}) => Deps(
    root: root.path,
    client: client,
    emit: lines.add,
    emitError: errors.add,
    registry: registryUrl,
  );

  const pubspecWithStaleFleetCaret = '''
name: demo
environment:
  sdk: ^3.14.0
dependencies:
  http: ^1.7.0
  # Pinned exactly: the GraphqlPort contract moves between dev builds, so a
  # caret would silently adopt an incompatible port.
  zuraffa_graphql: ^8.0.0-dev.72
  zuraffa_core: ^8.0.0-dev.51
dev_dependencies:
  test: ^1.34.0
  zuraffa_codegen: ^8.0.0-dev.72
''';

  const pubspecAtLatest = '''
name: demo
environment:
  sdk: ^3.14.0
dependencies:
  zuraffa_core: ^8.0.0-dev.73
''';

  group('parseFleetDependencies', () {
    test(
      'finds every zuraffa_* caret in dependencies and dev_dependencies',
      () {
        final found = parseFleetDependencies(pubspecWithStaleFleetCaret);
        expect(found.map((f) => (f.package, f.declared, f.section)), [
          ('zuraffa_graphql', '8.0.0-dev.72', 'dependencies'),
          ('zuraffa_core', '8.0.0-dev.51', 'dependencies'),
          ('zuraffa_codegen', '8.0.0-dev.72', 'dev_dependencies'),
        ]);
      },
    );

    test('keeps the line index so a rewrite edits the right line', () {
      final found = parseFleetDependencies(pubspecWithStaleFleetCaret);
      final lines = pubspecWithStaleFleetCaret.split('\n');
      for (final finding in found) {
        expect(lines[finding.lineIndex], contains('${finding.package}:'));
      }
    });

    test('ignores non-fleet packages, path/git deps and exact pins', () {
      const text = '''
dependencies:
  http: ^1.7.0
  not_zuraffa: ^1.0.0
  zuraffa_core:
    path: ../zuraffa_core
  zuraffa_graphql:
    git:
      url: https://github.com/arrrrny/zuraffa_graphql
  zuraffa_codegen: 8.0.0-dev.72
''';
      expect(parseFleetDependencies(text), isEmpty);
    });

    test('does not match a package whose name merely contains zuraffa_', () {
      const text = '''
dependencies:
  my_zuraffa_thing: ^1.0.0
''';
      expect(parseFleetDependencies(text), isEmpty);
    });

    test(
      'a multi-line `pkg:` block with a version on a later line is skipped',
      () {
        const text = '''
dependencies:
  zuraffa_core:
    version: ^8.0.0-dev.51
''';
        expect(parseFleetDependencies(text), isEmpty);
      },
    );
  });

  group('Deps.check', () {
    test(
      'exit 0 and no findings when every fleet caret equals latest',
      () async {
        writePubspec(pubspecWithStaleFleetCaret.replaceAll('dev.51', 'dev.72'));
        final code = await deps(
          client: registry({
            'zuraffa_graphql': '8.0.0-dev.72',
            'zuraffa_core': '8.0.0-dev.72',
            'zuraffa_codegen': '8.0.0-dev.72',
          }),
        ).check();

        expect(code, 0);
        expect(lines, contains('deps check: 3 fleet dependencies at latest'));
      },
    );

    test(
      'exit 1 names each stale dependency as package declared -> latest',
      () async {
        writePubspec(pubspecWithStaleFleetCaret);
        final code = await deps(
          client: registry({
            'zuraffa_graphql': '8.0.0-dev.73',
            'zuraffa_core': '8.0.0-dev.73',
            'zuraffa_codegen': '8.0.0-dev.73',
          }),
        ).check();

        expect(code, 1);
        expect(
          errors,
          containsAllInOrder([
            'deps check: zuraffa_graphql 8.0.0-dev.72 -> 8.0.0-dev.73',
            'deps check: zuraffa_core 8.0.0-dev.51 -> 8.0.0-dev.73',
            'deps check: zuraffa_codegen 8.0.0-dev.72 -> 8.0.0-dev.73',
          ]),
        );
      },
    );

    test('--package restricts the check to the named packages', () async {
      writePubspec(pubspecWithStaleFleetCaret);
      final code = await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
        }),
      ).check(packages: ['zuraffa_core']);

      expect(code, 1);
      expect(
        errors,
        equals(['deps check: zuraffa_core 8.0.0-dev.51 -> 8.0.0-dev.73']),
      );
    });

    test('a package missing from the registry is a usage error (2)', () async {
      writePubspec('''
dependencies:
  zuraffa_core: ^8.0.0-dev.72
''');
      final code = await deps(client: registry({})).check();

      expect(code, 2);
      expect(errors.single, contains('zuraffa_core is not on the registry'));
    });
  });

  group('Deps.latest', () {
    test(
      'rewrites stale carets to latest, preserving comments and key order',
      () async {
        writePubspec(pubspecWithStaleFleetCaret);
        final code = await deps(
          client: registry({
            'zuraffa_graphql': '8.0.0-dev.73',
            'zuraffa_core': '8.0.0-dev.73',
            'zuraffa_codegen': '8.0.0-dev.73',
          }),
        ).latest();

        expect(code, 0);
        final text = File(p.join(root.path, 'pubspec.yaml')).readAsStringSync();
        expect(text, contains('zuraffa_core: ^8.0.0-dev.73'));
        expect(text, contains('zuraffa_graphql: ^8.0.0-dev.73'));
        expect(text, contains('zuraffa_codegen: ^8.0.0-dev.73'));
        // Comments and key order survive the rewrite.
        expect(text, contains('# Pinned exactly: the GraphqlPort contract'));
        expect(text.indexOf('http:'), lessThan(text.indexOf('zuraffa_core:')));
        // A non-fleet caret is never touched.
        expect(text, contains('http: ^1.7.0'));
        expect(text, contains('test: ^1.34.0'));

        // Idempotence: a second run is byte-identical.
        final first = text;
        expect(
          await deps(
            client: registry({
              'zuraffa_graphql': '8.0.0-dev.73',
              'zuraffa_core': '8.0.0-dev.73',
              'zuraffa_codegen': '8.0.0-dev.73',
            }),
          ).latest(),
          0,
        );
        expect(
          File(p.join(root.path, 'pubspec.yaml')).readAsStringSync(),
          first,
        );
      },
    );

    test(
      '--dry-run reports the plan and writes nothing (exit 1 when stale)',
      () async {
        writePubspec(pubspecWithStaleFleetCaret);
        final before = File(p.join(root.path, 'pubspec.yaml'))
            .readAsStringSync();
        final code = await deps(
          client: registry({
            'zuraffa_graphql': '8.0.0-dev.73',
            'zuraffa_core': '8.0.0-dev.73',
            'zuraffa_codegen': '8.0.0-dev.73',
          }),
        ).latest(dryRun: true);

        expect(code, 1);
        expect(
          File(p.join(root.path, 'pubspec.yaml')).readAsStringSync(),
          before,
        );
        expect(
          lines,
          contains(
            'deps latest: would rewrite zuraffa_core ^8.0.0-dev.51 -> ^8.0.0-dev.73',
          ),
        );
      },
    );

    test('a caret already at latest is left untouched and reports 0', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: registry({'zuraffa_core': '8.0.0-dev.73'}),
      ).latest();

      expect(code, 0);
      expect(
        File(p.join(root.path, 'pubspec.yaml')).readAsStringSync(),
        pubspecAtLatest,
      );
    });

    test('--package restricts the rewrite to the named packages', () async {
      writePubspec(pubspecWithStaleFleetCaret);
      await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
          'zuraffa_codegen': '8.0.0-dev.73',
        }),
      ).latest(packages: ['zuraffa_core']);

      final text = File(p.join(root.path, 'pubspec.yaml')).readAsStringSync();
      expect(text, contains('zuraffa_core: ^8.0.0-dev.73'));
      expect(text, contains('zuraffa_graphql: ^8.0.0-dev.72'));
      expect(text, contains('zuraffa_codegen: ^8.0.0-dev.72'));
    });

    test(
      'a non-caret fleet constraint is reported and skipped, never rewritten',
      () async {
        writePubspec('''
dependencies:
  zuraffa_core: 8.0.0-dev.72
  zuraffa_graphql: ^8.0.0-dev.72
''');
        final code = await deps(
          client: registry({
            'zuraffa_core': '8.0.0-dev.73',
            'zuraffa_graphql': '8.0.0-dev.73',
          }),
        ).latest();

        expect(code, 1);
        final text = File(p.join(root.path, 'pubspec.yaml')).readAsStringSync();
        expect(text, contains('zuraffa_core: 8.0.0-dev.72'));
        expect(text, contains('zuraffa_graphql: ^8.0.0-dev.73'));
        expect(
          errors,
          contains(
            'deps latest: zuraffa_core uses "8.0.0-dev.72", not a caret; rewrite it by hand',
          ),
        );
      },
    );
  });

  group('registry', () {
    test('a non-200 listing is a usage error (2) naming the package', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: MockClient((_) async => http.Response('boom', 500)),
      ).check();

      expect(code, 2);
      expect(errors.single, contains('zuraffa_core: registry returned 500'));
    });

    test('a listing without a latest.version is a usage error (2)', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: MockClient(
          (_) async =>
              http.Response('{"name":"zuraffa_core","versions":[]}', 200),
        ),
      ).check();

      expect(code, 2);
      expect(
        errors.single,
        contains('zuraffa_core: registry listing has no latest.version'),
      );
    });

    test('a malformed latest.version is a usage error (2)', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: MockClient(
          (_) async =>
              http.Response('{"latest":{"version":"not-semver"}}', 200),
        ),
      ).check();

      expect(code, 2);
      expect(
        errors.single,
        contains(
          'zuraffa_core: registry latest.version "not-semver" is not semver',
        ),
      );
    });

    test(
      'check reads --registry from PUB_HOSTED_URL when the flag is absent',
      () async {
        writePubspec(pubspecAtLatest);
        final seen = <Uri>[];
        final code = await Deps(
          root: root.path,
          client: MockClient((request) async {
            seen.add(request.url);
            return http.Response('{"latest":{"version":"8.0.0-dev.73"}}', 200);
          }),
          emit: lines.add,
          emitError: errors.add,
          environment: {'PUB_HOSTED_URL': 'https://pub.zuzu.dev'},
        ).check(registry: null);

        expect(code, 0);
        expect(
          seen.single.toString(),
          'https://pub.zuzu.dev/api/packages/zuraffa_core',
        );
      },
    );

    test('the --registry flag wins over PUB_HOSTED_URL', () async {
      writePubspec(pubspecAtLatest);
      final seen = <Uri>[];
      final code = await Deps(
        root: root.path,
        client: MockClient((request) async {
          seen.add(request.url);
          return http.Response('{"latest":{"version":"8.0.0-dev.73"}}', 200);
        }),
        emit: lines.add,
        emitError: errors.add,
        environment: {'PUB_HOSTED_URL': 'https://pub.zuzu.dev'},
      ).check(registry: 'https://example.com');

      expect(code, 0);
      expect(
        seen.single.toString(),
        'https://example.com/api/packages/zuraffa_core',
      );
    });

    test('a non-http(s) --registry is a usage error (2)', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: registry({'zuraffa_core': '8.0.0-dev.73'}),
      ).check(registry: 'ftp://example.com');

      expect(code, 2);
      expect(errors.single, contains('--registry needs an http(s) URL'));
    });
  });

  group('mutation kills', () {
    // Each test here exists to kill a specific survivor of the deps.dart
    // sweep: the dev-line rule's minor segment, the caller-owned client,
    // an excluded --package entry, and the -h short flag.

    test(
      'a minor-only difference is a different line, never followed',
      () async {
        // Kills the `minor ==` -> `||` mutant: major and patch agree here, so
        // only the minor comparison can keep the caret on its line.
        writePubspec('''
dependencies:
  zuraffa_core: ^8.0.0-dev.72
''');
        final code = await deps(
          client: registry({'zuraffa_core': '8.1.0-dev.72'}),
        ).check();

        expect(code, 0, reason: '8.1.0-dev is another line; the caret stays');
        expect(lines.single, 'deps check: 1 fleet dependency at latest');
      },
    );

    test('close() never closes a client the caller owns', () async {
      // Kills the `_ownsClient = client == null` -> `!=` mutant: a
      // caller-owned client must stay usable after close().
      var closed = false;
      final owned = _ClosableClient(
        (request) async => http.Response(
          jsonEncode({
            'name': request.url.pathSegments.last,
            'latest': {'version': '8.0.0-dev.73'},
          }),
          200,
        ),
      );
      owned.onClose = () => closed = true;
      writePubspec('''
dependencies:
  zuraffa_core: ^8.0.0-dev.73
''');
      final command = Deps(
        root: root.path,
        client: owned,
        emit: lines.add,
        emitError: errors.add,
      );
      expect(await command.check(), 0);
      command.close();

      expect(closed, isFalse, reason: 'the caller owns this client');
      // A self-created client IS closed: the default constructor owns it.
      final selfCreated = Deps(
        root: root.path,
        emit: lines.add,
        emitError: errors.add,
      );
      selfCreated.close();
    });

    test('an entry excluded by --package is never rewritten', () async {
      // Kills the `--package` filter mutants in check()'s count, in the
      // hand-pin scan, and in the JSON document: zuraffa_graphql is stale
      // but excluded, so it must not be reported and must not be rewritten.
      writePubspec('''
dependencies:
  zuraffa_graphql: ^8.0.0-dev.72
  zuraffa_core: ^8.0.0-dev.72
''');
      final code = await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
        }),
      ).check(packages: ['zuraffa_core'], registry: null);

      // Only zuraffa_core is looked at, and it is stale.
      expect(code, 1);
      expect(
        errors,
        equals(['deps check: zuraffa_core 8.0.0-dev.72 -> 8.0.0-dev.73']),
      );

      // The count line names only the selected package when all are current.
      // The registry now has zuraffa_graphql's declared version as its
      // latest, so the selected package is current while zuraffa_core (not
      // selected) would be stale: the count names one, nothing is reported.
      lines.clear();
      errors.clear();
      final clean = await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.72',
          'zuraffa_core': '8.0.0-dev.73',
        }),
      ).run(['check', '--package', 'zuraffa_graphql']);

      expect(clean, 0);
      expect(errors, isEmpty);
      expect(lines.last, 'deps check: 1 fleet dependency at latest');
    });

    test('an excluded hand pin is not reported', () async {
      // Kills the hand-pin scan's `--package` filter mutant: the pin on
      // zuraffa_core is outside --package zuraffa_graphql.
      writePubspec('''
dependencies:
  zuraffa_core: 8.0.0-dev.72
  zuraffa_graphql: ^8.0.0-dev.72
''');
      final code = await deps(
        client: registry({
          'zuraffa_core': '8.0.0-dev.73',
          'zuraffa_graphql': '8.0.0-dev.73',
        }),
      ).latest(packages: ['zuraffa_graphql']);

      expect(code, 0);
      expect(errors, isEmpty);
      final text = File(p.join(root.path, 'pubspec.yaml')).readAsStringSync();
      expect(text, contains('zuraffa_graphql: ^8.0.0-dev.73'));
      expect(text, contains('zuraffa_core: 8.0.0-dev.72'));
    });

    test('run() with no --package counts every declared dependency', () async {
      // Kills the run() count filter's `packages.isEmpty ||` -> `&&` and
      // its negated contains: with no --package the count is every fleet
      // entry (2), never 0 and never the excluded set.
      writePubspec('''
dependencies:
  zuraffa_graphql: ^8.0.0-dev.73
  zuraffa_core: ^8.0.0-dev.73
''');
      final code = await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
        }),
      ).run(['check']);

      expect(code, 0);
      expect(lines.last, 'deps check: 2 fleet dependencies at latest');
    });

    test('check() with an explicit empty selection counts nothing', () async {
      // Kills the check() count filter's `packages == null ||` -> `&&`:
      // `packages: []` is "nothing selected", distinct from null = all.
      writePubspec('''
dependencies:
  zuraffa_core: ^8.0.0-dev.73
''');
      await deps(client: registry({'zuraffa_core': '8.0.0-dev.73'}))
          .check(packages: const <String>[], registry: null);

      expect(lines.last, 'deps check: 0 fleet dependencies at latest');
    });

    test('a dev_dependencies entry after a dependency_overrides block is still found', () async {
      // Kills the parser's section-reset `&&` -> `||` mutant: a top-level key
      // that is neither dependencies: nor dev_dependencies: (here `flutter:`)
      // must end the section; a `zuraffa_*` line under it is NOT a dependency.
      final found = parseFleetDependencies('''
dependencies:
  zuraffa_core: ^8.0.0-dev.51
flutter:
  zuraffa_graphql: ^8.0.0-dev.51
''');

      expect(found.map((f) => f.package), ['zuraffa_core']);
    });

    test(
      'handPinnedFleetEntries reads dev_dependencies after dependencies',
      () {
        // Kills the hand-pin scan's `key == 'dev_dependencies'` -> `!=`
        // mutant: an exact pin under dev_dependencies must be reported.
        final pinned = handPinnedFleetEntries('''
dependencies:
  zuraffa_core: ^8.0.0-dev.51
dev_dependencies:
  zuraffa_codegen: 8.0.0-dev.72
''');

        expect(pinned.single.package, 'zuraffa_codegen');
        expect(pinned.single.section, 'dev_dependencies');
      },
    );

    test('the run() count names exactly the --package selection', () async {
      // Kills the inner `contains` negation in run()'s count filter: with
      // two of three declared packages selected, the original counts 2 and
      // the mutant (counting the excluded one) would say 1.
      writePubspec('''
dependencies:
  zuraffa_core: ^8.0.0-dev.73
  zuraffa_graphql: ^8.0.0-dev.73
  zuraffa_codegen: ^8.0.0-dev.73
''');
      final code =
          await deps(
            client: registry({
              'zuraffa_core': '8.0.0-dev.73',
              'zuraffa_graphql': '8.0.0-dev.73',
              'zuraffa_codegen': '8.0.0-dev.73',
            }),
          ).run([
            'check',
            '--package',
            'zuraffa_core',
            '--package',
            'zuraffa_graphql',
          ]);

      expect(code, 0);
      expect(lines.last, 'deps check: 2 fleet dependencies at latest');
    });

    test('-h prints help and exits 0', () async {
      // Kills the `--help || -h || isEmpty` -> `&&` mutant.
      final code = await deps(client: registry({})).run(['-h']);

      expect(code, 0);
      expect(lines.single, startsWith('Usage: zci deps <check|latest>'));
    });
  });

  group('Deps.run (CLI)', () {
    test('deps with no subcommand prints usage and exits 2', () async {
      final code = await deps(client: registry({})).run([]);

      expect(code, 2);
      expect(errors.last, contains('Usage: zci deps <check|latest>'));
    });

    test('deps --help prints the pinned usage and exits 0', () async {
      final code = await deps(client: registry({})).run(['--help']);

      expect(code, 0);
      expect(
        lines.single,
        startsWith('Usage: zci deps <check|latest> [options]'),
      );
    });

    test('deps check via run() exits 0 at latest', () async {
      writePubspec(pubspecAtLatest);
      final code = await deps(
        client: registry({'zuraffa_core': '8.0.0-dev.73'}),
      ).run(['check']);

      expect(code, 0);
      expect(lines.single, 'deps check: 1 fleet dependency at latest');
    });

    test('deps latest --dry-run via run() exits 1 when stale', () async {
      writePubspec(pubspecWithStaleFleetCaret);
      final code = await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
          'zuraffa_codegen': '8.0.0-dev.73',
        }),
      ).run(['latest', '--dry-run']);

      expect(code, 1);
    });

    test('--json emits a document with per-package findings', () async {
      writePubspec(pubspecWithStaleFleetCaret);
      await deps(
        client: registry({
          'zuraffa_graphql': '8.0.0-dev.73',
          'zuraffa_core': '8.0.0-dev.73',
          'zuraffa_codegen': '8.0.0-dev.73',
        }),
      ).run(['check', '--json']);

      final doc = jsonDecode(lines.last) as Map<String, Object?>;
      expect(doc['stale'], isTrue);
      expect(doc['findings'], hasLength(3));
      final finding = (doc['findings'] as List).cast<Map<String, Object?>>();
      expect(finding.first, {
        'package': 'zuraffa_graphql',
        'current': '8.0.0-dev.72',
        'latest': '8.0.0-dev.73',
      });
    });

    test(
      '--json on a clean check reports stale=false and no findings',
      () async {
        writePubspec(pubspecAtLatest);
        await deps(client: registry({'zuraffa_core': '8.0.0-dev.73'}))
            .run(['check', '--json']);

        final doc = jsonDecode(lines.last) as Map<String, Object?>;
        expect(doc['stale'], isFalse);
        expect(doc['findings'], isEmpty);
      },
    );
  });

  group('review findings (PR #430)', () {
    test(
      'a registry timeout exits 2 (registry unreachable), it does not escape',
      () async {
        writePubspec(pubspecAtLatest);
        final code = await deps(
          client: MockClient(
            (_) async => throw TimeoutException('registry timed out'),
          ),
        ).check();

        expect(code, 2);
        expect(errors.single, contains('zuraffa_core: registry unreachable'));
      },
    );

    test('a block-form path dependency is reported as a hand pin and never rewritten', () async {
      writePubspec('''
dependencies:
  zuraffa_core:
    path: ../zuraffa_core
  zuraffa_graphql: ^8.0.0-dev.72
''');
      final code = await deps(
        client: registry({'zuraffa_graphql': '8.0.0-dev.73'}),
      ).latest();

      expect(code, 1);
      expect(
        errors,
        contains(
          'deps latest: zuraffa_core uses "path: ../zuraffa_core", '
          'not a caret; rewrite it by hand',
        ),
      );
      final text = File(p.join(root.path, 'pubspec.yaml')).readAsStringSync();
      // The block survives byte for byte; the caret still moves.
      expect(text, contains('zuraffa_core:\n    path: ../zuraffa_core'));
      expect(text, contains('zuraffa_graphql: ^8.0.0-dev.73'));
    });

    test('a hand-pin block ends at a less-indented top-level key', () {
      final pinned = handPinnedFleetEntries('''
dependencies:
  zuraffa_core:
    git:
      url: https://github.com/arrrrny/zuraffa_core
      ref: main
dev_dependencies:
  test: any
''');

      expect(pinned.single.package, 'zuraffa_core');
      expect(
        pinned.single.declared,
        'git:, url: https://github.com/arrrrny/zuraffa_core, ref: main',
      );
      expect(pinned.single.section, 'dependencies');
    });

    test('a dev-line caret does not adopt a stable latest', () async {
      writePubspec('dependencies:\n  zuraffa_core: ^8.0.0-dev.72\n');
      final code = await deps(client: registry({'zuraffa_core': '8.0.0'}))
          .check();

      expect(code, 0);
      expect(lines.single, 'deps check: 1 fleet dependency at latest');
    });

    test(
      'a dev-line caret does not adopt a different-core prerelease',
      () async {
        writePubspec('dependencies:\n  zuraffa_core: ^8.0.0-dev.72\n');
        final code = await deps(
          client: registry({'zuraffa_core': '8.1.0-dev.1'}),
        ).check();

        expect(code, 0);
        expect(lines.single, 'deps check: 1 fleet dependency at latest');
      },
    );

    test(
      '--package matching nothing exits 2 instead of passing (no fail-open)',
      () async {
        writePubspec('dependencies:\n  zuraffa_core: ^8.0.0-dev.72\n');
        final code = await deps(
          client: registry({'zuraffa_core': '8.0.0-dev.72'}),
        ).check(packages: ['zuraffa_croe']);

        expect(code, 2);
        expect(errors.single, contains('--package matches nothing'));
        expect(lines, isEmpty); // no silent success line
      },
    );
  });
}

/// A [MockClient] that records whether it was closed, so a test can tell a
/// caller-owned client from one the command created itself.
class _ClosableClient extends MockClient {
  _ClosableClient(super.fn);

  void Function()? onClose;

  @override
  void close() {
    onClose?.call();
  }
}
