part of 'publish_check.dart';

class _PublishCheckVerifier {
  final PublishCheck _owner;

  _PublishCheckVerifier(this._owner);

  static final RegExp _packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]*$');

  static String _readSdkConstraint(Object? doc) {
    if (doc is YamlMap) {
      final env = doc['environment'];
      if (env is YamlMap && env['sdk'] is String) {
        return env['sdk'] as String;
      }
    }
    return '^3.5.0';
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
      _owner.emit(
        'publish-check: no pubspec.yaml for ${candidate.name} in the clean '
        'worktree',
      );
      return 1;
    }
    final doc = loadYaml(pubspec.readAsStringSync());
    final declaredName = doc is YamlMap ? doc['name'] : null;
    final declaredVersion = doc is YamlMap ? doc['version'] : null;
    if (declaredName != candidate.name) {
      _owner.emit(
        "publish-check: pubspec names '$declaredName', "
        "not '${candidate.name}'",
      );
      return 1;
    }
    if (declaredVersion != candidate.version) {
      _owner.emit(
        "publish-check: pubspec version is '$declaredVersion', "
        "not '${candidate.version}'",
      );
      return 1;
    }

    if (enforceLockfile) {
      final lock = await _owner.runProcess(
        pubspecDeclaresFlutter(doc) ? 'flutter' : 'dart',
        <String>['pub', 'get', '--enforce-lockfile'],
        packageDirectory,
      );
      final lockOutput = '${lock.stdout}${lock.stderr}'.trim();
      if (lockOutput.isNotEmpty) _owner.emit(lockOutput);
      if (lock.exitCode != 0) {
        _owner.emit(
          'publish-check: --enforce-lockfile failed for '
          '${candidate.name} (exit ${lock.exitCode})',
        );
        return 1;
      }
    }

    final dry = await _owner.runProcess('dart', <String>[
      'pub',
      'publish',
      '--dry-run',
    ], packageDirectory);
    final output = '${dry.stdout}${dry.stderr}'.trim();
    if (output.isNotEmpty) _owner.emit(output);
    if (dry.exitCode != 0) {
      _owner.emit('publish-check: dry-run failed (exit ${dry.exitCode})');
      return 1;
    }
    _owner.emit(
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
    var pubGet = await _owner.runProcess('dart', <String>[
      'pub',
      'get',
    ], consumerDir.path);
    var pubGetOut = '${pubGet.stdout}${pubGet.stderr}'.trim();
    if (pubGet.exitCode != 0 && pubGetOut.toLowerCase().contains('flutter')) {
      // The consumer pulls in the Flutter SDK (a Flutter package or plugin);
      // only the Flutter wrapper can resolve that SDK dependency.
      runner = 'flutter';
      pubGet = await _owner.runProcess('flutter', <String>[
        'pub',
        'get',
      ], consumerDir.path);
      pubGetOut = '${pubGet.stdout}${pubGet.stderr}'.trim();
    }
    if (pubGetOut.isNotEmpty) _owner.emit(pubGetOut);
    if (pubGet.exitCode != 0) {
      _owner.emit(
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

    final analyze = await _owner.runProcess(runner, <String>[
      'analyze',
      '--fatal-infos',
    ], consumerDir.path);
    final analyzeOut = '${analyze.stdout}${analyze.stderr}'.trim();
    if (analyzeOut.isNotEmpty) _owner.emit(analyzeOut);
    if (analyze.exitCode != 0) {
      _owner.emit(
        'publish-check: consumer $consumer failed analyze against '
        '$candidatePackage $candidateVersion (exit ${analyze.exitCode})',
      );
      return 1;
    }

    _owner.emit(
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
  static ({bool usesFlutter, List<String> entries}) _consumerShape(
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
    final deadline = _owner.now().add(Duration(seconds: waitSeconds));
    _owner._progress?.phase('wait: $package', detail: version);
    var attempt = 0;
    while (true) {
      attempt += 1;
      if (await _isLive(package, version, base, deadline: deadline)) {
        _owner._progress?.update(
          attempt,
          detail: '$package $version is live on $base',
        );
        _owner.emit('publish-check: $package $version is live on $base');
        return 0;
      }
      _owner._progress?.update(
        attempt,
        detail: 'waiting for $package $version on $base',
      );
      if (!_owner.now().add(_owner.pollInterval).isBefore(deadline)) {
        _owner.emit(
          'publish-check: timed out after ${waitSeconds}s waiting for '
          '$package $version on $base',
        );
        return 1;
      }
      await _owner.sleep(_owner.pollInterval);
    }
  }

  /// The budget for one request: whatever of [deadline] remains when the
  /// request starts, capped at 20s. Recomputed per request, so a fast first
  /// GET cannot hand a stale budget to the second and run past the overall
  /// `--wait-seconds` deadline.
  Duration _perRequestBudget(DateTime deadline) {
    final remaining = deadline.difference(_owner.now());
    if (remaining <= Duration.zero) return Duration.zero;
    return remaining < const Duration(seconds: 20)
        ? remaining
        : const Duration(seconds: 20);
  }

  static String _registryBase(String registry) =>
      registry.replaceFirst(RegExp(r'/+$'), '');

  /// True when [registry] lists [version] AND serves its version document.
  ///
  /// Every GET is bounded by the remaining [deadline] (capped at 20s) so a
  /// stalled registry socket cannot hang the poll past `--wait-seconds`;
  /// [TimeoutException] and [IOException] are transient misses and the caller
  /// retries until the deadline.
  Future<bool> _isLive(
    String package,
    String version,
    String registry, {
    required DateTime deadline,
  }) async {
    if (deadline.difference(_owner.now()) <= Duration.zero) return false;
    try {
      final listing = await _owner.client
          .get(Uri.parse('$registry/api/packages/$package'))
          .timeout(_perRequestBudget(deadline));
      if (listing.statusCode != 200) return false;
      final doc = jsonDecode(listing.body);
      final versions = doc is Map<String, Object?> ? doc['versions'] : null;
      if (versions is! List) return false;
      final listed = versions.any(
        (entry) => entry is Map && entry['version'] == version,
      );
      if (!listed) return false;
      if (deadline.difference(_owner.now()) <= Duration.zero) return false;
      final resolved = await _owner.client
          .get(Uri.parse('$registry/api/packages/$package/versions/$version'))
          .timeout(_perRequestBudget(deadline));
      return resolved.statusCode == 200;
    } on TimeoutException {
      return false;
    } on IOException {
      return false;
    } on http.ClientException {
      return false;
    } on FormatException {
      return false;
    }
  }

  static String _usage(ArgParser parser) => '''
Usage: zci publish-check --package <name[@version]> [--package …] [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release).
Several --package entries are verified in workspace topological order, so a
dependency is checked before what depends on it. Then optionally polls
--registry until each version is live and resolvable.

${parser.usage}''';
}
