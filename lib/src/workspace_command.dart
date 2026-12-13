/// The `zci workspace` subcommand: multi-package discovery and local runs.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// Runs one external command and returns its result.
typedef ProcessStep = Future<ProcessResult> Function(
    String executable, List<String> arguments, String workingDirectory);

/// One package a workspace run may touch.
class WorkspacePackage {
  WorkspacePackage({
    required this.name,
    required this.path,
    required this.directory,
    this.dependencies = const <String, String>{},
    this.devDependencies = const <String, String>{},
  });

  /// The `name:` from the package's pubspec.
  final String name;

  /// The package directory relative to the workspace root (`'.'` for the root).
  final String path;

  /// The absolute package directory.
  final String directory;

  /// Production dependencies, name to declared constraint.
  final Map<String, String> dependencies;

  /// Development dependencies, name to declared constraint.
  final Map<String, String> devDependencies;

  /// Whether this package declares Flutter, which decides the test runner.
  ///
  /// A package that only declares `flutter_test` (sdk: flutter) in its
  /// dev_dependencies is still a Flutter package: its tests import
  /// `package:flutter_test`, which `dart test` cannot resolve.
  bool get usesFlutter =>
      dependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter_test');
}

/// Discovers the workspace's packages and runs one operation over them.
class WorkspaceCommand {
  WorkspaceCommand({
    required this.root,
    ProcessStep? runProcess,
    void Function(String)? emit,
    void Function(String)? emitError,
  })  : runProcess = runProcess ?? _run,
        emit = emit ?? stdout.writeln,
        emitError = emitError ?? stderr.writeln;

  /// The workspace root every package path is resolved against.
  final String root;

  /// How commands are executed; tests substitute a recorder.
  final ProcessStep runProcess;

  /// Emits one line of diagnostic output (usage errors go to stderr).
  final void Function(String) emitError;

  /// Emits one line of output.
  final void Function(String) emit;

  static const List<String> operations = <String>[
    'format',
    'analyze',
    'test',
    'all',
  ];

  /// The federated plugin directories a workspace may be laid out with.
  static const List<String> federatedSuffixes = <String>[
    '_platform_interface',
    '_android',
    '_ios',
    '_macos',
    '_windows',
    '_linux',
    '_web',
  ];

  /// The packages this workspace contains, sorted by path.
  ///
  /// Reads the root `pubspec.yaml`'s `workspace:` entries and scans the
  /// conventional federated directories. [packagesGlob] keeps only packages
  /// whose name or relative path matches.
  List<WorkspacePackage> discover({String? packagesGlob}) {
    final rootPubspec = File(p.join(root, 'pubspec.yaml'));
    if (!rootPubspec.existsSync()) return <WorkspacePackage>[];

    final directories = <String>{p.normalize(p.absolute(root))};
    final rootDoc = _readPubspec(rootPubspec.path);
    final workspace = rootDoc == null ? null : rootDoc['workspace'];
    if (workspace is YamlList) {
      for (final entry in workspace) {
        if (entry is! String) continue;
        _addIfPackage(p.join(root, entry), directories);
      }
    }

    for (final entity in Directory(root).listSync()) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      if (name == 'packages') {
        for (final child in entity.listSync()) {
          if (child is Directory && !p.basename(child.path).startsWith('.')) {
            _addIfPackage(child.path, directories);
          }
        }
      } else if (federatedSuffixes.any(name.endsWith)) {
        _addIfPackage(entity.path, directories);
      }
    }

