/// A local stand-in for GitHub's artifact service.
///
/// `actions/upload-artifact` and `actions/download-artifact` are the seam the
/// mutation sweeps use to hand reports to the grader, so a local run that skips
/// them can never grade a sweep: the grader would find no input and either fail
/// or report on an empty directory. This store makes the pair work in-process —
/// files are copied into a per-run directory keyed by artifact name — so the
/// same workflow grades the same evidence locally that CI grades.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'model.dart';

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
  /// Returns the repo-relative files that were staged, for the caller's notes.
  List<String> upload({
    required String name,
    required List<String> paths,
    required String repoRoot,
  }) {
    final matched = <String>[];
    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      matched.addAll(_expand(trimmed, repoRoot));
    }
    if (matched.isEmpty) return const <String>[];

    final anchor =
        _leastCommonAncestor(matched.map((file) => p.dirname(file)).toList());
    final target = Directory(p.join(root.path, _sanitise(name)));
    for (final file in matched) {
      final relative = p.isWithin(anchor, file)
          ? p.relative(file, from: anchor)
          : p.basename(file);
      final destination = File(p.join(target.path, relative));
      destination.parent.createSync(recursive: true);
      File(file).copySync(destination.path);
    }
    return matched.map((file) => p.relative(file, from: repoRoot)).toList();
  }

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
    final target =
        p.isAbsolute(destination) ? destination : p.join(repoRoot, destination);
    if (!_inside(repoRoot, target)) {
      throw CiConfigError(
          'artifact destination escapes the repository: $destination');
    }

    if (name != null && name.trim().isNotEmpty) {
      final directory = Directory(p.join(root.path, _sanitise(name.trim())));
      if (!directory.existsSync()) return const <String>[];
      _copyTree(directory, Directory(target));
      return <String>[name.trim()];
    }

    final matcher = _globRegExp((pattern ?? '*').trim());
    final restored = <String>[];
    for (final entry in root.listSync().whereType<Directory>()) {
      final artifact = p.basename(entry.path);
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
        .toList()
      ..sort();
  }

  /// Expands one `path:` entry into the files it names.
  List<String> _expand(String entry, String repoRoot) {
    final absolute = p.isAbsolute(entry) ? entry : p.join(repoRoot, entry);
    if (!_inside(repoRoot, absolute)) {
      throw CiConfigError('artifact path escapes the repository: $entry');
    }
    if (!entry.contains('*') && !entry.contains('?')) {
      final type = FileSystemEntity.typeSync(absolute);
      if (type == FileSystemEntityType.file) return <String>[absolute];
      if (type == FileSystemEntityType.directory) {
        return Directory(absolute)
            .listSync(recursive: true)
            .whereType<File>()
            .map((file) => file.path)
            .toList()
          ..sort();
      }
      return const <String>[];
    }

    final pattern = _globRegExp(p.relative(absolute, from: repoRoot));
    final found = <String>[];
    for (final entity in _walk(repoRoot)) {
      final relative = p.relative(entity, from: repoRoot);
      if (pattern.hasMatch(relative)) found.add(entity);
    }
    found.sort();
    return found;
  }

  Iterable<String> _walk(String repoRoot) sync* {
    final stack = <Directory>[Directory(repoRoot)];
    while (stack.isNotEmpty) {
      final directory = stack.removeLast();
      for (final entity in directory.listSync(followLinks: false)) {
        final base = p.basename(entity.path);
        if (entity is Directory) {
          if (_skippedDirectories.contains(base)) continue;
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

  /// `*` stays inside one path segment, `**` crosses them — the two forms the
  /// workflows use.
  static RegExp _globRegExp(String glob) {
    final buffer = StringBuffer('^');
    for (var i = 0; i < glob.length; i++) {
      final char = glob[i];
      if (char == '*') {
        if (i + 1 < glob.length && glob[i + 1] == '*') {
          buffer.write('.*');
          i++;
        } else {
          buffer.write('[^/]*');
        }
      } else if (char == '?') {
        buffer.write('.');
      } else {
        buffer.write(RegExp.escape(char));
      }
    }
    buffer.write(r'$');
    return RegExp(buffer.toString());
  }

  /// True when [candidate] is [root] itself or lives below it.
  static bool _inside(String root, String candidate) {
    final normalizedRoot = p.normalize(root);
    final normalizedCandidate = p.normalize(candidate);
    return normalizedCandidate == normalizedRoot ||
        p.isWithin(normalizedRoot, normalizedCandidate);
  }

  static String _sanitise(String name) =>
      name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
}
