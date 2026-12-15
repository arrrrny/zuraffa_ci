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
import 'workspace_command.dart' show ProcessStep, WorkspaceCommand;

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
  })  : client = client ?? http.Client(),
        _ownsClient = client == null,
        runProcess = runProcess ?? _run,
        gitProcess = gitProcess ?? _run,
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

  /// Waits between polls; tests substitute a clock.
  final Future<void> Function(Duration) sleep;

  /// The current time; tests substitute a clock.
  final DateTime Function() now;

  /// How long to wait between two pub.dev polls.
  final Duration pollInterval;

  /// Parses and runs `publish-check --package <name> --version <semver>`.
  Future<int> run(List<String> arguments) async {
    try {
      return await _runCommand(arguments);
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
      ..addOption('package', help: 'Package name to verify.')
      ..addOption('version', help: 'Version that must be publishable/live.')
      ..addFlag(
        'wait-live',
        negatable: false,
        help: 'Poll pub.dev until the version is live and resolvable.',
      )
      ..addOption(
        'wait-seconds',
        defaultsTo: '180',
        help: 'How long --wait-live keeps polling (default 180).',
      )
      ..addMultiOption(
        'check-consumer',
        valueHelp: 'package',
        help: 'Materialize a throwaway consumer depending on this published '
            'package with a local dependency_overrides for the candidate, '
            'then run `dart pub get` and `dart analyze --fatal-infos`.',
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

    final package = args['package'] as String?;
    final rawVersion = args['version'] as String?;
    if (package == null || package.isEmpty || rawVersion == null) {
      stderr.writeln(
        'publish-check: --package and --version are required\n\n'
        '${_usage(parser)}',
      );
      return 2;
    }
    final String version;
    try {
      version = Version.parse(rawVersion).toString();
    } on FormatException {
      stderr.writeln("publish-check: '--version $rawVersion' is not a semver");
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

    return check(
      package: package,
      version: version,
      waitLive: args['wait-live'] as bool,
      waitSeconds: waitSeconds,
      checkConsumers: checkConsumers,
    );
  }

  static final RegExp _packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]*$');

  /// Runs the clean-worktree dry run, optional downstream consumer checks,
  /// then optionally waits for [version].
  Future<int> check({
    required String package,
    required String version,
    bool waitLive = false,
    int waitSeconds = 180,
    List<String> checkConsumers = const <String>[],
  }) async {
    final status = await gitProcess(
        'git',
        <String>[
          'status',
          '--porcelain',
        ],
        root);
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
      Process.runSync(
        'git',
        <String>['-C', root, 'worktree', 'remove', '--force', worktree],
      );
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
      final added = await gitProcess(
          'git',
          <String>[
            'worktree',
            'add',
            '--detach',
            worktree,
            'HEAD',
          ],
          root);
      if (added.exitCode != 0) {
        emit(
          'publish-check: could not create a clean worktree at HEAD\n'
          '${added.stderr}',
        );
        return 1;
      }

      // Resolve the package inside the clean worktree: a Pub workspace keeps
      // its members below the root, and a dry run at the root would check the
      // root package instead of the requested member.
      var packageDirectory = worktree;
      for (final member in WorkspaceCommand(
        root: worktree,
        emit: (_) {},
      ).discover()) {
        if (member.name == package) {
          packageDirectory = member.directory;
          break;
        }
      }
      final pubspec = File(p.join(packageDirectory, 'pubspec.yaml'));
      if (!pubspec.existsSync()) {
        emit('publish-check: no pubspec.yaml in the clean worktree');
        return 1;
      }
      final doc = loadYaml(pubspec.readAsStringSync());
      final declaredName = doc is YamlMap ? doc['name'] : null;
      final declaredVersion = doc is YamlMap ? doc['version'] : null;
      if (declaredName != package) {
        emit("publish-check: pubspec names '$declaredName', not '$package'");
        return 1;
      }
      if (declaredVersion != version) {
        emit(
          "publish-check: pubspec version is '$declaredVersion', "
          "not '$version'",
        );
        return 1;
      }

      final dry = await runProcess(
          'dart',
          <String>[
            'pub',
            'publish',
            '--dry-run',
          ],
          packageDirectory);
      final output = '${dry.stdout}${dry.stderr}'.trim();
      if (output.isNotEmpty) emit(output);
      if (dry.exitCode != 0) {
        emit('publish-check: dry-run failed (exit ${dry.exitCode})');
        return 1;
      }
      emit('publish-check: dry-run clean for $package $version');

      final sdkConstraint = _readSdkConstraint(doc);
      for (final consumer in checkConsumers) {
        final consumerExit = await _checkConsumer(
          tempRoot: temp.path,
          consumer: consumer,
          candidatePackage: package,
          candidateVersion: version,
          candidateDirectory: packageDirectory,
          sdkConstraint: sdkConstraint,
        );
        if (consumerExit != 0) return consumerExit;
      }

      if (!waitLive) return 0;
      return await _waitUntilLive(package, version, waitSeconds);
    } finally {
      cleanup.unregister(removeTemp);
      final removed = await gitProcess(
          'git',
          <String>[
            'worktree',
            'remove',
            '--force',
            worktree,
          ],
          root);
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
    File(p.join(libDir.path, 'probe.dart'))
        .writeAsStringSync("export 'package:$consumer/$consumer.dart';\n");

    final pubGet = await runProcess(
        'dart',
        <String>[
          'pub',
          'get',
        ],
        consumerDir.path);
    final pubGetOut = '${pubGet.stdout}${pubGet.stderr}'.trim();
    if (pubGetOut.isNotEmpty) emit(pubGetOut);
    if (pubGet.exitCode != 0) {
      emit(
        'publish-check: consumer $consumer pub get failed '
        '(exit ${pubGet.exitCode})',
      );
      return 1;
    }

    final analyze = await runProcess(
        'dart',
        <String>[
          'analyze',
          '--fatal-infos',
        ],
        consumerDir.path);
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

  Future<int> _waitUntilLive(
    String package,
    String version,
    int waitSeconds,
  ) async {
    final deadline = now().add(Duration(seconds: waitSeconds));
    while (true) {
      if (await _isLive(package, version)) {
        emit('publish-check: $package $version is live on pub.dev');
        return 0;
      }
      if (!now().add(pollInterval).isBefore(deadline)) {
        emit(
          'publish-check: timed out after ${waitSeconds}s waiting for '
          '$package $version on pub.dev',
        );
        return 1;
      }
      await sleep(pollInterval);
    }
  }

  /// True when pub.dev lists [version] AND serves its version document.
  Future<bool> _isLive(String package, String version) async {
    try {
      final listing = await client.get(
        Uri.https('pub.dev', '/api/packages/$package'),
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
        Uri.https('pub.dev', '/api/packages/$package/versions/$version'),
      );
      return resolved.statusCode == 200;
    } on http.ClientException {
      return false;
    } on FormatException {
      return false;
    }
  }

  String _usage(ArgParser parser) => '''
Usage: zci publish-check --package <name> --version <semver> [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release), then
optionally polls pub.dev until the version is live and resolvable.

${parser.usage}''';

  static Future<ProcessResult> _run(
    String executable,
    List<String> arguments,
    String workingDirectory,
  ) =>
      Process.run(executable, arguments, workingDirectory: workingDirectory);
}
