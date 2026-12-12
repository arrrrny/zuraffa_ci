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
  late List<List<String>> calls;
  late List<String> lines;

  Future<ProcessResult> fakeRun(
      String executable, List<String> arguments, String directory) async {
    calls.add(<String>[
      executable,
      ...arguments,
      '@${p.relative(directory, from: root.path)}',
    ]);
    return ProcessResult(calls.length, 0, '', '');
  }

  WorkspaceCommand command({ProcessStep? runProcess}) => WorkspaceCommand(
        root: root.path,
        runProcess: runProcess ?? fakeRun,
        emit: lines.add,
      );

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_wscmd_');
    calls = <List<String>>[];
    lines = <String>[];
  });

  tearDown(() => root.deleteSync(recursive: true));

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
          ]));
      expect(names, isNot(contains('unrelated')));
      expect(names, isNot(contains('empty')));
      // The root package is a member too, and is not duplicated.
      expect(names.where((name) => name == 'demo').length, 1);
      expect(
          packages.firstWhere((package) => package.name == 'demo').path, '.');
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

      expect(ordered.map((package) => package.name),
          containsAll(<String>['demo', 'a', 'b']));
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
      expect(rendered,
          contains('flutter test --concurrency=2 @packages/onlytest'));
    });

    test('--test-concurrency overrides the default', () async {
      seedWorkspace();

      expect(
        await command().run(<String>['test', '--test-concurrency', '4']),
        0,
      );
      expect(calls.any((call) => call.contains('--concurrency=4')), isTrue);
      expect(calls.any((call) => call.contains('-j') && call.contains('4')),
          isTrue);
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

      final formats =
          calls.where((call) => call[0] == 'dart' && call[1] == 'format');
      expect(formats.length, 5);
      expect(
        formats.first.sublist(0, 4),
        <String>['dart', 'format', '--output=none', '--set-exit-if-changed'],
      );
    });

    test('analyze runs dart analyze --fatal-infos in every package', () async {
      seedWorkspace();

      expect(await command().run(<String>['analyze']), 0);

      final analyzes =
          calls.where((call) => call[0] == 'dart' && call[1] == 'analyze');
      expect(analyzes.length, 5);
      expect(analyzes.first.sublist(0, 3),
          <String>['dart', 'analyze', '--fatal-infos']);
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
        <String>['dart', 'analyze'],
        <String>['flutter', 'test'],
      ]);
    });

    test('a failing command fails the run and stops the chain', () async {
      seedWorkspace();
      var seen = 0;
      Future<ProcessResult> failing(
          String executable, List<String> arguments, String directory) async {
        seen += 1;
        return ProcessResult(seen, arguments.contains('analyze') ? 1 : 0, '',
            arguments.contains('analyze') ? 'error: boom' : '');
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

    test('no pubspec at the root is a config error', () async {
      expect(await command().run(<String>['format']), 2);
      expect(calls, isEmpty);
    });
  });
}
