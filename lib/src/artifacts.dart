/// A local stand-in for GitHub's artifact service.
///
/// `actions/upload-artifact` and `actions/download-artifact` are the seam the
/// mutation sweeps use to hand reports to the grader, so a local run that skips
/// them can never grade a sweep: the grader would find no input and either fail
/// or report on an empty directory. This store makes the pair work in-process —
/// files are copied into a per-run directory keyed by artifact name — so the
/// same workflow grades the same evidence locally that CI grades.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'glob.dart';
import 'model.dart';
import 'paths.dart';
import 'sha256.dart';

/// Holds the artifacts of one local run.
class LocalArtifactStore {
  LocalArtifactStore(this.root);

  /// Where artifacts are staged. Created on demand.
  final Directory root;

  /// Directories never searched when a path carries a wildcard.
  static const Set<String> _skippedDirectories = <String>{
    '.git',
    '.dart_tool',
    'build',
    '.pub-cache',
  };

  /// Stages the files [paths] names as the artifact [name].
  ///
  /// Mirrors GitHub's least-common-ancestor rule: the archived tree is stored
  /// relative to the common prefix of the matched files, so uploading a single
  /// directory (`path: shard-out`) puts its *contents* at the artifact root.
  ///
  /// [allowedRoots] are additional roots a path may be named from. A job's
  /// `${{ runner.temp }}` is a sibling of the workspace under `--merge-with`,
  /// so a workflow that tars its checkout there would otherwise be refused.
  /// A path outside the repository and every allowed root is still refused.
  ///
  /// Returns the repo-relative files that were staged, for the caller's notes.
  List<String> upload({
    required String name,
    required List<String> paths,
    required String repoRoot,
    List<String> allowedRoots = const <String>[],
  }) {
    final matched = <String>[];
    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      matched.addAll(_expand(trimmed, repoRoot, allowedRoots));
    }
    if (matched.isEmpty) return const <String>[];

