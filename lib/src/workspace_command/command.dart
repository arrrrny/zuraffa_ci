part of '../workspace_command.dart';

/// Discovers the workspace's packages and runs one operation over them.
class WorkspaceCommand {
  WorkspaceCommand({
    required this.root,
    ProcessStep? runProcess,
    Directory Function()? makeCacheDir,
    void Function(String)? emit,
    void Function(String)? emitError,
  }) : runProcess = runProcess ?? processRun,
       _makeCacheDir = makeCacheDir ?? defaultUserCacheDir,
       emit = emit ?? stdout.writeln,
       emitError = emitError ?? stderr.writeln;

  /// The workspace root every package path is resolved against.
  final String root;

  /// Where the user cache lives (the run history); tests point it at a
  /// temporary directory.
  final Directory Function() _makeCacheDir;

  /// How commands are executed; tests substitute a recorder.
  final ProcessStep runProcess;

  /// Emits one line of diagnostic output (usage errors go to stderr).
  final void Function(String) emitError;

  /// Emits one line of output.
  final void Function(String) emit;

  /// Progress sink for long workspace runs; null when progress is off.
  ProgressReporter? _progress;
  int _progressDone = 0;
  int _progressTotal = 0;

  /// The completed-run history behind the fallback ETA, and its key.
  ProgressHistory? _history;
  String? _historyKey;
  Duration Function() _elapsed = () => Duration.zero;

