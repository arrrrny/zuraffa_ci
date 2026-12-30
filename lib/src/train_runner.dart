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
import 'package:yaml/yaml.dart';

import 'train_plan.dart';
part 'train/io.dart';
part 'train/io_process.dart';
part 'train/io_publish.dart';
part 'train/registry.dart';
part 'train/trainer.dart';

/// The paths of [lines] that are neither the train's own version files nor
/// build output it ignores — modified, added, OR untracked non-ignored. An
/// untracked file counts as foreign dirt: publishing it would ship the
/// maintainer's unsaved work (issue #296).
List<String> _foreignDirt(List<String> lines, Set<String> versionPaths) =>
    <String>[
      for (final line in lines)
        if (!_isIgnored(_porcelainPath(line)) &&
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

/// The pubspec sections that declare a package the resolver must see.
const List<String> _dependencySections = <String>[
  'dependencies',
  'dev_dependencies',
  'dependency_overrides',
];

/// The packages a pubspec declares, read as YAML.
///
/// Every dependency section counts: `dart pub get` resolves dev dependencies
/// and overrides too, so a sibling published there is waited for exactly like
/// a runtime one. A pubspec that is malformed, or a section that is not a map,
/// declares nothing rather than crashing the train: the publish that follows
/// reports the real resolver error.
Set<String> _dependencyNames(String pubspec) {
  final Object? document;
  try {
    document = loadYaml(pubspec);
  } on YamlException {
    return <String>{};
  }
  if (document is! Map) {
    return <String>{};
  }
  final names = <String>{};
  for (final section in _dependencySections) {
    final declared = document[section];
    if (declared is! Map) {
      continue;
    }
    for (final name in declared.keys) {
      if (name is String) {
        names.add(name);
      }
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
    if (split <= 0 || split == pair.length - 1) {
      stderr.writeln(
        'train: --version-for expects <repo>=<version>, '
        'got "$pair"',
      );
      stderr.writeln(parser.usage);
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
    await Directory(logDir).create(recursive: true);
  }
  try {
    final summary = await train.run(fleetVersion: args['version'] as String?);
    return summary.failed == 0 ? 0 : 1;
  } finally {
    resolvedRegistry.close();
  }
}