    final anchor = _leastCommonAncestor(
      matched.map((file) => p.dirname(file)).toList(),
    );
    final target = Directory(p.join(root.path, _sanitise(name)));
    // Stage beside the target, then swap. Copying file by file straight into
    // the target merges a re-upload with the previous one, so a file the new
    // upload no longer contains survives as stale evidence; a staging
    // directory is also private to this call, so two uploads of one name
    // cannot interleave their copies.
    final scratch = _scratchDirectory();
    final staging = Directory(p.join(scratch.path, 'upload-${_uniqueSuffix()}'))
      ..createSync(recursive: true);
    try {
      for (final file in matched) {
        final relative = p.isWithin(anchor, file)
            ? p.relative(file, from: anchor)
            : p.basename(file);
        final destination = File(p.join(staging.path, relative));
        destination.parent.createSync(recursive: true);
        File(file).copySync(destination.path);
      }
      _replace(staging, target, scratch);
    } finally {
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      if (scratch.existsSync() && scratch.listSync().isEmpty) {
        scratch.deleteSync();
      }
    }
    return matched.map((file) => p.relative(file, from: repoRoot)).toList();
  }

  /// The directory uploads are staged in and replaced artifacts retired to.
  /// A dot directory, so [names] and pattern downloads never report it.
  static const String _scratchName = '.tmp';

  Directory _scratchDirectory() =>
      Directory(p.join(root.path, _scratchName))..createSync(recursive: true);

  /// Moves [staging] into [target]'s place, replacing whatever it held.
  ///
  /// The swap is a rename, so a reader never sees a half-written artifact: the
  /// old directory is retired first and deleted only after the new one is in
  /// place.
  static void _replace(Directory staging, Directory target, Directory scratch) {
    if (!target.existsSync()) {
      staging.renameSync(target.path);
      return;
    }
    final retired = Directory(
      p.join(scratch.path, 'retired-${_uniqueSuffix()}'),
    );
    target.renameSync(retired.path);
    staging.renameSync(target.path);
    retired.deleteSync(recursive: true);
  }

  static int _sequence = 0;

  /// A name no concurrent upload can share: the process id separates
  /// processes, the counter separates calls inside one.
  static String _uniqueSuffix() =>
      '$pid-${DateTime.now().microsecondsSinceEpoch}-${_sequence++}';

  /// Restores artifacts into [destination].
  ///
  /// `name` selects one artifact and extracts it directly into [destination];
  /// `pattern` (GitHub's `mutation-shard-*`) extracts each match into its own
  /// subdirectory named after the artifact, which is the layout the graders are
  /// written against.
  ///
  /// Returns the artifact names that were restored.
  List<String> download({
    required String repoRoot,
    required String destination,
    String? name,
    String? pattern,
  }) {
    if (!root.existsSync()) return const <String>[];
    final target = p.isAbsolute(destination)
        ? destination
        : p.join(repoRoot, destination);
    if (!insideResolved(repoRoot, target)) {
      throw CiConfigError(
        'artifact destination escapes the repository: $destination',
      );
    }

    if (name != null && name.trim().isNotEmpty) {
      final directory = Directory(p.join(root.path, _sanitise(name.trim())));
      if (!directory.existsSync()) return const <String>[];
      _copyTree(directory, Directory(target));
      return <String>[name.trim()];
    }

    final matcher = globToRegExp((pattern ?? '*').trim());
    final restored = <String>[];
    for (final entry in root.listSync().whereType<Directory>()) {
      final artifact = p.basename(entry.path);
      if (artifact == _scratchName) continue;
      if (!matcher.hasMatch(artifact)) continue;
      _copyTree(entry, Directory(p.join(target, artifact)));
      restored.add(artifact);
    }
    return restored;
  }

  /// Every artifact staged so far, for the report.
  List<String> get names {
    if (!root.existsSync()) return const <String>[];
    return root
        .listSync()
        .whereType<Directory>()
        .map((d) => p.basename(d.path))
        .where((name) => name != _scratchName)
        .toList()
      ..sort();
  }

  /// Expands one `path:` entry into the files it names.
  List<String> _expand(
    String entry,
    String repoRoot,
    List<String> allowedRoots,
  ) {
    final absolute = p.isAbsolute(entry) ? entry : p.join(repoRoot, entry);
    final root = _rootFor(absolute, repoRoot, allowedRoots);
    if (root == null) {
      throw CiConfigError('artifact path escapes the repository: $entry');
    }
    if (!entry.contains('*') && !entry.contains('?')) {
      final type = FileSystemEntity.typeSync(absolute, followLinks: false);
      if (type == FileSystemEntityType.link) {
        // A link resolving outside the chosen root is an escape; one resolving
        // inside (the repo, or an allowed root _rootFor selected) is its
        // target and is uploaded as the target, never as the link. A link
        // that cannot be resolved (broken or looping) has no target to upload
        // and is skipped like any other missing entry.
        if (!insideResolved(root, absolute)) {
          throw CiConfigError('artifact path escapes the repository: $entry');
        }
        final resolved = resolveLink(absolute);
        if (resolved == null) return const <String>[];
        if (FileSystemEntity.typeSync(resolved) ==
            FileSystemEntityType.directory) {
          return Directory(resolved)
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()
              .map((file) => file.path)
              .toList()
            ..sort();
        }
        return <String>[resolved];
      }
      if (type == FileSystemEntityType.file) return <String>[absolute];
      if (type == FileSystemEntityType.directory) {
        return Directory(absolute)
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .map((file) => file.path)
            .toList()
          ..sort();
      }
      return const <String>[];
    }

    final pattern = globToRegExp(p.relative(absolute, from: root));
    final found = <String>[];
    for (final entity in _walk(root)) {
      final relative = p.relative(entity, from: root);
      if (pattern.hasMatch(relative)) found.add(entity);
    }
    found.sort();
    return found;
  }

  /// The root [absolute] is resolved against: the repository first, then an
  /// allowed root. Null when it is outside every root.
  ///
  /// The repository wins when the roots nest, so a path inside the checkout is
  /// always walked from the checkout and never from a wider allowed root.
  static String? _rootFor(
    String absolute,
    String repoRoot,
    List<String> allowedRoots,
  ) {
    if (insideResolved(repoRoot, absolute)) return repoRoot;
    for (final root in allowedRoots) {
      if (insideResolved(root, absolute)) return root;
    }
    return null;
  }

  Iterable<String> _walk(String root) sync* {
    final stack = <Directory>[Directory(root)];
    while (stack.isNotEmpty) {
      final directory = stack.removeLast();
      for (final entity in directory.listSync(followLinks: false)) {
        final base = p.basename(entity.path);
        if (_skippedDirectories.contains(base)) continue;
        if (entity is Directory) {
          stack.add(entity);
        } else if (entity is File) {
          yield entity.path;
        }
      }
    }
  }

  static void _copyTree(Directory source, Directory destination) {
    for (final file in source.listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: source.path);
      final target = File(p.join(destination.path, relative));
      target.parent.createSync(recursive: true);
      file.copySync(target.path);
    }
  }

  static String _leastCommonAncestor(List<String> directories) {
    if (directories.isEmpty) return '.';
    var common = p.split(directories.first);
    for (final directory in directories.skip(1)) {
      final parts = p.split(directory);
      var length = 0;
      while (length < common.length &&
          length < parts.length &&
          common[length] == parts[length]) {
        length++;
      }
      common = common.sublist(0, length);
    }
    return common.isEmpty ? p.separator : common.join(p.separator);
  }

  /// The directory key for an artifact [name].
  ///
  /// Distinct names can fold to the same safe text (`a/b` and `a_b`), so a
  /// name that had to change carries a digest of the original: two artifacts
  /// never share one directory, and one name always maps to the same one.
  static String _sanitise(String name) {
    final safe = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (safe == name) return safe;
    final digest = sha256Hex(utf8.encode(name)).substring(0, 12);
    return '$safe-$digest';
  }
}
