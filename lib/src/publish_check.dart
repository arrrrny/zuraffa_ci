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

part 'publish_check/verification.dart';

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
          runProcess: runProcess,
          emit: emit,
          client: client,
          progress: _progress,
          now: now,
          sleep: sleep,
          pollInterval: pollInterval,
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

  String _usage(ArgParser parser) => '''
Usage: zci publish-check --package <name[@version]> [--package …] [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release).
Several --package entries are verified in workspace topological order, so a
dependency is checked before what depends on it. Then optionally polls
--registry until each version is live and resolvable.

${parser.usage}''';
}
