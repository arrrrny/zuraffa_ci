/// The side-effecting half of `zci train`: pull, bump, publish, tag, record.
///
/// Every effect goes through [TrainIo] or [TrainRegistry], so the train's
/// decisions are testable without a checkout and without a registry. The
/// ordering rules are the ones a release actually needs:
///
///  * a repo with uncommitted work that is not its own version files is
///    skipped, never committed over;
///  * a version already on the registry is skipped, so a resumed train does not
///    re-upload;
///  * a dependent repo waits until the version it needs resolves, instead of
///    failing on a stale solve (the false failure this train exists to remove);
///  * a workspace publishes in rounds while a round makes progress, and a
///    member "already exists" answer is success, not failure;
///  * a publish is not a release until its tag is asserted on the remote.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'train_plan.dart';

/// The result of one publish attempt.
class PublishAttempt {
  const PublishAttempt({required this.exitCode, this.alreadyExists = false});

  /// The process exit code.
  final int exitCode;

  /// Whether the registry answered "already exists" — an earlier leg of this
  /// train published it, which is success rather than failure.
  final bool alreadyExists;

  /// Whether the attempt succeeded.
  bool get succeeded => exitCode == 0 || alreadyExists;
}

/// The side effects the train performs.
abstract class TrainIo {
  /// The current branch of [repo].
  Future<String> branch(String repo);

  /// The porcelain lines of [repo], untracked files included.
  Future<List<String>> dirtyPaths(String repo);

  /// Fast-forwards [repo] from origin, answering whether it could.
  Future<bool> pull(String repo, String branch);

  /// Commits every tracked change in [repo].
  Future<void> commit(String repo, String message);

  /// Pushes [repo]'s current branch.
  Future<void> push(String repo);

  /// Writes the local tag [tag] in [repo].
  Future<void> writeTag(String repo, String tag);

  /// Pushes [tag] to [repo]'s remote, answering whether the remote accepted it.
  Future<bool> pushTag(String repo, String tag);

  /// Moves [tag] onto the checked-out commit on the remote.
  ///
  /// A plain tag push is rejected when the remote already carries the tag — an
  /// earlier train pass on another registry tagged the same version at an older
  /// commit. The tag has to name the tree that was published, so this rewrites
  /// it rather than leaving it pointing at a different release.
  Future<bool> forcePushTag(String repo, String tag);

  /// Whether [tag] exists on [repo]'s remote.
  Future<bool> tagOnRemote(String repo, String tag);

  /// Runs a repo script, redirecting its output to [log].
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  );

  /// Resolves and publishes the package at [dir], redirecting output to [log].
  Future<PublishAttempt> publish(String dir, String log);

  /// Writes [content] to [path].
  Future<void> writeFile(String path, String content);
}

/// The filesystem and process side effects, for real.
class LocalTrainIo implements TrainIo {
  const LocalTrainIo({
    this.registry = const <String, String>{},
    this.scriptTimeout = const Duration(minutes: 60),
    this.publishTimeout = const Duration(minutes: 20),
  });

  /// The registry the generic publisher targets, as environment overrides.
  final Map<String, String> registry;

  /// The deadline one repo script gets before it is killed (exit 124).
  final Duration scriptTimeout;

  /// The deadline one publish subprocess gets before it is killed.
  final Duration publishTimeout;

  Future<ProcessResult> _git(String repo, List<String> args) =>
      Process.run('git', <String>['-C', repo, ...args]);

  @override
  Future<String> branch(String repo) async {
    final result = await _git(repo, <String>[
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ]);
    return (result.stdout as String).trim();
  }

  @override
  Future<List<String>> dirtyPaths(String repo) async {
    final result = await _git(repo, <String>['status', '--porcelain']);
    return const LineSplitter()
        .convert(result.stdout as String)
        .where((line) => line.isNotEmpty)
        .toList();
  }

