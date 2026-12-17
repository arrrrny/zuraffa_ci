/// The `zci publish-check` subcommand: clean-worktree dry run + pub.dev wait.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

import 'cleanup.dart';
import 'process.dart';
import 'progress.dart';
import 'workspace_command.dart'
    show
        ProcessStep,
        WorkspaceCommand,
        WorkspacePackage,
        pubspecDeclaresFlutter;

/// Verifies a release is publishable, then optionally waits for it to go live.
class PublishCheck {
  PublishCheck({
    required this.root,
    http.Client? client,
    ProcessStep? runProcess,
    ProcessStep? gitProcess,
    void Function(String)? emit,
    Future<void> Function(Duration)? sleep,
    DateTime Function()? now,
    this.pollInterval = const Duration(seconds: 5),
  }) : client = client ?? http.Client(),
       _ownsClient = client == null,
       runProcess = runProcess ?? processRun,
       gitProcess = gitProcess ?? processRun,
       emit = emit ?? stdout.writeln,
       sleep = sleep ?? Future<void>.delayed,
       now = now ?? DateTime.now;

  /// The repository root the clean worktree is taken from.
  final String root;

  /// The HTTP client the pub.dev poll uses; tests substitute a mock.
  ///
  /// A client passed to the constructor belongs to the caller. When none is
  /// passed, this instance creates one and [dispose] closes it ([run] does
  /// that for you; a library consumer calling [check] directly must call it).
  final http.Client client;

  final bool _ownsClient;

  /// How the dry-run command is executed; tests substitute a recorder.
  final ProcessStep runProcess;

  /// How git is executed; tests keep the real one and fake only the dry run.
  final ProcessStep gitProcess;

  /// Emits one line of output.
  final void Function(String) emit;

  /// Progress sink for the wait-live poll; null when progress is off.
  ProgressReporter? _progress;

  /// Waits between polls; tests substitute a clock.
  final Future<void> Function(Duration) sleep;

  /// The current time; tests substitute a clock.
  final DateTime Function() now;

  /// How long to wait between two pub.dev polls.
  final Duration pollInterval;

  /// Parses and runs `publish-check --package <name> --version <semver>`.
  Future<int> run(List<String> arguments) async {
    _progress = null;
    try {
      final code = await _runCommand(arguments);
      _progress?.end(exitCode: code);
      return code;
    } finally {
      dispose();
    }
  }

  /// Closes the HTTP client when this instance created it.
  ///
  /// A client injected through the constructor is left open: the caller owns
  /// it. Idempotent, so an explicit call after [run] is harmless.
  void dispose() {
    if (_ownsClient) client.close();
  }

