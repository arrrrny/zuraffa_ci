/// The fleet release train itself: one repo's turn, from dirt to tag.
part of '../train_runner.dart';

/// The fleet release train.
class TrainRunner {
  TrainRunner({
    required this.fs,
    required this.io,
    required this.registry,
    required this.roots,
    required this.logDir,
    this.versionFor = const <String, String>{},
    this.resume = false,
    this.dryRun = false,
    this.only = const <String>[],
    this.skip = false,
    DateTime Function()? now,
    Pause? pause,
    void Function(String line)? emit,
    this.resolveAttempts = 20,
    this.maxRounds = 8,
  }) : _now = now ?? DateTime.now,
       _pause = pause ?? ((duration) => Future<void>.delayed(duration)),
       _emit = emit ?? stdout.writeln;

  /// The filesystem the fleet is discovered on.
  final TrainFs fs;

  /// The side effects.
  final TrainIo io;

  /// The registry.
  final TrainRegistry registry;

  /// The directories holding the fleet's checkouts.
  final List<String> roots;

  /// Where logs and the summary live.
  final String logDir;

  /// Per-repo version overrides.
  final Map<String, String> versionFor;

  /// Skip the repos the summary already records as ok.
  final bool resume;

  /// Print the plan instead of executing it.
  final bool dryRun;

  /// Restrict the run to these repo names or prefixes.
  final List<String> only;

  /// Forward `--skip` to each repo's own release path.
  final bool skip;

  /// How many registry polls a dependent publish waits for.
  final int resolveAttempts;

  /// How many publish rounds a workspace gets.
  final int maxRounds;

  final DateTime Function() _now;
  final Pause _pause;
  final void Function(String line) _emit;

  /// Runs the train, returning the summary it recorded.
  ///
  /// [summaryText] is a previous summary to honour when [resume] is set; when
  /// it is absent the one in [logDir] is read.
  Future<TrainSummary> run({String? fleetVersion, String? summaryText}) async {
    final plan = TrainPlan.discover(roots: roots, fs: fs);
    final targets = <String, TrainTarget>{
      for (final target in planVersions(
        plan,
        fleetVersion: fleetVersion,
        versionFor: versionFor,
      ))
        target.stop.repo: target,
    };
    final previousSummary = summaryText ?? _readSummaryFile();
    final alreadyDone = resume ? _alreadyOk(previousSummary) : const <String>{};
    final selected = plan.selected(only: only);

    for (final left in plan.left) {
      _emit('left out: ${left.repo} — ${left.reason}');
    }

    if (dryRun) {
      _emit('DRY RUN: nothing is written, committed or published');
      for (final stop in selected) {
        final target = targets[stop.repo]!;
        _emit(
          'would: ${stop.repo} -> ${target.version ?? stop.version ?? 'no version'}'
          ' (${target.reason})',
        );
      }
      return TrainSummary(const <TrainRecord>[]);
    }

    _emit(
      'fleet train — ${selected.length} repos'
      '${fleetVersion == null ? '' : ', target $fleetVersion'}'
      '${skip ? ', local gates skipped' : ''}',
    );

    final records = <TrainRecord>[];
    final published = <String, String>{};

    for (final stop in selected) {
      final target = targets[stop.repo]!;
      TrainRecord record;
      try {
        record = await _visit(stop, target, alreadyDone, published);
      } on ProcessException catch (error) {
        // A git side effect failed in this repo: fail it loudly, but keep the
        // train's summary and its remaining repos.
        record = TrainRecord(
          repo: stop.repo,
          outcome: StopOutcome.failed,
          detail: _gitFailure(error),
        );
      } on FileSystemException catch (error) {
        record = TrainRecord(
          repo: stop.repo,
          outcome: StopOutcome.failed,
          detail: 'io failed: ${error.message}',
        );
      } on TimeoutException catch (error) {
        record = TrainRecord(
          repo: stop.repo,
          outcome: StopOutcome.failed,
          detail: 'timeout: ${error.message}',
        );
      }
      records.add(record);
      // Flush after every repo so a crash or kill on a later repo still
      // leaves the finished records on disk for --resume.
      await io.writeFile(
        p.join(logDir, 'summary.tsv'),
        _renderSummary(records, previousSummary),
      );
      _emit('   ${record.outcome.name}: ${record.detail}');
    }

    final summary = TrainSummary(records);
    _emit(
      'train summary: ok=${summary.ok} failed=${summary.failed} '
      'skipped=${summary.skipped}   (${p.join(logDir, 'summary.tsv')})',
    );
    return summary;
  }