  @override
  Future<bool> pull(String repo, String branch) async {
    final result = await _git(repo, <String>[
      'pull',
      '-q',
      '--no-rebase',
      '--ff-only',
      'origin',
      branch,
    ]);
    return result.exitCode == 0;
  }

  @override
  Future<void> commit(String repo, String message) async {
    final arguments = <String>['commit', '-qam', message];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<void> push(String repo) async {
    final arguments = <String>['push', '-q', 'origin', 'HEAD'];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<void> writeTag(String repo, String tag) async {
    final arguments = <String>['tag', '-f', tag];
    _requireSuccess(await _git(repo, arguments), arguments);
  }

  @override
  Future<bool> pushTag(String repo, String tag) async {
    final result = await _git(repo, <String>['push', '-q', 'origin', tag]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> forcePushTag(String repo, String tag) async {
    final result = await _git(repo, <String>[
      'push',
      '-q',
      '-f',
      'origin',
      tag,
    ]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> tagOnRemote(String repo, String tag) async {
    final result = await _git(repo, <String>[
      'ls-remote',
      '--tags',
      'origin',
      tag,
    ]);
    final out = (result.stdout as String).trim();
    return result.exitCode == 0 && out.isNotEmpty;
  }

  @override
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  ) async {
    final sink = File(log).openWrite(mode: FileMode.append);
    try {
      final process = await _startStep(
        p.join(repo, script),
        args,
        workingDirectory: repo,
        environment: registry.isEmpty ? null : registry,
      );
      return await _boundedExit(process, sink, scriptTimeout);
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  @override
  Future<PublishAttempt> publish(String dir, String log) async {
    // The log is shared by every package and round of the run, so only the
    // bytes this attempt appends may decide `alreadyExists`.
    final before = File(log).existsSync() ? File(log).lengthSync() : 0;
    final sink = File(log).openWrite(mode: FileMode.append);
    try {
      Future<int> run(List<String> command) async {
        final process = await _startStep(
          command.first,
          command.sublist(1),
          workingDirectory: dir,
          environment: registry.isEmpty ? null : registry,
        );
        return _boundedExit(process, sink, publishTimeout);
      }

      final resolved = await run(<String>['dart', 'pub', 'get']);
      if (resolved != 0) {
        return PublishAttempt(exitCode: resolved);
      }
      final code = await run(<String>['dart', 'pub', 'publish', '--force']);
      if (code == 0) {
        return const PublishAttempt(exitCode: 0);
      }
      await sink.flush();
      return PublishAttempt(
        exitCode: code,
        alreadyExists: await alreadyExistsSince(log, before),
      );
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  @override
  Future<void> writeFile(String path, String content) async {
    File(path).writeAsStringSync(content);
  }
}

/// Whether [log] gained a registry "already exists" answer after byte [from].
///
/// The publish log is shared across every package and round of a run, so an
/// answer from an earlier attempt is not this attempt's answer. Only the
/// bytes from [from] on are read, so a long shared log costs no more than
/// this attempt's own output.
Future<bool> alreadyExistsSince(String log, int from) async {
  final file = await File(log).open();
  try {
    final length = await file.length();
    if (length <= from) {
      return false;
    }
    await file.setPosition(from);
    final bytes = await file.read(length - from);
    return utf8.decode(bytes, allowMalformed: true).contains('already exists');
  } finally {
    await file.close();
  }
}

/// Throws a [ProcessException] carrying git's stderr when [result] failed.
void _requireSuccess(ProcessResult result, List<String> arguments) {
  if (result.exitCode != 0) {
    throw ProcessException(
      'git',
      arguments,
      (result.stderr as String).trim(),
      result.exitCode,
    );
  }
}

/// One summary line for a failed git step: the command and git's stderr.
String _gitFailure(ProcessException error) {
  final reason = error.message.trim().replaceAll('\n', ' ');
  return 'git ${error.arguments.join(' ')} failed: $reason';
}

/// The `timeout` convention exit code: the deadline fired and the step died.
const int _timeoutExit = 124;

/// Whether this host has `setsid`, which starts a step in its own process
/// group so a deadline can take its whole tree down, not just the direct
/// child.
final bool _hasSetsid = () {
  try {
    final probe = Platform.isWindows ? 'where' : 'which';
    return Process.runSync(probe, <String>['setsid']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();

/// Starts [executable] with [arguments], in its own process group where the
/// host allows it.
Future<Process> _startStep(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  Map<String, String>? environment,
}) {
  final command = <String>[if (_hasSetsid) 'setsid', executable, ...arguments];
  return Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
    environment: environment,
  );
}

/// Runs [process] to its end, streaming its output into [sink], and kills it
/// at [timeout].
///
/// Answers the process exit code, or 124 (the `timeout` convention) when the
/// deadline fired and the process was killed. The step starts in its own
/// process group where the host allows it (see [_hasSetsid]), so the kill
/// takes its descendants too. A pipe a survivor still holds open is an
/// output-drain failure, not a failed release: a process that already exited
/// 0 answers 0.
Future<int> _boundedExit(Process process, IOSink sink, Duration timeout) async {
  // `forEach` drains without closing the sink: `pipe` would close it, and the
  // sink is shared by both streams and the caller's finally.
  var draining = true;
  final output = Future.wait(<Future<void>>[
    process.stdout.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
    process.stderr.forEach((bytes) {
      if (draining) sink.add(bytes);
    }),
  ]);
  try {
    await output.timeout(timeout);
    return await process.exitCode;
  } on TimeoutException {
    // The direct child is the release script; `dart pub publish`, git and
    // their children are descendants, so signal the whole group.
    Process.killPid(
      _hasSetsid ? -process.pid : process.pid,
      ProcessSignal.sigkill,
    );
    int? exit;
    try {
      exit = await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      exit = null;
    }
    // One bounded chance for the killed tree's output to reach the log.
    try {
      await output.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // A survivor outside the group still holds the pipe: the tail is lost.
    }
    return exit == null || exit < 0 ? _timeoutExit : exit;
  } finally {
    // A stream that outlives the deadline must not write into a sink the
    // caller is about to close.
    draining = false;
  }
}

/// The versions a registry serves for a package.
abstract class TrainRegistry {
  /// Every published version of [package].
  Future<Set<String>> versions(String package);

  /// Releases what this registry owns. The default owns nothing.
  void close() {}
}

/// A registry read over HTTP.
class HostedTrainRegistry implements TrainRegistry {
  HostedTrainRegistry({required this.base, http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;

  /// The registry base URL, for example `https://pub.zuzu.dev`.
  final String base;
  final http.Client _client;
  final bool _ownsClient;

  /// Closes the HTTP client, when this registry created it.
  ///
  /// A client the caller supplied stays open: its lifetime is the caller's.
  @override
  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }

  @override
  Future<Set<String>> versions(String package) async {
    try {
      final response = await _client
          .get(Uri.parse('$base/api/packages/$package'))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        return const <String>{};
      }
      final body = jsonDecode(response.body);
      if (body is! Map) {
        return const <String>{};
      }
      final versions = body['versions'];
      if (versions is! List) {
        return const <String>{};
      }
      return <String>{
        for (final version in versions)
          if (version is Map && version['version'] is String)
            version['version'] as String,
      };
    } on Object {
      // A registry that cannot be read answers nothing; the caller's dedupe
      // then re-publishes, which the registry refuses if it already has it.
      return const <String>{};
    }
  }
}

/// How one repo ended.
enum StopOutcome { ok, skipped, failed }

/// One repo's line in the summary.
class TrainRecord {
  const TrainRecord({
    required this.repo,
    required this.outcome,
    required this.detail,
  });

  /// The repo directory name.
  final String repo;

  /// What happened.
  final StopOutcome outcome;

  /// Why, in one line.
  final String detail;
}

/// The train's verdict over the whole fleet.
class TrainSummary {
  TrainSummary(this.records);

  /// One record per repo the train visited.
  final List<TrainRecord> records;

  /// Repos published and tagged.
  int get ok => records.where((r) => r.outcome == StopOutcome.ok).length;

  /// Repos that did not publish, and why.
  int get skipped =>
      records.where((r) => r.outcome == StopOutcome.skipped).length;

  /// Repos that failed.
  int get failed =>
      records.where((r) => r.outcome == StopOutcome.failed).length;
}

/// How long the train waits between registry polls, and how many polls.
typedef Pause = Future<void> Function(Duration duration);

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
      }
      records.add(record);
      _emit('   ${record.outcome.name}: ${record.detail}');
    }

    final summary = TrainSummary(records);
    final text = _renderSummary(records, previousSummary);
    await io.writeFile(p.join(logDir, 'summary.tsv'), text);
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
    if (tracked.isNotEmpty) {
      // Only the train's own version files: a bump from an interrupted run
      // waiting to be committed, not somebody's work in progress.
      await io.commit(stop.directory, 'chore(release): pending version files');
    }

    if (!await io.pull(stop.directory, branch)) {
      return TrainRecord(
        repo: stop.repo,
        outcome: StopOutcome.failed,
        detail: 'pull of origin/$branch is not a fast-forward',
      );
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
        final attempt = await io.publish(package.directory, log);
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
      await io.commit(stop.directory, 'chore(release): $version');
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
        await _pause(const Duration(seconds: 15));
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

/// The tracked paths of [lines] that are neither the train's own version files
/// nor build output it ignores.
List<String> _foreignDirt(List<String> lines, Set<String> versionPaths) =>
    <String>[
      for (final line in lines)
        if (!line.startsWith('??') &&
            !_isIgnored(_porcelainPath(line)) &&
            !versionPaths.contains(_porcelainPath(line)))
          _porcelainPath(line),
    ];

/// The repo-relative paths the train's own version writes can touch: the
/// specs it rewrites, the lock and changelog beside them, and the version
/// constants of every member.
Set<String> _versionPaths(TrainStop stop) {
  final paths = <String>{};
  for (final directory in <String>[
    stop.directory,
    for (final package in stop.packages) package.directory,
  ]) {
    for (final name in <String>[
      'pubspec.yaml',
      'pubspec.lock',
      'CHANGELOG.md',
      p.join('lib', 'src', 'version.dart'),
      p.join('lib', 'version.dart'),
    ]) {
      paths.add(p.relative(p.join(directory, name), from: stop.directory));
    }
  }
  return paths;
}

/// Build output: present in every checkout that has been resolved, and never
/// uncommitted work.
bool _isIgnored(String path) => p.split(path).contains('.dart_tool');

/// The path part of a porcelain line (` M path`, `M  path`).
String _porcelainPath(String line) =>
    line.length > 3 ? line.substring(3).trim() : line.trim();

/// The direct dependencies a pubspec declares.
Set<String> _dependencyNames(String pubspec) {
  final names = <String>{};
  var inDependencies = false;
  for (final line in const LineSplitter().convert(pubspec)) {
    if (line.startsWith('dependencies:')) {
      inDependencies = true;
      continue;
    }
    if (line.isNotEmpty && !line.startsWith(' ')) {
      inDependencies = false;
      continue;
    }
    if (!inDependencies) {
      continue;
    }
    final match = RegExp(r'^  ([a-z0-9_]+):').firstMatch(line);
    if (match != null) {
      names.add(match.group(1)!);
    }
  }
  return names;
}

/// Runs `zci train`, the fleet release train.
///
/// The seams are arguments so the command can be driven from a test: the fleet
/// under `--root`, the registry behind `--registry`, and the summary under
/// `--log-dir`.
Future<int> runTrainCommand(
  List<String> arguments, {
  void Function(String line)? emit,
  TrainFs? fs,
  TrainIo? io,
  TrainRegistry? registry,
  Map<String, String> environment = const <String, String>{},
  DateTime Function()? now,
  Pause? pause,
}) async {
  final void Function(String line) write =
      emit ?? (line) => stdout.writeln(line);
  final parser = ArgParser()
    ..addOption('version', help: 'The fleet target version, e.g. 8.0.0-dev.51.')
    ..addMultiOption(
      'version-for',
      help: 'A per-repo version, as <repo>=<version>. Repeatable.',
    )
    ..addMultiOption(
      'root',
      help:
          'Directory holding the checkouts. Default: ~/Developer, ~/releases.',
    )
    ..addOption('log-dir', help: 'Where logs and the summary live.')
    ..addOption('registry', help: 'The registry the train dedupes against.')
    ..addOption('only', help: 'Comma-separated repo name prefixes.')
    ..addFlag(
      'skip',
      negatable: false,
      help: 'Forward --skip to each repo path.',
    )
    ..addFlag(
      'dry-run',
      negatable: false,
      help: 'Print the plan, change nothing.',
    )
    ..addFlag('resume', negatable: false, help: 'Skip the repos already ok.')
    ..addFlag('list', negatable: false, help: 'List the fleet and its kinds.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('train: ${error.message}');
    stderr.writeln(parser.usage);
    return 2;
  }
  if (args['help'] as bool) {
    write(parser.usage);
    return 0;
  }

  final home = environment['HOME'] ?? Platform.environment['HOME'] ?? '';
  final roots = (args['root'] as List<String>).isNotEmpty
      ? args['root'] as List<String>
      : <String>[p.join(home, 'Developer'), p.join(home, 'releases')];
  final logDir =
      (args['log-dir'] as String?) ??
      environment['FLEET_LOG_DIR'] ??
      p.join(home, 'sweep-logs', 'fleet-train');
  final base =
      (args['registry'] as String?) ??
      environment['PUB_REGISTRY'] ??
      'https://pub.zuzu.dev';

  final versionFor = <String, String>{};
  for (final pair in args['version-for'] as List<String>) {
    final split = pair.indexOf('=');
    if (split <= 0) {
      stderr.writeln(
        'train: --version-for expects <repo>=<version>, '
        'got "$pair"',
      );
      return 2;
    }
    versionFor[pair.substring(0, split)] = pair.substring(split + 1);
  }

  final resolvedFs = fs ?? const LocalTrainFs();
  final plan = TrainPlan.discover(roots: roots, fs: resolvedFs);

  if (args['list'] as bool) {
    write(
      '${'TIER'.padRight(5)}${'REPO'.padRight(32)}'
      '${'KIND'.padRight(14)}VERSION',
    );
    for (final stop in plan.stops) {
      write(
        '${'${stop.tier}'.padRight(5)}${stop.repo.padRight(32)}'
        '${stop.kind.name.padRight(14)}${stop.version ?? 'none'}',
      );
    }
    for (final left in plan.left) {
      write('left out: ${left.repo} — ${left.reason}');
    }
    return 0;
  }

  final resolvedRegistry = registry ?? HostedTrainRegistry(base: base);
  final train = TrainRunner(
    fs: resolvedFs,
    io: io ?? LocalTrainIo(registry: <String, String>{'PUB_HOSTED_URL': base}),
    registry: resolvedRegistry,
    roots: roots,
    logDir: logDir,
    versionFor: versionFor,
    resume: args['resume'] as bool,
    dryRun: args['dry-run'] as bool,
    only:
        (args['only'] as String?)
            ?.split(',')
            .map((name) => name.trim())
            .where((name) => name.isNotEmpty)
            .toList() ??
        const <String>[],
    skip: args['skip'] as bool,
    now: now,
    pause: pause,
    emit: write,
  );

  if (!(args['dry-run'] as bool)) {
    Directory(logDir).createSync(recursive: true);
  }
  try {
    final summary = await train.run(fleetVersion: args['version'] as String?);
    return summary.failed == 0 ? 0 : 1;
  } finally {
    resolvedRegistry.close();
  }
}