  Future<int> _runCommand(List<String> arguments) async {
    final parser = ArgParser()
      ..addMultiOption(
        'package',
        valueHelp: 'name[@version]',
        help:
            'Package to verify (repeatable; an entry without @version uses '
            '--version). Packages are verified in workspace topological order.',
      )
      ..addOption('version', help: 'Version for entries without @version.')
      ..addOption(
        'registry',
        defaultsTo: 'https://pub.dev',
        help: 'Registry --wait-live polls (https://pub.zuzu.dev included).',
      )
      ..addFlag(
        'enforce-lockfile',
        negatable: false,
        help:
            'Run `pub get --enforce-lockfile` in the clean worktree before '
            'the dry run.',
      )
      ..addFlag(
        'wait-live',
        negatable: false,
        help: 'Poll the registry until the version is live and resolvable.',
      )
      ..addOption(
        'wait-seconds',
        defaultsTo: '180',
        help: 'How long --wait-live keeps polling (default 180).',
      )
      ..addMultiOption(
        'check-consumer',
        valueHelp: 'package',
        help:
            'Materialize a throwaway consumer depending on this published '
            'package with a local dependency_overrides for the candidate, '
            'then run `dart pub get` and `dart analyze --fatal-infos`.',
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
      stderr.writeln('publish-check: ${error.message}\n\n$parser');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }

    final progressMode = args['progress'] as String;
    final snapshotPath = args['progress-file'] as String?;
    if (progressMode != 'none') {
      final stopwatch = Stopwatch()..start();
      final sinks = <void Function(ProgressEvent)>[
        if (progressMode == 'json')
          (event) => emit(event.toJsonLine())
        else
          (event) => emit(renderPlain(event)),
        if (snapshotPath != null) SnapshotSink(snapshotPath).add,
      ];
      _progress = ProgressReporter(
        operation: 'publish-check',
        clock: () => stopwatch.elapsed,
        emit: (event) {
          for (final sink in sinks) {
            sink(event);
          }
        },
        minInterval: Duration.zero,
      )..start();
    }

    final entries = (args['package'] as List<String>)
        .map((entry) => entry.trim())
        .where((entry) => entry.isNotEmpty)
        .toList();
    if (entries.isEmpty) {
      stderr.writeln(
        'publish-check: --package is required\n\n${_usage(parser)}',
      );
      return 2;
    }
    final defaultVersion = args['version'] as String?;
    final candidates = <({String name, String version})>[];
    final seen = <String>{};
    for (final entry in entries) {
      final at = entry.indexOf('@');
      final name = at < 0 ? entry : entry.substring(0, at);
      final rawVersion = at < 0 ? defaultVersion : entry.substring(at + 1);
      if (!_packageNamePattern.hasMatch(name)) {
        stderr.writeln("publish-check: '$name' is not a valid package name");
        return 2;
      }
      if (rawVersion == null) {
        stderr.writeln('publish-check: --version is required for $name');
        return 2;
      }
      final String version;
      try {
        version = Version.parse(rawVersion).toString();
      } on FormatException {
        stderr.writeln("publish-check: '$rawVersion' is not a semver");
        return 2;
      }
      if (seen.add('$name@$version')) {
        candidates.add((name: name, version: version));
      }
    }
    final registry = args['registry'] as String;
    final registryUri = Uri.tryParse(registry);
    if (registryUri == null ||
        !(registryUri.isScheme('http') || registryUri.isScheme('https'))) {
      stderr.writeln(
        'publish-check: --registry needs an http(s) URL, not "$registry"',
      );
      return 2;
    }
    final waitSeconds = int.tryParse(args['wait-seconds'] as String? ?? '');
    if (waitSeconds == null || waitSeconds < 1) {
      stderr.writeln('publish-check: --wait-seconds needs a positive integer');
      return 2;
    }

    final checkConsumers = (args['check-consumer'] as List<String>)
        .map((name) => name.trim())
        .where((name) => name.isNotEmpty)
        .toList();
    for (final consumer in checkConsumers) {
      if (!_packageNamePattern.hasMatch(consumer)) {
        stderr.writeln(
          "publish-check: '--check-consumer $consumer' is not a valid package name",
        );
        return 2;
      }
    }

    return checkAll(
      packages: candidates,
      waitLive: args['wait-live'] as bool,
      waitSeconds: waitSeconds,
      checkConsumers: checkConsumers,
      registry: registry,
      enforceLockfile: args['enforce-lockfile'] as bool,
    );
  }