  Future<TrainRecord> _visit(
    TrainStop stop,
    TrainTarget target,
    Set<String> alreadyDone,
    Map<String, String> published,
  ) async {
    if (alreadyDone.contains(stop.repo)) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.skipped,
        detail: 'already ok in the summary (--resume)',
      );
    }

    final branch = await io.branch(stop.directory);
    if (branch != 'master' && branch != 'main') {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.skipped,
        detail: 'on branch $branch, not master/main',
      );
    }

    final dirty = await io.dirtyPaths(stop.directory);
    final dirt = _foreignDirt(dirty, _versionPaths(stop));
    if (dirt.isNotEmpty) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.skipped,
        detail: 'uncommitted work: ${dirt.take(3).join(', ')}',
      );
    }
    final tracked = <String>[
      for (final line in dirty)
        if (!line.startsWith('??') && !_isIgnored(_porcelainPath(line)))
          _porcelainPath(line),
    ];
    // Pull before committing anything: a pull that is not a fast-forward must
    // not be left with a stray `pending version files` commit (issue 294).
    if (!await io.pull(stop.directory, branch)) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail: 'pull of origin/$branch is not a fast-forward',
      );
    }

    if (tracked.isNotEmpty) {
      // Only the train's own version files: a bump from an interrupted run
      // waiting to be committed, not somebody's work in progress.
      await io.commit(stop.directory, 'chore(release): pending version files');
    }

    final version = target.version ?? stop.version;
    if (version == null) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.skipped,
        detail: 'no version line — pass --version-for ${stop.repo}=<v>',
      );
    }

    final rewrites = versionRewrites(stop: stop, version: version, fs: fs);
    for (final entry in rewrites.entries) {
      await io.writeFile(entry.key, entry.value);
    }
    // True once [_visit] committed anything locally that still has to reach
    // the remote before a release script can tag it (issue 294).
    final bumpCommitted = rewrites.isNotEmpty || tracked.isNotEmpty;
    if (rewrites.isNotEmpty) {
      await io.commit(stop.directory, 'chore(release): $version');
    }

    final log = p.join(logDir, '${stop.repo}.log');

    switch (stop.kind) {
      case ReleaseKind.none:
        return TrainRecord(
          repo: stop.repo,
          outcome: StopOutcome.skipped,
          detail: 'no publishable package and no release script',
        );
      case ReleaseKind.publishScript:
        return _scriptRecord(
          stop: stop,
          version: version,
          script: p.join('scripts', 'publish.sh'),
          args: <String>[version, 'fleet train $version', if (skip) '--skip'],
          log: log,
        );
      case ReleaseKind.releaseScript:
        if (bumpCommitted) {
          // release.sh tags and pushes the tag, not the branch commit: push
          // the bump first so the tag never points at a local-only commit
          // (issue 294).
          await io.push(stop.directory);
        }
        return _scriptRecord(
          stop: stop,
          version: version,
          script: p.join('scripts', 'release.sh'),
          args: <String>[
            'production',
            '--version',
            version,
            if (skip) '--skip',
          ],
          log: log,
        );
      case ReleaseKind.pub:
      case ReleaseKind.workspace:
        return _publishStop(stop, version, log, published);
    }
  }

  /// Runs a repo's own release script and grades it.
  ///
  /// A script that exits non-zero because the registry already serves the
  /// version is not a failure: the artifact exists and the tags it would have
  /// written are checked by [_publishStop]'s tag assertion, so a rerun of an
  /// interrupted train converges instead of reporting the finished repos red.
  Future<TrainRecord> _scriptRecord({
    required TrainStop stop,
    required String version,
    required String script,
    required List<String> args,
    required String log,
  }) async {
    final before = File(log).existsSync() ? File(log).lengthSync() : 0;
    final code = await io.runScript(stop.directory, script, args, log);
    if (code == 0) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.ok,
        detail: version,
      );
    }
    if (await alreadyExistsSince(log, before)) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.ok,
        detail: '$version (already on the registry)',
      );
    }
    return TrainRecord(
      repo: stop.repo,
      outcome: StopOutcome.failed,
      detail: '${p.basename(script)} exited $code — see $log',
    );
  }

  Future<TrainRecord> _publishStop(
    TrainStop stop,
    String version,
    String log,
    Map<String, String> published,
  ) async {
    var pending = List<TrainPackage>.of(stop.packages);
    var round = 0;
    var publishedHere = 0;
    final unresolvedWaits = <String>[];

    while (pending.isNotEmpty && round < maxRounds) {
      round++;
      final left = <TrainPackage>[];
      for (final package in pending) {
        if (await _isPublished(package.name, version)) {
          _emit('   already on the registry: ${package.name} $version');
          continue;
        }
        final unresolved = await _awaitDependencies(
          package,
          version,
          published,
        );
        final attempt = await io.publish(
          package.directory,
          log,
          skipGates: skip,
        );
        if (attempt.succeeded) {
          published[package.name] = version;
          publishedHere++;
          continue;
        }
        if (unresolved != null) {
          unresolvedWaits.add(unresolved);
        }
        left.add(package);
      }
      if (left.length == pending.length) {
        pending = left;
        break;
      }
      pending = left;
    }

    if (pending.isNotEmpty) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail:
            '${pending.length} package(s) still unpublishable '
            '(${pending.map((package) => package.name).join(', ')})'
            '${unresolvedWaits.isEmpty ? '' : '; unresolved dependency '
                      '${unresolvedWaits.join(', ')}'} — see $log',
      );
    }

    if (publishedHere == 0) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.skipped,
        detail:
            'already on the registry: ${stop.head?.name ?? stop.repo} '
            '$version',
      );
    }

    final tag = 'v$version';
    try {
      // The bump is already committed by [_visit]; commit again only when
      // publishing left uncommitted tracked changes (e.g. a pubspec.lock
      // refresh) — `git commit -qam` on a clean tree exits 1 and would fail
      // an otherwise successful publish (issue 294).
      final pending = <String>[
        for (final line in await io.dirtyPaths(stop.directory))
          if (!line.startsWith('??') && !_isIgnored(_porcelainPath(line)))
            _porcelainPath(line),
      ];
      if (pending.isNotEmpty) {
        await io.commit(stop.directory, 'chore(release): $version');
      }
      await io.push(stop.directory);
      await io.writeTag(stop.directory, tag);
    } on ProcessException catch (error) {
      // The packages are already on the registry: say so, and let the train
      // continue instead of losing the record to a crash.
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail: 'published $version but ${_gitFailure(error)}',
      );
    }
    var pushed = await io.pushTag(stop.directory, tag);
    var moved = false;
    if (!pushed) {
      // The remote already carries this tag at an older commit — the same
      // version was tagged by an earlier train pass on another registry. A tag
      // that names a different commit than the one just published is drift, so
      // retry by moving it onto this release commit; if that also fails, the
      // release is unverified and the repo fails.
      pushed = await io.forcePushTag(stop.directory, tag);
      moved = pushed;
    }
    if (!await io.tagOnRemote(stop.directory, tag)) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail: 'published $version but tag $tag is not on the remote',
      );
    }
    if (!pushed) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail: 'published $version but the push of tag $tag was rejected',
      );
    }
    return TrainRecord(
      repo: stop.repo,
      outcome: StopOutcome.ok,
      detail: moved ? '$version (tag moved onto the release commit)' : version,
    );
  }

  /// Waits until [package]'s version resolves, so a dependent publish does not
  /// fail on a stale solve. Answers the dependency it gave up on, if any.
  Future<String?> _awaitDependencies(
    TrainPackage package,
    String version,
    Map<String, String> published,
  ) async {
    final spec = p.join(package.directory, 'pubspec.yaml');
    if (!fs.fileExists(spec)) {
      return null;
    }
    final dependencies = _dependencyNames(fs.readFile(spec));
    final unresolved = <String>[];
    for (final entry in published.entries) {
      if (!dependencies.contains(entry.key)) {
        continue;
      }
      var resolved = false;
      for (var poll = 0; poll < resolveAttempts; poll++) {
        if (await _isPublished(entry.key, entry.value)) {
          resolved = true;
          break;
        }
        _emit('   waiting for ${entry.key} ${entry.value} to resolve');
        // No sleep after the last attempt: the next line gives up, so the
        // final interval would only delay the failure by 15 s.
        if (poll + 1 < resolveAttempts) {
          await _pause(const Duration(seconds: 15));
        }
      }
      if (!resolved) {
        unresolved.add('${entry.key} ${entry.value}');
        _emit('   gave up waiting for ${entry.key} ${entry.value}');
      }
    }
    return unresolved.isEmpty ? null : unresolved.join(', ');
  }

  Future<bool> _isPublished(String package, String version) async {
    final versions = await registry.versions(package);
    return versions.contains(version);
  }

  Set<String> _alreadyOk(String? summaryText) {
    if (summaryText == null) {
      return <String>{};
    }
    return <String>{
      for (final line in const LineSplitter().convert(summaryText))
        if (line.split('\t').length >= 3 && line.split('\t')[2] == 'ok')
          line.split('\t')[1],
    };
  }

  String? _readSummaryFile() {
    final path = p.join(logDir, 'summary.tsv');
    return fs.fileExists(path) ? fs.readFile(path) : null;
  }

  /// This run's rows over the previous summary's.
  ///
  /// A repo skipped because the summary already had it ok keeps that ok row:
  /// overwriting it with `skipped` is what made the next `--resume` revisit it.
  String _renderSummary(List<TrainRecord> records, String? previous) {
    final stamp = '${_now().toUtc().toIso8601String().split('.').first}Z';
    final rows = <String, String>{};
    for (final line in const LineSplitter().convert(previous ?? '')) {
      final fields = line.split('\t');
      if (fields.length >= 3) {
        rows.putIfAbsent(fields[1], () => line);
      }
    }
    for (final record in records) {
      final prior = rows[record.repo]?.split('\t');
      final priorOk = prior != null && prior.length >= 3 && prior[2] == 'ok';
      if (record.outcome == StopOutcome.skipped && priorOk) {
        continue;
      }
      rows[record.repo] =
          '$stamp\t${record.repo}\t${record.outcome.name}\t${record.detail}';
    }
    return <String>[
      for (final row in rows.values) row,
      if (rows.isNotEmpty) '',
    ].join('\n');
  }
}