  static const List<String> operations = <String>[
    'format',
    'analyze',
    'test',
    'all',
    'pub-get',
    'pub-upgrade',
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

    for (final entity in Directory(root).listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.')) continue;
      if (name == 'packages') {
        for (final child in entity.listSync(followLinks: false)) {
          if (child is Directory && !p.basename(child.path).startsWith('.')) {
            _addIfPackage(child.path, directories);
          }
        }
      } else if (federatedSuffixes.any(name.endsWith)) {
        _addIfPackage(entity.path, directories);
      }
    }

    // Nested example/verification/app trees: a monorepo keeps runnable
    // packages below them (`example/`, `verification/`, `apps/`), sometimes
    // more than one level down.
    for (final nested in const <String>['example', 'verification', 'apps']) {
      _addPackagesBelow(p.join(root, nested), directories);
    }

    final packages = <WorkspacePackage>[];
    for (final directory in directories) {
      final package = _readPackage(directory);
      if (package == null) continue;
      if (packagesGlob != null &&
          !matchesGlob(packagesGlob, package.name) &&
          !matchesGlob(packagesGlob, package.path)) {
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

    final ready =
        indegree.entries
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
      final remaining = packages
          .where((package) => !ordered.contains(package))
          .toList();
      emit(
        'workspace: dependency cycle among '
        '${remaining.map((package) => package.name).join(', ')}; '
        'keeping discovery order',
      );
      ordered.addAll(remaining);
    }
    return ordered;
  }

  /// Parses and runs `workspace <operation|task> [options]`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'packages',
        help: 'Only packages whose name or path matches this glob.',
      )
      ..addOption(
        'test-concurrency',
        defaultsTo: '2',
        help: 'Concurrent test files/suites (default 2, the fleet cap).',
      )
      ..addOption(
        'parallel',
        abbr: 'j',
        defaultsTo: '1',
        help: 'How many independent packages run at once (default 1).',
      )
      ..addOption(
        'progress',
        allowed: const <String>['auto', 'plain', 'json', 'none'],
        defaultsTo: 'auto',
        help: 'Progress rendering on the diagnostic stream.',
      )
      ..addOption(
        'progress-file',
        valueHelp: 'path',
        help: 'Also write the latest status snapshot to this path.',
      )
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      emitError('workspace: ${error.message}\n\n${parser.usage}');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }

    final rest = args.rest;
    if (rest.isEmpty) {
      emitError(
        'workspace: expected one of ${operations.join(', ')}, '
        'or a scripts.yaml task\n\n${_usage(parser)}',
      );
      return 2;
    }
    final operation = rest.first;
    final forwarded = rest.sublist(1);

    final concurrency = int.tryParse(args['test-concurrency'] as String? ?? '');
    if (concurrency == null || concurrency < 1) {
      emitError('workspace: --test-concurrency needs a positive integer');
      return 2;
    }
    final parallelism = int.tryParse(args['parallel'] as String? ?? '');
    if (parallelism == null || parallelism < 1) {
      emitError('workspace: --parallel needs a positive integer');
      return 2;
    }

    if (!operations.contains(operation)) {
      return _runScriptTask(operation, forwarded);
    }
    if (forwarded.isNotEmpty) {
      emitError(
        'workspace: $operation takes no arguments: ${forwarded.join(' ')}',
      );
      return 2;
    }

    final packages = discover(packagesGlob: args['packages'] as String?);
    if (packages.isEmpty) {
      emitError('workspace: no packages discovered under $root');
      return 2;
    }

    final progressMode = args['progress'] as String;
    final snapshotPath = args['progress-file'] as String?;
    final stopwatch = Stopwatch()..start();
    _elapsed = () => stopwatch.elapsed;
    _history = ProgressHistory(
      p.join(_makeCacheDir().path, progressHistoryFile),
    );
    _historyKey = progressHistoryKey('workspace:$operation', root);
    if (progressMode != 'none') {
      final sinks = <void Function(ProgressEvent)>[
        if (progressMode == 'json')
          (event) => emitError(event.toJsonLine())
        else
          (event) => emitError(renderPlain(event)),
        if (snapshotPath != null) SnapshotSink(snapshotPath).add,
      ];
      _progress = ProgressReporter(
        operation: 'workspace',
        clock: _elapsed,
        previousRun: _history!.durationFor(_historyKey!),
        emit: (event) {
          for (final sink in sinks) {
            sink(event);
          }
        },
        minInterval: Duration.zero,
      )..start();
    }

    return _runPackages(
      topologicalOrder(packages),
      operation,
      concurrency: concurrency,
      parallelism: parallelism,
    );
  }

  /// Runs [operation] over [ordered] packages, in dependency order and at
  /// most [parallelism] packages at once.
  Future<int> _runPackages(
    List<WorkspacePackage> ordered,
    String operation, {
    required int concurrency,
    required int parallelism,
  }) async {
    _progressTotal = ordered.length * _steps(operation).length;
    _progressDone = 0;
    _progress?.phase('packages', unit: 'steps', total: _progressTotal);
    if (parallelism == 1) {
      for (final package in ordered) {
        for (final step in _steps(operation)) {
          final code = await _runOperation(package, step, concurrency);
          if (code != 0) return _endProgress(code);
        }
      }
      return _endProgress(0);
    }

    final byName = <String, WorkspacePackage>{
      for (final package in ordered) package.name: package,
    };
    final done = <String>{};
    final pending = <WorkspacePackage>[...ordered];
    final finished = <String>[];
    final outcomes = <String, int>{};
    final running = <Future<void>>{};
    var failure = 0;

    bool ready(WorkspacePackage package) =>
        _internalDependencies(package, byName).every(done.contains);

    void start(WorkspacePackage package) {
      late Future<void> tracked;
      tracked =
          () async {
            var code = 0;
            for (final step in _steps(operation)) {
              code = await _runOperation(package, step, concurrency);
              if (code != 0) break;
            }
            outcomes[package.name] = code;
          }().then((_) {
            finished.add(package.name);
            running.remove(tracked);
          });
      running.add(tracked);
    }

    while (pending.isNotEmpty || running.isNotEmpty) {
      for (final package in List<WorkspacePackage>.of(pending)) {
        if (running.length >= parallelism) break;
        if (!ready(package)) continue;
        pending.remove(package);
        start(package);
      }
      if (finished.isEmpty) {
        if (running.isEmpty) break;
        await Future.any(running);
      }
      while (finished.isNotEmpty) {
        final name = finished.removeAt(0);
        done.add(name);
        final code = outcomes[name] ?? 0;
        if (code != 0 && failure == 0) failure = code;
      }
      if (failure != 0) {
        // Let the packages already started finish before returning, so their
        // output is not cut in half.
        if (running.isNotEmpty) {
          await Future.wait(List<Future<void>>.of(running));
        }
        break;
      }
    }
    return _endProgress(failure);
  }

  /// The operation's step list: `all` is format, analyze, test.
  List<String> _steps(String operation) => operation == 'all'
      ? const <String>['format', 'analyze', 'test']
      : <String>[operation];

  /// The internal dependencies of [package] that this run knows about.
  Set<String> _internalDependencies(
    WorkspacePackage package,
    Map<String, WorkspacePackage> byName,
  ) => <String>{
    ...package.dependencies.keys,
    ...package.devDependencies.keys,
  }.where(byName.containsKey).where((name) => name != package.name).toSet();

  /// Delegates a non-builtin operation to the `sip_cli` task of the same path
  /// in the root `scripts.yaml`: `zci workspace pub:get --enforce-lockfile`
  /// runs `sip run pub get --enforce-lockfile`.
  Future<int> _runScriptTask(String task, List<String> forwarded) async {
    final scripts = File(p.join(root, 'scripts.yaml'));
    if (!scripts.existsSync()) {
      emitError(
        'workspace: unknown operation $task '
        '(no scripts.yaml under $root)',
      );
      return 2;
    }
    final document = _readPubspec(scripts.path);
    final segments = task.split(':');
    if (document == null || !_isScriptTask(document, segments)) {
      emitError('workspace: no runnable task "$task" in scripts.yaml');
      return 2;
    }
    final arguments = <String>['run', ...segments, ...forwarded];
    emit('workspace: sip ${arguments.join(' ')}');
    try {
      final result = await runProcess('sip', arguments, root);
      if (result.exitCode != 0) {
        final output = '${result.stdout}${result.stderr}'.trim();
        if (output.isNotEmpty) emit(output);
        emit('workspace: sip $task failed (exit ${result.exitCode})');
      }
      return result.exitCode;
    } on ProcessException {
      emitError(
        'workspace: sip is not installed; '
        'dart pub global activate sip_cli',
      );
      return 2;
    }
  }

  int _endProgress(int code) {
    _progress?.end(exitCode: code);
    // Only a run that finished every step predicts the next one's ETA: a
    // halted run's shorter duration would pull the fallback down.
    if (code == 0) _history?.record(_historyKey!, _elapsed());
    return code;
  }

  /// The `.dart` files under [directory] for `workspace format`, or null when
  /// [directory] holds no generated `*.zorphy.dart` (caller keeps `.`). Never
  /// follows symlinks; skips hidden/generated trees (`.dart_tool`, `.git`,
  /// `.symlinks`, `build`); excludes `*.zorphy.dart`.
  List<String>? _formatFilesExcludingZorphy(String directory) {
    final files = <String>[];
    var hasGenerated = false;
    void walk(Directory dir) {
      for (final entity in dir.listSync(followLinks: false)) {
        final name = p.basename(entity.path);
        if (name.startsWith('.')) continue;
        if (entity is Directory) {
          if (name != 'build') walk(entity);
        } else if (entity is File && name.endsWith('.dart')) {
          if (name.endsWith('.zorphy.dart')) {
            hasGenerated = true;
          } else {
            files.add(p.relative(entity.path, from: directory));
          }
        }
      }
    }

    walk(Directory(directory));
    if (!hasGenerated) return null;
    files.sort();
    return files;
  }

  Future<int> _runOperation(
    WorkspacePackage package,
    String operation,
    int concurrency,
  ) async {
    final String executable;
    final List<String> arguments;
    switch (operation) {
      case 'format':
        executable = 'dart';
        final formatFiles = _formatFilesExcludingZorphy(package.directory);
        // Only generated *.zorphy.dart: nothing to format, skip cleanly.
        if (formatFiles != null && formatFiles.isEmpty) return 0;
        arguments = [
          'format',
          '--output=none',
          '--set-exit-if-changed',
          if (formatFiles == null) '.' else ...formatFiles,
        ];
      case 'analyze':
        // A Flutter package's imports resolve through the Flutter SDK, which
        // `dart analyze` does not know about; `flutter analyze` does.
        executable = package.usesFlutter ? 'flutter' : 'dart';
        arguments = <String>['analyze', '--fatal-infos'];
      case 'test':
        if (package.usesFlutter) {
          executable = 'flutter';
          arguments = <String>['test', '--concurrency=$concurrency'];
        } else {
          executable = 'dart';
          arguments = <String>['test', '-j', '$concurrency'];
        }
      case 'pub-get':
        executable = package.usesFlutter ? 'flutter' : 'dart';
        arguments = <String>['pub', 'get'];
      case 'pub-upgrade':
        executable = package.usesFlutter ? 'flutter' : 'dart';
        arguments = <String>['pub', 'upgrade'];
      default:
        throw StateError('unknown operation $operation');
    }

    emit(
      'workspace: ${package.name} (${package.path}): '
      '$executable ${arguments.join(' ')}',
    );
    final result = await runProcess(executable, arguments, package.directory);
    // Count the step only once it ran: a pre-increment reports a started step
    // as completed, and a failing one as done before its verdict exists.
    _progressDone += 1;
    _progress?.update(
      _progressDone,
      total: _progressTotal,
      detail: '${package.name} $operation',
    );
    if (result.exitCode != 0) {
      final output = '${result.stdout}${result.stderr}'.trim();
      if (output.isNotEmpty) emit(output);
      emit(
        'workspace: ${package.name} $operation failed '
        '(exit ${result.exitCode})',
      );
    }
    return result.exitCode;
  }

  String _usage(ArgParser parser) => '''
Usage: zci workspace <operation> [options]
       zci workspace <scripts.yaml task> [-- <forwarded args>]

Discovers the workspace's packages - the root pubspec's workspace: entries,
the federated packages/*, *_platform_interface, *_android, *_ios, *_macos,
*_windows, *_linux and *_web directories, and every package below example/,
verification/ and apps/ - orders them by internal dependencies, and runs one
operation in each:

  format      dart format --output=none --set-exit-if-changed .
  analyze     flutter analyze --fatal-infos when the package declares Flutter,
              else dart analyze --fatal-infos
  test        flutter test --concurrency=<N> when the package declares
              Flutter, else dart test -j <N>
  all         format, then analyze, then test, per package
  pub-get     dart pub get (flutter pub get for a Flutter package)
  pub-upgrade dart pub upgrade (flutter pub upgrade for a Flutter package)

Any other operation is a task path in the root scripts.yaml, delegated to
sip_cli: `zci workspace pub:get -- --enforce-lockfile` runs
`sip run pub get --enforce-lockfile` (arguments after `--` are forwarded).

${parser.usage}''';

  /// Adds every package at or below [directory], skipping hidden, generated
  /// and vendored trees.
  void _addPackagesBelow(String directory, Set<String> directories) {
    final dir = Directory(directory);
    if (!dir.existsSync()) return;
    if (File(p.join(dir.path, 'pubspec.yaml')).existsSync()) {
      directories.add(p.normalize(p.absolute(dir.path)));
    }
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.') ||
          const <String>{'build', 'node_modules'}.contains(name)) {
        continue;
      }
      _addPackagesBelow(entity.path, directories);
    }
  }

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
      hasFlutterEnvironment:
          doc['environment'] is Map &&
          (doc['environment'] as Map).containsKey('flutter'),
    );
  }
}
