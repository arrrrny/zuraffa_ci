// The recursive glob-directory expansion behind `zci file-length-check`'s
// `--roots` globs, extracted from `file_length_check.dart` so the command's
// implementation stays under the 600-line ceiling it enforces (issue #411).
// The behaviour is identical: the logic moved here verbatim, with no state —
// the function is pure over (segments, index, current), so the repository root
// is not needed here.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'glob.dart';

/// Expands the glob [segments] (split on `/`) against the filesystem from
/// [current], returning the matching directories. `**` also matches zero
/// segments; a literal segment that is not a directory yields no results; a
/// `?` segment matches one non-`/` character per `?` and, when it is the last
/// segment, matches a file too (so a root like `lib/?.dart` finds the file it
/// names).
List<String> expandGlobDirs(List<String> segments, int index, String current) {
  if (index == segments.length) return [current];
  final segment = segments[index];
  if (segment.contains('?')) {
    // A `?` pattern matches one non-`/` character per `?` (see glob.dart),
    // and — unlike `*`, which expands directories only — a pattern with `?`
    // also matches a file when it is the last segment, so a root like
    // `lib/?.dart` finds the file it names.
    final results = <String>[];
    final children = Directory(current).listSync()
      ..sort((a, b) => a.path.compareTo(b.path));
    final isLast = index == segments.length - 1;
    for (final child in children) {
      if (!matchesGlob(segment, p.basename(child.path))) continue;
      if (isLast) {
        // A file root is scanned too (`_collectDartFiles` handles files).
        results.add(child.path);
      } else if (child is Directory) {
        results.addAll(expandGlobDirs(segments, index + 1, child.path));
      }
    }
    return results;
  }
  if (segment != '*' && segment != '**') {
    final next = p.join(current, segment);
    if (FileSystemEntity.typeSync(next) != FileSystemEntityType.directory) {
      return const <String>[];
    }
    return expandGlobDirs(segments, index + 1, next);
  }
  final results = <String>[];
  if (segment == '**') {
    // `**` also matches zero segments.
    results.addAll(expandGlobDirs(segments, index + 1, current));
  }
  final children = Directory(current).listSync()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final child in children) {
    if (child is Directory) {
      results.addAll(expandGlobDirs(segments, index + 1, child.path));
    }
  }
  return results;
}
