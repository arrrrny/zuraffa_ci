/// Path containment, one implementation for the runner, the artifact store
/// and the coverage gate.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// True when [candidate] is [root] itself or lives below it.
///
/// Both sides are normalised first, so `a/b/../b/c` is still inside `a/b` and
/// a prefix that merely shares characters (`a/bc` against `a/b`) is not.
bool inside(String root, String candidate) {
  final normalizedRoot = p.normalize(root);
  final normalizedCandidate = p.normalize(candidate);
  return normalizedCandidate == normalizedRoot ||
      p.isWithin(normalizedRoot, normalizedCandidate);
}

/// True when [candidate] resolves to [root] itself or a path below it,
/// following symlinks; [inside] compares normalised text only, so a symlink
/// that points outside the root slips through it.
///
/// [root] is resolved with `Directory(root).resolveSymbolicLinksSync()`,
/// falling back to `p.normalize(p.absolute(root))` when it is absent.
/// [candidate] is walked up to its nearest existing ancestor, symlink-resolved
/// there, with any non-existent trailing segments re-appended, so a
/// not-yet-created destination under the root still compares true. A broken
/// link resolves its parent and the containment is decided on the parent, so
/// a broken link never silently escapes either.
bool insideResolved(String root, String candidate) {
  final resolvedRoot = _resolveDirectory(root);
  final resolvedCandidate = _resolveAllowingMissing(candidate);
  return inside(resolvedRoot, resolvedCandidate);
}

/// The real path of [root], symlinks resolved; the normalised absolute path
/// when the directory does not exist.
String _resolveDirectory(String root) {
  try {
    return Directory(root).resolveSymbolicLinksSync();
  } on FileSystemException {
    return p.normalize(p.absolute(root));
  }
}

/// Resolves [path] for a containment check: the longest existing prefix is
/// symlink-resolved and the non-existent tail is re-appended, so a destination
/// that does not exist yet is judged by its real parent. A broken symlink is
/// kept in the tail and its parent becomes the anchor, so containment is
/// decided on the real directory rather than trusted from the link text.
String _resolveAllowingMissing(String path) {
  final absolute = p.isAbsolute(path) ? path : p.absolute(path);
  var existing = absolute;
  final tail = <String>[];
  while (true) {
    final type = FileSystemEntity.typeSync(existing, followLinks: false);
    if (type == FileSystemEntityType.link) {
      try {
        return p.joinAll([File(existing).resolveSymbolicLinksSync(), ...tail]);
      } on FileSystemException {
        // Broken link: it is the tail, the parent is the anchor.
        tail.insert(0, p.basename(existing));
        final parent = p.dirname(existing);
        if (parent == existing) return p.normalize(absolute);
        existing = parent;
        continue;
      }
    }
    if (type == FileSystemEntityType.notFound) {
      tail.insert(0, p.basename(existing));
      final parent = p.dirname(existing);
      if (parent == existing) return p.normalize(absolute);
      existing = parent;
      continue;
    }
    // Exists and is not a link: anchor here, resolving symlinked ancestors.
    try {
      return p.joinAll([File(existing).resolveSymbolicLinksSync(), ...tail]);
    } on FileSystemException {
      return p.joinAll([p.normalize(existing), ...tail]);
    }
  }
}

/// The real path the symlink at [link] resolves to, or null when it cannot be
/// resolved — a broken target or a link loop.
///
/// Resolution is a property of the path, not of one entity type: the same
/// call resolves a link to a file or a link to a directory, so callers name
/// the link intent instead of wrapping a possibly-directory path in a `File`.
String? resolveLink(String link) {
  try {
    return Link(link).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null;
  }
}

/// The directory `dart pub global activate` installs executables into.
///
/// [environment] is the process environment (tests inject it because
/// `Platform.environment` cannot change in-process): `PUB_CACHE` wins over the
/// SDK default `$HOME/.pub-cache`, exactly as the pub client reads it. Steps
/// that activate a global tool and then invoke it need this directory on
/// PATH.
String pubCacheBin(Map<String, String> environment) {
  final cache = environment['PUB_CACHE'];
  final root = cache == null || cache.isEmpty
      ? p.join(environment['HOME'] ?? '', '.pub-cache')
      : cache;
  return p.join(root, 'bin');
}