  static final RegExp _packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]*$');

  /// Runs the clean-worktree dry run for one package.
  Future<int> check({
    required String package,
    required String version,
    bool waitLive = false,
    int waitSeconds = 180,
    List<String> checkConsumers = const <String>[],
    String registry = 'https://pub.dev',
    bool enforceLockfile = false,
  }) => checkAll(
    packages: <({String name, String version})>[
      (name: package, version: version),
    ],
    waitLive: waitLive,
    waitSeconds: waitSeconds,
    checkConsumers: checkConsumers,
    registry: registry,
    enforceLockfile: enforceLockfile,
  );

  /// Runs the clean-worktree dry run for every candidate, in workspace
  /// topological order (a dependent is verified after what it depends on),
  /// then optionally waits for each version to go live.
  Future<int> checkAll({
    required List<({String name, String version})> packages,
    bool waitLive = false,
    int waitSeconds = 180,
    List<String> checkConsumers = const <String>[],
    String registry = 'https://pub.dev',
    bool enforceLockfile = false,
  }) async {
    final status = await gitProcess('git', <String>[
      'status',
      '--porcelain',
    ], root);
    if (status.exitCode != 0) {
      emit('publish-check: $root is not a git checkout');
      return 1;
    }
    final drift = status.stdout.toString().trimRight();
    if (drift.isNotEmpty) {
      emit(
        'publish-check: the tree is not clean - commit or stash before '
        'publishing:',
      );
      for (final line in drift.split('\n')) {
        emit('  $line');
      }
      return 1;
    }

    final temp = Directory.systemTemp.createTempSync('zuraffa_ci_publish_');
    final worktree = p.join(temp.path, 'clean');
    final cleanup = CleanupRegistry.instance;
    void removeTemp() {
      Process.runSync('git', <String>[
        '-C',
        root,
        'worktree',
        'remove',
        '--force',
        worktree,
      ]);
      Process.runSync('git', <String>['-C', root, 'worktree', 'prune']);
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing the verdict over.
      }
    }

    // A signal skips the finally below; the handler must still remove the
    // worktree, its metadata and the temp directory.
    cleanup.register(removeTemp);
    try {
      final added = await gitProcess('git', <String>[
        'worktree',
        'add',
        '--detach',
        worktree,
        'HEAD',
      ], root);
      if (added.exitCode != 0) {
        emit(
          'publish-check: could not create a clean worktree at HEAD\n'
          '${added.stderr}',
        );
        return 1;
      }

      // Resolve the packages inside the clean worktree: a Pub workspace keeps
      // its members below the root, and a dry run at the root would check the
      // root package instead of the requested member.
      final discoverer = WorkspaceCommand(root: worktree, emit: (_) {});
      final members = discoverer.discover();
      final ordered = discoverer.topologicalOrder(members);
      final rank = <String, int>{
        for (var i = 0; i < ordered.length; i++) ordered[i].name: i,
      };
      final known =
          packages
              .where((candidate) => rank.containsKey(candidate.name))
              .toList()
            ..sort((a, b) => rank[a.name]!.compareTo(rank[b.name]!));
      final queue = <({String name, String version})>[
        ...known,
        ...packages.where((candidate) => !rank.containsKey(candidate.name)),
      ];
      for (final candidate in queue) {
        final exit = await _checkOne(
          candidate: candidate,
          worktree: worktree,
          members: members,
          checkConsumers: checkConsumers,
          waitLive: waitLive,
          waitSeconds: waitSeconds,
          registry: registry,
          enforceLockfile: enforceLockfile,
        );
        if (exit != 0) return exit;
      }
      return 0;
    } finally {
      cleanup.unregister(removeTemp);
      final removed = await gitProcess('git', <String>[
        'worktree',
        'remove',
        '--force',
        worktree,
      ], root);
      if (removed.exitCode != 0) {
        // A worktree git could not remove leaves metadata pointing at the
        // directory this finally deletes; prune it so later git worktree
        // commands in the user's repo keep working.
        emit(
          'publish-check: could not remove the clean worktree; '
          'pruning stale worktree metadata',
        );
        await gitProcess('git', <String>['worktree', 'prune'], root);
      }
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing the verdict over.
      }
    }
  }

  /// Verifies one candidate inside the clean worktree: identity, the optional
  /// lockfile resolve, the publish dry run, the consumer probes and the
  /// registry wait.
  Future<int> _checkOne({
    required ({String name, String version}) candidate,
    required String worktree,
    required List<WorkspacePackage> members,
    required List<String> checkConsumers,
    required bool waitLive,
    required int waitSeconds,
    required String registry,
    required bool enforceLockfile,
  }) async {
    var packageDirectory = worktree;
    for (final member in members) {
      if (member.name == candidate.name) {
        packageDirectory = member.directory;
        break;
      }
    }
    final pubspec = File(p.join(packageDirectory, 'pubspec.yaml'));
    if (!pubspec.existsSync()) {
      emit(
        'publish-check: no pubspec.yaml for ${candidate.name} in the clean '
        'worktree',
      );
      return 1;
    }
    final doc = loadYaml(pubspec.readAsStringSync());
    final declaredName = doc is YamlMap ? doc['name'] : null;
    final declaredVersion = doc is YamlMap ? doc['version'] : null;
    if (declaredName != candidate.name) {
      emit(
        "publish-check: pubspec names '$declaredName', "
        "not '${candidate.name}'",
      );
      return 1;
    }
    if (declaredVersion != candidate.version) {
      emit(
        "publish-check: pubspec version is '$declaredVersion', "
        "not '${candidate.version}'",
      );
      return 1;
    }

    if (enforceLockfile) {
      final lock = await runProcess(
        pubspecDeclaresFlutter(doc) ? 'flutter' : 'dart',
        <String>['pub', 'get', '--enforce-lockfile'],
        packageDirectory,
      );
      final lockOutput = '${lock.stdout}${lock.stderr}'.trim();
      if (lockOutput.isNotEmpty) emit(lockOutput);
      if (lock.exitCode != 0) {
        emit(
          'publish-check: --enforce-lockfile failed for '
          '${candidate.name} (exit ${lock.exitCode})',
        );
        return 1;
      }
    }

    final dry = await runProcess('dart', <String>[
      'pub',
      'publish',
      '--dry-run',
    ], packageDirectory);
    final output = '${dry.stdout}${dry.stderr}'.trim();
    if (output.isNotEmpty) emit(output);
    if (dry.exitCode != 0) {
      emit('publish-check: dry-run failed (exit ${dry.exitCode})');
      return 1;
    }
    emit(
      'publish-check: dry-run clean for ${candidate.name} '
      '${candidate.version}',
    );

    final sdkConstraint = _readSdkConstraint(doc);
    for (final consumer in checkConsumers) {
      final consumerExit = await _checkConsumer(
        tempRoot: p.dirname(worktree),
        consumer: consumer,
        candidatePackage: candidate.name,
        candidateVersion: candidate.version,
        candidateDirectory: packageDirectory,
        sdkConstraint: sdkConstraint,
      );
      if (consumerExit != 0) return consumerExit;
    }

    if (!waitLive) return 0;
    return await _waitUntilLive(
      candidate.name,
      candidate.version,
      waitSeconds,
      registry,
    );
  }

  String _readSdkConstraint(Object? doc) {
    if (doc is YamlMap) {
      final env = doc['environment'];
      if (env is YamlMap && env['sdk'] is String) {
        return env['sdk'] as String;
      }
    }
    return '^3.5.0';
  }

  Future<int> _checkConsumer({
    required String tempRoot,
    required String consumer,
    required String candidatePackage,
    required String candidateVersion,
    required String candidateDirectory,
    required String sdkConstraint,
  }) async {
    final consumerDir = Directory(p.join(tempRoot, 'consumer_$consumer'))
      ..createSync();
    final libDir = Directory(p.join(consumerDir.path, 'lib'))..createSync();
    File(p.join(consumerDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: zci_consumer_probe
publish_to: none

environment:
  sdk: '${sdkConstraint.replaceAll("'", "''")}'

dependencies:
  $consumer: any

dependency_overrides:
  $candidatePackage:
    path: '${candidateDirectory.replaceAll("'", "''")}'
''');

    var runner = 'dart';
    var pubGet = await runProcess('dart', <String>[
      'pub',
      'get',
    ], consumerDir.path);
    var pubGetOut = '${pubGet.stdout}${pubGet.stderr}'.trim();
    if (pubGet.exitCode != 0 && pubGetOut.toLowerCase().contains('flutter')) {
      // The consumer pulls in the Flutter SDK (a Flutter package or plugin);
      // only the Flutter wrapper can resolve that SDK dependency.
      runner = 'flutter';
      pubGet = await runProcess('flutter', <String>[
        'pub',
        'get',
      ], consumerDir.path);
      pubGetOut = '${pubGet.stdout}${pubGet.stderr}'.trim();
    }
    if (pubGetOut.isNotEmpty) emit(pubGetOut);
    if (pubGet.exitCode != 0) {
      emit(
        'publish-check: consumer $consumer pub get failed '
        '(exit ${pubGet.exitCode})',
      );
      return 1;
    }

    final shape = _consumerShape(consumerDir.path, consumer);
    if (shape.usesFlutter) runner = 'flutter';
    File(p.join(libDir.path, 'probe.dart')).writeAsStringSync(
      '${shape.entries.map((entry) => "export '$entry';").join('\n')}\n',
    );

    final analyze = await runProcess(runner, <String>[
      'analyze',
      '--fatal-infos',
    ], consumerDir.path);
    final analyzeOut = '${analyze.stdout}${analyze.stderr}'.trim();
    if (analyzeOut.isNotEmpty) emit(analyzeOut);
    if (analyze.exitCode != 0) {
      emit(
        'publish-check: consumer $consumer failed analyze against '
        '$candidatePackage $candidateVersion (exit ${analyze.exitCode})',
      );
      return 1;
    }

    emit(
      'publish-check: consumer $consumer clean against '
      '$candidatePackage $candidateVersion',
    );
    return 0;
  }

  /// The resolved consumer's Flutter-ness and the library entrypoints to
  /// export.
  ///
  /// The package name a consumer is named by is not always its library file
  /// (`zuraffa_vendure` exposes `vendure.dart`), and a Flutter package needs
  /// `flutter analyze`. The package config is the only truthful source for
  /// both; when it is absent (a dry-run fake, an offline probe) the
  /// conventional `package:<consumer>/<consumer>.dart` is used.
  ({bool usesFlutter, List<String> entries}) _consumerShape(
    String consumerDir,
    String consumer,
  ) {
    String? packageRoot;
    final configFile = File(
      p.join(consumerDir, '.dart_tool', 'package_config.json'),
    );
    if (configFile.existsSync()) {
      try {
        final config = jsonDecode(configFile.readAsStringSync());
        final packages = config is Map ? config['packages'] : null;
        if (packages is List) {
          for (final entry in packages) {
            if (entry is Map && entry['name'] == consumer) {
              final rootUri = entry['rootUri'];
              if (rootUri is String) {
                final uri = Uri.parse(rootUri);
                packageRoot = uri.scheme == 'file'
                    ? uri.toFilePath()
                    : p.normalize(p.join(consumerDir, rootUri));
              }
              break;
            }
          }
        }
      } on FormatException {
        // A malformed package config falls back to the conventional layout.
      }
    }

    var name = consumer;
    var usesFlutter = false;
    if (packageRoot != null) {
      final pubspec = File(p.join(packageRoot, 'pubspec.yaml'));
      if (pubspec.existsSync()) {
        final doc = loadYaml(pubspec.readAsStringSync());
        if (doc is YamlMap) {
          final declared = doc['name'];
          if (declared is String) name = declared;
          usesFlutter = pubspecDeclaresFlutter(doc);
        }
      }
    }

    final entries = <String>[];
    final lib = Directory(p.join(packageRoot ?? consumerDir, 'lib'));
    if (lib.existsSync()) {
      for (final entity in lib.listSync()) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final base = p.basename(entity.path);
        if (base.endsWith('.g.dart') || base.endsWith('.zorphy.dart')) {
          continue;
        }
        entries.add('package:$name/$base');
      }
      entries.sort();
    }
    if (entries.isEmpty) entries.add('package:$consumer/$consumer.dart');
    return (usesFlutter: usesFlutter, entries: entries);
  }

  Future<int> _waitUntilLive(
    String package,
    String version,
    int waitSeconds,
    String registry,
  ) async {
    final base = _registryBase(registry);
    final deadline = now().add(Duration(seconds: waitSeconds));
    _progress?.phase('wait: $package', detail: version);
    var attempt = 0;
    while (true) {
      attempt += 1;
      if (await _isLive(package, version, base)) {
        _progress?.update(
          attempt,
          detail: '$package $version is live on $base',
        );
        emit('publish-check: $package $version is live on $base');
        return 0;
      }
      _progress?.update(
        attempt,
        detail: 'waiting for $package $version on $base',
      );
      if (!now().add(pollInterval).isBefore(deadline)) {
        emit(
          'publish-check: timed out after ${waitSeconds}s waiting for '
          '$package $version on $base',
        );
        return 1;
      }
      await sleep(pollInterval);
    }
  }

  static String _registryBase(String registry) =>
      registry.replaceFirst(RegExp(r'/+$'), '');

  /// True when [registry] lists [version] AND serves its version document.
  Future<bool> _isLive(String package, String version, String registry) async {
    try {
      final listing = await client.get(
        Uri.parse('$registry/api/packages/$package'),
      );
      if (listing.statusCode != 200) return false;
      final doc = jsonDecode(listing.body);
      final versions = doc is Map<String, Object?> ? doc['versions'] : null;
      if (versions is! List) return false;
      final listed = versions.any(
        (entry) => entry is Map && entry['version'] == version,
      );
      if (!listed) return false;
      final resolved = await client.get(
        Uri.parse('$registry/api/packages/$package/versions/$version'),
      );
      return resolved.statusCode == 200;
    } on http.ClientException {
      return false;
    } on FormatException {
      return false;
    }
  }

  String _usage(ArgParser parser) => '''
Usage: zci publish-check --package <name[@version]> [--package …] [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release).
Several --package entries are verified in workspace topological order, so a
dependency is checked before what depends on it. Then optionally polls
--registry until each version is live and resolvable.

${parser.usage}''';
}