    final packages = <WorkspacePackage>[];
    for (final directory in directories) {
      final package = _readPackage(directory);
      if (package == null) continue;
      if (packagesGlob != null &&
          !_matchesGlob(packagesGlob, package.name) &&
          !_matchesGlob(packagesGlob, package.path)) {
        continue;
      }
      packages.add(package);
    }
    packages.sort((a, b) => a.path.compareTo(b.path));
    return packages;
  }

  /// Orders [packages] so every internal dependency runs before its dependent.
  List<WorkspacePackage> topologicalOrder(List<WorkspacePackage> packages) {
    final byName = <String, WorkspacePackage>{
      for (final package in packages) package.name: package,
    };
    final discoveryIndex = <String, int>{
      for (var i = 0; i < packages.length; i++) packages[i].name: i,
    };
    final dependents = <String, Set<String>>{};
    final indegree = <String, int>{
      for (final package in packages) package.name: 0,
    };
    for (final package in packages) {
      final internal = <String>{
        ...package.dependencies.keys,
        ...package.devDependencies.keys,
      }.where(byName.containsKey).where((name) => name != package.name);
      for (final dependency in internal) {
        dependents.putIfAbsent(dependency, () => <String>{}).add(package.name);
        indegree[package.name] = indegree[package.name]! + 1;
      }
    }

    int byDiscovery(String a, String b) =>
        discoveryIndex[a]!.compareTo(discoveryIndex[b]!);

    final ready = indegree.entries
        .where((entry) => entry.value == 0)
        .map((entry) => entry.key)
        .toList()
      ..sort(byDiscovery);
    final ordered = <WorkspacePackage>[];
    while (ready.isNotEmpty) {
      final name = ready.removeAt(0);
      ordered.add(byName[name]!);
      final children = (dependents[name] ?? const <String>{}).toList()
        ..sort(byDiscovery);
      for (final child in children) {
        indegree[child] = indegree[child]! - 1;
        if (indegree[child] == 0) {
          ready
            ..add(child)
            ..sort(byDiscovery);
        }
      }
    }

    if (ordered.length != packages.length) {
      final remaining =
          packages.where((package) => !ordered.contains(package)).toList();
      emit('workspace: dependency cycle among '
          '${remaining.map((package) => package.name).join(', ')}; '
          'keeping discovery order');
      ordered.addAll(remaining);
    }
    return ordered;
  }

  /// Parses and runs `workspace <format|analyze|test|all> [options]`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption('packages',
          help: 'Only packages whose name or path matches this glob.')
      ..addOption('test-concurrency',
          defaultsTo: '2',
          help: 'Concurrent test files/suites (default 2, the fleet cap).')
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      emitError('workspace: ${error.message}\n\n$parser');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }

    final rest = args.rest;
    if (rest.length != 1 || !operations.contains(rest.single)) {
      emitError('workspace: expected one of ${operations.join(', ')}\n\n'
          '${_usage(parser)}');
      return 2;
    }
    final operation = rest.single;

    final concurrency = int.tryParse(args['test-concurrency'] as String? ?? '');
    if (concurrency == null || concurrency < 1) {
      emitError('workspace: --test-concurrency needs a positive integer');
      return 2;
    }

    final packages = discover(packagesGlob: args['packages'] as String?);
    if (packages.isEmpty) {
      emitError('workspace: no packages discovered under $root');
      return 2;
    }

    for (final package in topologicalOrder(packages)) {
      final steps = operation == 'all'
          ? const <String>['format', 'analyze', 'test']
          : <String>[operation];
      for (final step in steps) {
        final code = await _runOperation(package, step, concurrency);
        if (code != 0) return code;
      }
    }
    return 0;
  }

  Future<int> _runOperation(
      WorkspacePackage package, String operation, int concurrency) async {
    final String executable;
    final List<String> arguments;
    switch (operation) {
      case 'format':
        executable = 'dart';
        arguments = <String>[
          'format',
          '--output=none',
          '--set-exit-if-changed',
          '.',
        ];
      case 'analyze':
        executable = 'dart';
        arguments = <String>['analyze', '--fatal-infos'];
      case 'test':
        if (package.usesFlutter) {
          executable = 'flutter';
          arguments = <String>['test', '--concurrency=$concurrency'];
        } else {
          executable = 'dart';
          arguments = <String>['test', '-j', '$concurrency'];
        }
      default:
        throw StateError('unknown operation $operation');
    }

    emit('workspace: ${package.name} (${package.path}): '
        '$executable ${arguments.join(' ')}');
    final result = await runProcess(executable, arguments, package.directory);
    if (result.exitCode != 0) {
      final output = '${result.stdout}${result.stderr}'.trim();
      if (output.isNotEmpty) emit(output);
      emit('workspace: ${package.name} $operation failed '
          '(exit ${result.exitCode})');
    }
    return result.exitCode;
  }

  String _usage(ArgParser parser) => '''
Usage: zci workspace <format|analyze|test|all> [options]

Discovers the workspace's packages - the root pubspec's workspace: entries and
the federated packages/*, *_platform_interface, *_android, *_ios, *_macos,
*_windows, *_linux and *_web directories - orders them by internal
dependencies, and runs one operation in each:

  format   dart format --output=none --set-exit-if-changed .
  analyze  dart analyze --fatal-infos
  test     flutter test --concurrency=<N> when the package declares Flutter,
           else dart test -j <N>
  all      format, then analyze, then test, per package

${parser.usage}''';

  void _addIfPackage(String candidate, Set<String> directories) {
    final directory = p.normalize(p.absolute(p.join(root, candidate)));
    if (File(p.join(directory, 'pubspec.yaml')).existsSync()) {
      directories.add(directory);
    }
  }

  WorkspacePackage? _readPackage(String directory) {
    final doc = _readPubspec(p.join(directory, 'pubspec.yaml'));
    if (doc == null) return null;
    final name = doc['name'];
    if (name is! String) return null;
    final relative = p.relative(directory, from: p.absolute(root));
    return WorkspacePackage(
      name: name,
      path: relative.isEmpty ? '.' : p.normalize(relative),
      directory: directory,
      dependencies: _dependencyNames(doc['dependencies']),
      devDependencies: _dependencyNames(doc['dev_dependencies']),
    );
  }

  static YamlMap? _readPubspec(String path) {
    final file = File(path);
    if (!file.existsSync()) return null;
    try {
      final doc = loadYaml(file.readAsStringSync());
      return doc is YamlMap ? doc : null;
    } on YamlException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  static Map<String, String> _dependencyNames(Object? value) {
    if (value is! YamlMap) return const <String, String>{};
    return <String, String>{
      for (final entry in value.entries)
        if (entry.key is String) entry.key as String: '${entry.value}',
    };
  }

  /// A tiny glob matcher: `**` crosses directories, `*` and `?` do not.
  static bool _matchesGlob(String pattern, String value) {
    final buffer = StringBuffer('^');
    for (var i = 0; i < pattern.length; i++) {
      final character = pattern[i];
      if (character == '*') {
        if (i + 1 < pattern.length && pattern[i + 1] == '*') {
          buffer.write('.*');
          i += 1;
        } else {
          buffer.write('[^/]*');
        }
      } else if (character == '?') {
        buffer.write('[^/]');
      } else {
        buffer.write(RegExp.escape(character));
      }
    }
    buffer.write(r'$');
    return RegExp(buffer.toString()).hasMatch(value);
  }

  static Future<ProcessResult> _run(
          String executable, List<String> arguments, String workingDirectory) =>
      Process.run(executable, arguments, workingDirectory: workingDirectory);
}
