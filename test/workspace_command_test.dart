import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/progress.dart';
import 'package:zuraffa_ci/src/workspace_command.dart'
    show pubspecDeclaresFlutter;
import 'package:zuraffa_ci/zuraffa_ci.dart';

void write(String root, String relative, String content) {
  final file = File(p.join(root, relative));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}

void main() {
  late Directory root;
  late Directory cache;
  late List<List<String>> calls;
  late List<String> lines;
  late List<String> errors;

  Future<ProcessResult> fakeRun(
    String executable,
    List<String> arguments,
    String directory,
  ) async {
    calls.add(<String>[
      executable,
      ...arguments,
      '@${p.relative(directory, from: root.path)}',
    ]);
    return ProcessResult(calls.length, 0, '', '');
  }

  WorkspaceCommand command({
    ProcessStep? runProcess,
    Directory Function()? makeCacheDir,
  }) => WorkspaceCommand(
    root: root.path,
    runProcess: runProcess ?? fakeRun,
    emit: lines.add,
    emitError: errors.add,
    makeCacheDir: makeCacheDir ?? () => cache,
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_wscmd_');
    cache = Directory.systemTemp.createTempSync('zuraffa_ci_wscmd_cache_');
    calls = <List<String>>[];
    lines = <String>[];
    errors = <String>[];
  });

  tearDown(() {
    root.deleteSync(recursive: true);
    cache.deleteSync(recursive: true);
  });

  void seedWorkspace() {
    // Root package: a Pub Workspace listing two members, plus a federated
    // plugin laid out the conventional way.
    write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/core
  - packages/ui
dependencies:
  demo_platform_interface: ^1.0.0
  ui_kit: ^1.0.0
''');
    write(root.path, 'packages/core/pubspec.yaml', '''
name: core
version: 1.0.0
dev_dependencies:
  flutter:
    sdk: flutter
''');
    write(root.path, 'packages/ui/pubspec.yaml', '''
name: ui_kit
version: 1.0.0
dependencies:
  core: ^1.0.0
''');
    write(root.path, 'demo_platform_interface/pubspec.yaml', '''
name: demo_platform_interface
version: 1.0.0
''');
    write(root.path, 'demo_android/pubspec.yaml', '''
name: demo_android
version: 1.0.0
dependencies:
  demo_platform_interface: ^1.0.0
''');
    // Not a package: no pubspec. Never discovered.
    Directory(p.join(root.path, 'packages', 'empty'))
        .createSync(recursive: true);
    // Not a conventional federated directory. Never discovered.
    write(root.path, 'unrelated/pubspec.yaml', 'name: unrelated\n');
  }

  group('discovery', () {
    test('reads workspace entries and conventional federated directories', () {
      seedWorkspace();

      final packages = command().discover();
      final names = packages.map((package) => package.name).toList();

      expect(
        names,
        containsAll(<String>[
          'demo',
          'core',
          'ui_kit',
          'demo_platform_interface',
          'demo_android',
        ]),
      );
      expect(names, isNot(contains('unrelated')));
      expect(names, isNot(contains('empty')));
      // The root package is a member too, and is not duplicated.
      expect(names.where((name) => name == 'demo').length, 1);
      expect(
        packages.firstWhere((package) => package.name == 'demo').path,
        '.',
      );
    });

    test('packages below example, verification and apps are discovered', () {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'example/pubspec.yaml', 'name: demo_example\n');
      write(root.path, 'example/nested/pubspec.yaml', 'name: demo_nested\n');
      write(root.path, 'verification/pubspec.yaml', 'name: demo_verify\n');
      write(root.path, 'apps/mobile/pubspec.yaml', 'name: demo_mobile\n');
      write(
        root.path,
        'apps/mobile/build/generated/pubspec.yaml',
        'name: ignored_build\n',
      );
      write(root.path, 'apps/.hidden/pubspec.yaml', 'name: ignored_hidden\n');

      final names = command().discover().map((package) => package.name);
      expect(
        names,
        containsAll(<String>[
          'demo_example',
          'demo_nested',
          'demo_verify',
          'demo_mobile',
        ]),
      );
      expect(names, isNot(contains('ignored_build')));
      expect(names, isNot(contains('ignored_hidden')));
    });

    test('a package listed twice is discovered once', () {
      seedWorkspace();
      write(root.path, 'pubspec.yaml', '''
name: demo
workspace:
  - packages/core
  - ./packages/core
  - demo_platform_interface
''');

      final packages = command().discover();
      final core = packages.where((package) => package.name == 'core');
      expect(core.length, 1);
    });

    test('--packages filters by name or path glob', () {
      seedWorkspace();

      expect(
        command()
            .discover(packagesGlob: 'ui_kit')
            .map((package) => package.name),
        <String>['ui_kit'],
      );
      expect(
        command()
            .discover(packagesGlob: 'packages/*')
            .map((package) => package.name),
        <String>['core', 'ui_kit'],
      );
      expect(
        command()
            .discover(packagesGlob: 'demo_*')
            .map((package) => package.name),
        unorderedEquals(<String>['demo_platform_interface', 'demo_android']),
      );
    });
  });

  group('topological order', () {
    test('internal dependencies run before their dependents', () {
      seedWorkspace();

      final ordered = command().topologicalOrder(command().discover());
      int at(String name) =>
          ordered.indexWhere((package) => package.name == name);

      expect(at('core'), lessThan(at('ui_kit')));
      expect(at('ui_kit'), lessThan(at('demo')));
      expect(at('demo_platform_interface'), lessThan(at('demo_android')));
      expect(at('demo_platform_interface'), lessThan(at('demo')));
    });

    test('a dependency cycle keeps every package and warns', () {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'packages/a/pubspec.yaml', '''
name: a
dependencies:
  b: any
''');
      write(root.path, 'packages/b/pubspec.yaml', '''
name: b
dependencies:
  a: any
''');

      final packages = command().discover();
      final ordered = command().topologicalOrder(packages);

      expect(
        ordered.map((package) => package.name),
        containsAll(<String>['demo', 'a', 'b']),
      );
      expect(lines.join('\n'), contains('cycle'));
    });
  });

  group('SDK runner selection', () {
    test('flutter in a package selects flutter test with the cap', () async {
      seedWorkspace();

      expect(await command().run(<String>['test']), 0);

      final rendered = calls.map((call) => call.join(' ')).toList();
      expect(rendered, contains('flutter test --concurrency=2 @packages/core'));
      expect(rendered, contains('dart test -j 2 @packages/ui'));
    });

    test('flutter_test in dev_dependencies selects flutter test', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\n');
      write(root.path, 'packages/onlytest/pubspec.yaml', '''
name: onlytest
dev_dependencies:
  flutter_test:
    sdk: flutter
''');

      expect(await command().run(<String>['test']), 0);

      final rendered = calls.map((call) => call.join(' ')).toList();
      expect(
        rendered,
        contains('flutter test --concurrency=2 @packages/onlytest'),
      );
    });

    test('flutter_test in dependencies alone still declares Flutter', () {
      // Either key in either section is enough: `||` between the two lookups
      // must stay a disjunction, not become "and not the second".
      for (final section in <String>['dependencies', 'dev_dependencies']) {
        expect(
          pubspecDeclaresFlutter(<String, Object>{
            section: <String, Object>{'flutter_test': 'any'},
          }),
          isTrue,
          reason: '$section.flutter_test is a Flutter package',
        );
      }
      expect(
        pubspecDeclaresFlutter(<String, Object>{
          'dependencies': <String, Object>{'http': 'any'},
        }),
        isFalse,
      );
    });

    test('--test-concurrency overrides the default', () async {
      seedWorkspace();

      expect(
        await command().run(<String>['test', '--test-concurrency', '4']),
        0,
      );
      expect(calls.any((call) => call.contains('--concurrency=4')), isTrue);
      expect(
        calls.any((call) => call.contains('-j') && call.contains('4')),
        isTrue,
      );
    });

    test('a bad concurrency is a usage error', () async {
      seedWorkspace();

      expect(
        await command().run(<String>['test', '--test-concurrency', '0']),
        2,
      );
      expect(calls, isEmpty);
    });
  });

  group('operations', () {
    test('format runs dart format in every package', () async {
      seedWorkspace();

      expect(await command().run(<String>['format']), 0);

      final formats = calls.where(
        (call) => call[0] == 'dart' && call[1] == 'format',
      );
      expect(formats.length, 5);
      expect(formats.first.sublist(0, 4), <String>[
        'dart',
        'format',
        '--output=none',
        '--set-exit-if-changed',
      ]);
    });

    test('analyze runs dart analyze --fatal-infos in every package', () async {
      seedWorkspace();

      expect(await command().run(<String>['analyze']), 0);

      final analyzes = calls.where(
        (call) => call[0] == 'dart' && call[1] == 'analyze',
      );
      expect(analyzes.length, 4);
      expect(analyzes.first.sublist(0, 3), <String>[
        'dart',
        'analyze',
        '--fatal-infos',
      ]);
    });

    test('a Flutter package is analyzed by flutter analyze', () async {
      seedWorkspace();

      expect(await command().run(<String>['analyze']), 0);

      final rendered = calls.map((call) => call.join(' ')).toList();
      expect(
        rendered,
        contains('flutter analyze --fatal-infos @packages/core'),
      );
      expect(rendered, contains('dart analyze --fatal-infos @packages/ui'));
    });

    test('pub-get and pub-upgrade resolve each package with its SDK', () async {
      seedWorkspace();

      expect(await command().run(<String>['pub-get']), 0);
      final got = calls.map((call) => call.join(' ')).toList();
      expect(got, contains('flutter pub get @packages/core'));
      expect(got, contains('dart pub get @packages/ui'));

      calls.clear();
      expect(await command().run(<String>['pub-upgrade']), 0);
      final upgraded = calls.map((call) => call.join(' ')).toList();
      expect(upgraded, contains('flutter pub upgrade @packages/core'));
      expect(upgraded, contains('dart pub upgrade @packages/ui'));
    });

    test('all runs format, analyze, test per package in that order', () async {
      seedWorkspace();

      expect(await command().run(<String>['all']), 0);

      // The first package in the order runs exactly its three operations.
      final core = calls
          .where((call) => call.last == '@packages/core')
          .map((call) => <String>[call[0], call[1]]);
      expect(core, <List<String>>[
        <String>['dart', 'format'],
        <String>['flutter', 'analyze'],
        <String>['flutter', 'test'],
      ]);
    });

    test(
      'an operation is announced, and a failure prints its output',
      () async {
        seedWorkspace();
        Future<ProcessResult> failing(
          String executable,
          List<String> arguments,
          String directory,
        ) async {
          calls.add(<String>[executable, ...arguments]);
          return ProcessResult(0, 1, 'boom', 'err');
        }

        expect(await command(runProcess: failing).run(<String>['format']), 1);
        expect(
          lines.first,
          matches(
            RegExp(
              r'^workspace: \S+ \(.*\): dart format --output=none '
              r'--set-exit-if-changed \.$',
            ),
          ),
        );
        expect(lines.join('\n'), contains('boom'));
        expect(lines.last, contains('format failed (exit 1)'));
      },
    );

    test('a failing command fails the run and stops the chain', () async {
      seedWorkspace();
      var seen = 0;
      Future<ProcessResult> failing(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        seen += 1;
        return ProcessResult(
          seen,
          arguments.contains('analyze') ? 1 : 0,
          '',
          arguments.contains('analyze') ? 'error: boom' : '',
        );
      }

      expect(await command(runProcess: failing).run(<String>['all']), 1);
      // fail-fast: format, analyze, then nothing for the first package.
      expect(seen, 2);
      expect(lines.join('\n'), contains('boom'));
    });

    test('an unknown operation is a usage error', () async {
      seedWorkspace();
      expect(await command().run(<String>['nope']), 2);
      expect(calls, isEmpty);
    });

    test('a builtin operation rejects forwarded arguments', () async {
      seedWorkspace();
      expect(await command().run(<String>['format', 'typo']), 2);
      expect(calls, isEmpty);
      expect(errors.join('\n'), contains('takes no arguments'));
    });

    test(
      '--parallel overlaps independent packages and respects needs',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
        write(root.path, 'packages/b/pubspec.yaml', 'name: b\n');
        write(
          root.path,
          'packages/c/pubspec.yaml',
          'name: c\ndependencies:\n  a: any\n',
        );
        final timeline = <String>[];
        Future<ProcessResult> slow(
          String executable,
          List<String> arguments,
          String directory,
        ) async {
          final name = directory == root.path ? 'demo' : p.basename(directory);
          timeline.add('start $name');
          await Future<void>.delayed(
            name == 'a'
                ? const Duration(milliseconds: 80)
                : const Duration(milliseconds: 30),
          );
          timeline.add('end $name');
          return ProcessResult(0, 0, '', '');
        }

        expect(
          await command(runProcess: slow)
              .run(<String>['format', '--parallel', '2']),
          0,
        );
        // b starts while a still runs; c waits for a, which it depends on.
        expect(
          timeline.indexOf('start b'),
          lessThan(timeline.indexOf('end a')),
        );
        expect(
          timeline.indexOf('start c'),
          greaterThan(timeline.indexOf('end a')),
        );
        expect(timeline.where((line) => line.startsWith('end ')), hasLength(4));

        timeline.clear();
        expect(await command(runProcess: slow).run(<String>['format']), 0);
        expect(timeline, <String>[
          'start demo',
          'end demo',
          'start a',
          'end a',
          'start b',
          'end b',
          'start c',
          'end c',
        ]);
      },
    );

    test(
      '--parallel reports a failure and waits for the started packages',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\n');
        write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
        write(root.path, 'packages/b/pubspec.yaml', 'name: b\n');
        final started = <String>[];
        var completed = 0;
        Future<ProcessResult> failing(
          String executable,
          List<String> arguments,
          String directory,
        ) async {
          final name = directory == root.path ? 'demo' : p.basename(directory);
          started.add(name);
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return ProcessResult(0, completed++ == 0 ? 3 : 0, '', '');
        }

        // Serial: the first package fails, nothing else starts.
        expect(
          await command(runProcess: failing)
              .run(<String>['format', '--parallel', '1']),
          3,
        );
        expect(started, <String>['demo']);

        // Parallel: both slots have started before the failure is known; the
        // run still waits for them and returns the failing code.
        started.clear();
        completed = 0;
        expect(
          await command(runProcess: failing)
              .run(<String>['format', '--parallel', '2']),
          3,
        );
        expect(started, containsAll(<String>['demo', 'a']));
        expect(started.toSet(), hasLength(started.length));
      },
    );

    test('--parallel needs a positive integer', () async {
      seedWorkspace();
      expect(await command().run(<String>['format', '--parallel', '0']), 2);
      expect(calls, isEmpty);
    });

    test('no pubspec at the root is a config error', () async {
      expect(await command().run(<String>['format']), 2);
      expect(calls, isEmpty);
    });
  });

  group('mutation edges', () {
    test('a dot directory under packages/ is not discovered', () {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(root.path, 'packages/.hidden/pubspec.yaml', 'name: hidden\n');
      expect(
        command().discover().map((package) => package.name),
        isNot(contains('hidden')),
      );
    });

    test('a non-string workspace entry does not drop the string ones', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - 42
  - vendor/core
''');
      write(
        root.path,
        'vendor/core/pubspec.yaml',
        'name: core\nversion: 1.0.0\n',
      );
      expect(
        command().discover().map((package) => package.name),
        contains('core'),
      );
    });

    test('discovery is sorted by path', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/zeta
  - packages/alpha
''');
      write(root.path, 'packages/zeta/pubspec.yaml', 'name: zeta\n');
      write(root.path, 'packages/alpha/pubspec.yaml', 'name: alpha\n');
      expect(
        command().discover().map((package) => package.path).toList(),
        <String>['.', 'packages/alpha', 'packages/zeta'],
      );
    });

    test('a single star does not cross a slash', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/ui
''');
      write(
        root.path,
        'packages/ui/pubspec.yaml',
        'name: ui_kit\nversion: 1.0.0\n',
      );
      expect(command().discover(packagesGlob: 'packages*ui'), isEmpty);
    });

    test('a question mark does not cross a slash', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/core
''');
      write(
        root.path,
        'packages/core/pubspec.yaml',
        'name: core\nversion: 1.0.0\n',
      );
      expect(command().discover(packagesGlob: 'packages?core'), isEmpty);
    });

    test('a question mark matches an ordinary character', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/ui
''');
      write(
        root.path,
        'packages/ui/pubspec.yaml',
        'name: ui_kit\nversion: 1.0.0\n',
      );
      expect(
        command()
            .discover(packagesGlob: 'ui?kit')
            .map((package) => package.name),
        contains('ui_kit'),
      );
    });

    test('double star crosses directories', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/ui
''');
      write(
        root.path,
        'packages/ui/pubspec.yaml',
        'name: ui_kit\nversion: 1.0.0\n',
      );
      // `**` at the start of the pattern: the one position where the branch's
      // index advance is unambiguous.
      expect(
        command().discover(packagesGlob: '**ui').map((package) => package.path),
        contains('packages/ui'),
      );
    });

    test('the glob is anchored at both ends', () {
      write(root.path, 'pubspec.yaml', '''
name: demo
version: 1.0.0
workspace:
  - packages/core_extra
''');
      write(
        root.path,
        'packages/core_extra/pubspec.yaml',
        'name: core_extra\nversion: 1.0.0\n',
      );
      expect(command().discover(packagesGlob: 'core'), isEmpty);
    });

    test('--help prints the usage', () async {
      expect(await command().run(<String>['--help']), 0);
      final text = lines.join('\n');
      expect(text, contains('Usage: zci workspace <operation> [options]'));
      expect(
        text,
        contains(
          "Discovers the workspace's packages - the root pubspec's "
          'workspace: entries,',
        ),
      );
      expect(
        text,
        contains(
          'the federated packages/*, *_platform_interface, *_android, '
          '*_ios, *_macos,',
        ),
      );
      expect(text, contains('and every package below example/,'));
      expect(
        text,
        contains(
          'format      dart format --output=none '
          '--set-exit-if-changed .',
        ),
      );
      expect(text, contains('analyze     flutter analyze --fatal-infos'));
      expect(text, contains('else dart test -j <N>'));
      expect(text, contains('pub-get     dart pub get'));
      expect(text, contains('sip run pub get --enforce-lockfile'));
      expect(
        text,
        contains('Concurrent test files/suites (default 2, the fleet cap).'),
      );
    });

    test('an unknown flag names the parser error', () async {
      expect(await command().run(<String>['--nope']), 2);
      expect(errors.join('\n'), contains('workspace:'));
    });

    test('an unknown operation prints the usage on the error sink', () async {
      expect(await command().run(<String>['nope']), 2);
      expect(
        errors.join('\n'),
        contains('workspace: unknown operation nope (no scripts.yaml'),
      );
    });

    test('a bad --test-concurrency is named', () async {
      expect(
        await command().run(<String>['format', '--test-concurrency', '0']),
        2,
      );
      expect(
        errors.join('\n'),
        contains('workspace: --test-concurrency needs a positive integer'),
      );
    });

    test('no discovered packages is named', () async {
      // No root pubspec: discovery has nothing to add.
      expect(await command().run(<String>['format']), 2);
      expect(
        errors.join('\n'),
        contains('workspace: no packages discovered under ${root.path}'),
      );
    });
  });

  group('scripts.yaml delegation', () {
    test(
      'a non-builtin operation runs the sip task with forwarded args',
      () async {
        write(root.path, 'scripts.yaml', '''
pub:
  get:
    (command):
      - dart pub get \${{ --enforce-lockfile }}
''');

        expect(
          await command().run(<String>['pub:get', '--', '--enforce-lockfile']),
          0,
        );
        expect(calls.single, <String>[
          'sip',
          'run',
          'pub',
          'get',
          '--enforce-lockfile',
          '@.',
        ]);
        expect(lines.join('\n'), contains('workspace: sip run pub get'));
      },
    );

    test('an unknown task in scripts.yaml is a usage error', () async {
      write(root.path, 'scripts.yaml', 'analyze:\n  (command): dart analyze\n');

      expect(await command().run(<String>['missing']), 2);
      expect(calls, isEmpty);
      expect(errors.join('\n'), contains('no runnable task "missing"'));
    });

    test('a subtree with no command is not runnable', () async {
      write(root.path, 'scripts.yaml', 'pub:\n  get: dart pub get\n');

      expect(await command().run(<String>['pub']), 2);
      expect(calls, isEmpty);
    });

    test('a missing scripts.yaml is a usage error', () async {
      expect(await command().run(<String>['nope']), 2);
      expect(errors.join('\n'), contains('no scripts.yaml'));
    });

    test('a missing sip binary points at sip_cli', () async {
      write(root.path, 'scripts.yaml', 'lint: dart analyze\n');
      Future<ProcessResult> noSip(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        throw ProcessException(executable, arguments, 'not found');
      }

      expect(await command(runProcess: noSip).run(<String>['lint']), 2);
      expect(errors.join('\n'), contains('dart pub global activate sip_cli'));
    });

    test('a failing sip task reports its output and code', () async {
      write(root.path, 'scripts.yaml', 'lint: dart analyze\n');
      Future<ProcessResult> failing(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        return ProcessResult(0, 1, 'bad', 'worse');
      }

      expect(await command(runProcess: failing).run(<String>['lint']), 1);
      expect(lines.join('\n'), contains('bad'));
      expect(lines.join('\n'), contains('sip lint failed (exit 1)'));
    });
  });

  group('progress', () {
    test('reports each package step against the total', () async {
      write(
        root.path,
        'pubspec.yaml',
        'name: root\nworkspace:\n  - packages/a\n  - packages/b\n',
      );
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
      write(root.path, 'packages/b/pubspec.yaml', 'name: b\n');

      final code = await command().run(<String>['format']);

      expect(code, 0);
      final progress = errors
          .where((line) => line.startsWith('[workspace]'))
          .toList();
      expect(progress, isNotEmpty);
      expect(
        progress.any((line) => line.contains('3/3 steps')),
        isTrue,
        reason: progress.join('\n'),
      );
      expect(progress.last, startsWith('[workspace] summary:'));
    });

    test(
      'records its duration and feeds the previous run into the first ETA',
      () async {
        write(
          root.path,
          'pubspec.yaml',
          'name: root\nworkspace:\n  - packages/a\n',
        );
        write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
        final historyFile = File(p.join(cache.path, 'progress-history.json'));
        final key = progressHistoryKey('workspace:format', root.path);
        final otherKey = progressHistoryKey('workspace:test', root.path);
        historyFile.writeAsStringSync(
          jsonEncode(<String, Object?>{
            key: <String, Object?>{
              'durationMs': 1800000,
              'recordedAt': '2026-12-18T00:00:00.000Z',
            },
            otherKey: <String, Object?>{
              'durationMs': 5400000,
              'recordedAt': '2026-12-18T00:00:00.000Z',
            },
          }),
        );

        expect(await command().run(<String>['format']), 0);

        final progress = errors
            .where((line) => line.startsWith('[workspace]'))
            .toList();
        expect(
          progress.any(
            (line) => line.contains('ETA ') && !line.contains('ETA unknown'),
          ),
          isTrue,
          reason: progress.join('\n'),
        );
        final entries =
            jsonDecode(historyFile.readAsStringSync()) as Map<String, Object?>;
        expect(
          (entries[key] as Map<String, Object?>)['durationMs'],
          isNot(1800000),
          reason: 'the completed run replaced the seeded entry',
        );
        expect(
          (entries[otherKey] as Map<String, Object?>)['durationMs'],
          5400000,
          reason: 'another sub-operation never reads or replaces this entry',
        );
      },
    );

    test('a failed run records nothing', () async {
      write(
        root.path,
        'pubspec.yaml',
        'name: root\nworkspace:\n  - packages/a\n',
      );
      write(root.path, 'packages/a/pubspec.yaml', 'name: a\n');
      Future<ProcessResult> failing(
        String executable,
        List<String> arguments,
        String directory,
      ) async => ProcessResult(0, 1, 'bad', '');

      expect(await command(runProcess: failing).run(<String>['format']), 1);
      expect(
        File(p.join(cache.path, 'progress-history.json')).existsSync(),
        isFalse,
      );
    });
  });

  group('issue 318: environment.flutter and generated files', () {
    test('pubspecDeclaresFlutter recognizes environment.flutter', () {
      expect(
        pubspecDeclaresFlutter(<String, Object>{
          'environment': <String, Object>{'flutter': '>=3.24.0'},
        }),
        isTrue,
        reason: 'a federated plugin root declares flutter in environment',
      );
      expect(
        pubspecDeclaresFlutter(<String, Object>{
          'environment': <String, Object>{'sdk': '>=3.0.0'},
        }),
        isFalse,
        reason: 'an environment without flutter is not a Flutter package',
      );
    });

    test(
      'a package declaring only environment.flutter uses flutter pub get',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
        write(root.path, 'packages/core/pubspec.yaml', '''
name: core
version: 1.0.0
environment:
  flutter: '>=3.24.0'
''');

        final core = command().discover().firstWhere(
          (package) => package.name == 'core',
        );
        expect(core.usesFlutter, isTrue);

        expect(await command().run(<String>['pub-get']), 0);
        final rendered = calls.map((call) => call.join(' ')).toList();
        expect(rendered, contains('flutter pub get @packages/core'));
      },
    );

    test('workspace format skips generated .zorphy.dart files', () async {
      write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
      write(
        root.path,
        'packages/core/pubspec.yaml',
        'name: core\nversion: 1.0.0\n',
      );
      write(root.path, 'packages/core/lib/foo.dart', 'void foo() {}\n');
      write(root.path, 'packages/core/lib/foo.zorphy.dart', '// generated\n');

      expect(await command().run(<String>['format']), 0);

      final coreFormat = calls
          .where(
            (call) =>
                call[0] == 'dart' &&
                call[1] == 'format' &&
                call.last == '@packages/core',
          )
          .single;
      // After the flags the arguments are the files to format: foo.dart
      // yes, the generated foo.zorphy.dart no.
      final formatted = coreFormat.sublist(4);
      expect(formatted, isNotEmpty);
      expect(formatted.any((file) => file.endsWith('foo.dart')), isTrue);
      expect(
        formatted.any((file) => file.endsWith('.zorphy.dart')),
        isFalse,
        reason: 'generated *.zorphy.dart files are excluded from format',
      );
    });

    test(
      'a directory symlink cycle under apps/ does not hang discover()',
      () async {
        write(root.path, 'pubspec.yaml', 'name: demo\nversion: 1.0.0\n');
        write(root.path, 'apps/mobile/pubspec.yaml', 'name: demo_mobile\n');
        write(root.path, 'apps/loop/pubspec.yaml', 'name: demo_loop\n');
        Link(p.join(root.path, 'apps', 'loop', 'back'))
            .createSync(p.join(root.path, 'apps'));

        // The cycle would recurse through the symlink; run discover in an
        // isolate with a timeout so a regression fails instead of hanging.
        final rootPath = root.path;
        final names = await Isolate.run(() {
          final command = WorkspaceCommand(
            root: rootPath,
            runProcess: (executable, arguments, directory) async =>
                ProcessResult(0, 0, '', ''),
            emit: (_) {},
            emitError: (_) {},
          );
          return command.discover().map((package) => package.name).toList();
        }).timeout(const Duration(seconds: 30));

        expect(names, contains('demo_mobile'));
        expect(names, contains('demo_loop'));
        // The cycle must not duplicate packages: the fixed walker never
        // re-enters the symlinked directory, so exactly three packages.
        expect(names.toSet(), {
          'demo',
          'demo_loop',
          'demo_mobile',
        }, reason: 'the symlink cycle must not duplicate packages');
        expect(names.length, 3);
      },
    );
  });

  group('CLI surface (invalid option)', () {
    test(
      'a malformed option prints parser usage, not Instance of ArgParser',
      () async {
        final code = await command().run(<String>['--bogus-flag']);
        final err = errors.join('\n');

        expect(code, 2);
        expect(err, isNot(contains("Instance of 'ArgParser'")));
        expect(err, contains('--packages'));
      },
    );
  });
}
