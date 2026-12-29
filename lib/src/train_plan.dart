/// The pure half of `zci train`: what the fleet contains, how each repo
/// publishes, and what version each one is asked to reach.
///
/// Nothing here touches the disk on its own — every fact arrives through
/// [TrainFs] — so the fleet can be described in a test without a checkout, and
/// the version plan can be printed before a single file is written.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';
part 'train_plan_graph.dart';
part 'train_plan_plan.dart';

/// The filesystem facts the plan needs, and nothing more.
abstract class TrainFs {
  /// Whether a file exists at [path].
  bool fileExists(String path);

  /// Whether a directory exists at [path].
  bool directoryExists(String path);

  /// The contents of the file at [path]; throws when it is absent.
  String readFile(String path);

  /// Whether [path] is an executable file.
  bool isExecutable(String path);

  /// The entry names of [directory], absent when it does not exist.
  List<String> listDirectory(String directory);
}

/// The real filesystem.
class LocalTrainFs implements TrainFs {
  const LocalTrainFs();

  @override
  bool fileExists(String path) => File(path).existsSync();

  @override
  bool directoryExists(String path) => Directory(path).existsSync();

  @override
  String readFile(String path) => File(path).readAsStringSync();

  @override
  bool isExecutable(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      return false;
    }
    final mode = file.statSync().mode;
    // Any of the user/group/other execute bits.
    return mode & 0x49 != 0;
  }

  @override
  List<String> listDirectory(String directory) {
    final dir = Directory(directory);
    if (!dir.existsSync()) {
      return const <String>[];
    }
    return dir.listSync().map((entity) => p.basename(entity.path)).toList()
      ..sort();
  }
}

/// How a repo reaches the registry.
enum ReleaseKind {
  /// `scripts/publish.sh <version> [notes] [--skip]`.
  publishScript,

  /// `scripts/release.sh <environment> --version <v> [--skip]`.
  releaseScript,

  /// More than one publishable member, published one at a time.
  workspace,

  /// A single publishable package, published with `dart pub publish`.
  pub,

  /// Nothing to publish and no release script.
  none,
}

/// One publishable package of a repo.
class TrainPackage {
  const TrainPackage({
    required this.name,
    required this.directory,
    this.version,
  });

  /// The package name from its pubspec.
  final String name;

  /// The package directory.
  final String directory;

  /// The version line of its pubspec, when it has one.
  final String? version;
}

/// One repo the train stops at.
class TrainStop {
  const TrainStop({
    required this.repo,
    required this.directory,
    required this.tier,
    required this.kind,
    required this.packages,
  });

  /// The repo directory name.
  final String repo;

  /// The repo directory.
  final String directory;

  /// The dependency tier: 1 publishes first, 7 last.
  final int tier;

  /// How this repo reaches the registry.
  final ReleaseKind kind;

  /// Its publishable packages, in directory order.
  final List<TrainPackage> packages;

  /// The first publishable package, the one whose name and version the train
  /// reports.
  TrainPackage? get head => packages.isEmpty ? null : packages.first;

  /// The repo's current version, from its first publishable package.
  String? get version => head?.version;
}

/// A candidate the train deliberately left out, and why.
class TrainLeft {
  const TrainLeft({required this.repo, required this.reason});

  /// The directory name.
  final String repo;

  /// Why it is not in the train.
  final String reason;
}

/// What one repo is asked to reach.
class TrainTarget {
  const TrainTarget({required this.stop, this.version, required this.reason});

  /// The repo.
  final TrainStop stop;

  /// The version to write, or null to leave the repo's version alone.
  final String? version;

  /// Why, in one line, so a dry run explains itself.
  final String reason;
}

/// Repos the train never touches, with the reason it does not.
const Map<String, String> trainExclusions = <String, String>{
  'zorphy': 'own 3.9.x line and its own release process',
  'zuraffa_ci': 'own semver (1.x), tooling rather than a published plugin',
  'zuraffa_mutation_gate': 'own semver (0.x), tooling rather than a plugin',
  'zuraffa_browser': 'private app',
  'zuraffa_browser_core': 'private library',
  'zuraffa_flutter': 'published by zuraffa/scripts/publish.sh in the same run',
  'zuraffa-zed': 'a Zed extension, shipped as a PR to the extensions repo',
  'zuraffa-demo': 'not a published package',
  'zuraffa-speckit': 'not a published package',
};
