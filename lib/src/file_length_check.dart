/// The `zci file-length-check` subcommand: a physical line-count ceiling over
/// hand-written `.dart` files, with a ratchet allowlist for staged adoption.
///
/// Pure filesystem scanning — no `package:analyzer` — so it stays fast and can
/// run on every repository on every push. The counting rule is POSIX `wc -l`
/// strict: the count is the number of newline characters, so a file without a
/// trailing newline counts one fewer line than it has visual lines (documented
/// in `--help` and the README).
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'glob.dart';
import 'paths.dart';

/// Generated-output patterns excluded from the ceiling by default.
///
/// They are always active: the gate never counts generated output and never
/// lets a hand-written file hide behind one of these patterns. `--exclude`
/// adds patterns on top of them; it cannot remove them.
const List<String> kDefaultExcludes = <String>[
  '**/*.g.dart',
  '**/*.zorphy.dart',
  '**/*.zorphy2.dart',
  '**/*.g.theme.dart',
  '**/*.freezed.dart',
  '**/oss_licenses.dart',
];

/// The default ceiling, and the default scan root.
const int kDefaultMaxLines = 600;
const String kDefaultRoots = 'lib';

/// Why a file is reported.
enum FileLengthKind {
  /// Over the ceiling and not covered by a valid allowlist entry.
  exceeded,

  /// Allowlisted, but the file no longer exists on disk.
  allowlistStale,

  /// Allowlisted, but the file is now at or below the ceiling: the entry is
  /// unnecessary and must be pruned (allowlists only shrink, never rot).
  allowlistShrunk,

  /// Allowlisted, but the file grew past its recorded baseline.
  allowlistOverBaseline,
}

/// One file that breaks the ceiling or the allowlist, sorted by path.
class FileLengthIssue {
  FileLengthIssue({
    required this.path,
    required this.kind,
    required this.lines,
    required this.limit,
    this.baseline,
  });

  /// The path relative to the repository root, forward slashes.
  final String path;

  final FileLengthKind kind;

  /// The file's current line count; `0` for [FileLengthKind.allowlistStale],
  /// where the file is gone.
  final int lines;

  /// The ceiling the file is measured against.
  final int limit;

  /// The allowlist's recorded baseline, for allowlist kinds.
  final int? baseline;

  @override
  String toString() => switch (kind) {
    FileLengthKind.exceeded =>
      '$path: $lines lines exceeds the $limit-line ceiling',
    FileLengthKind.allowlistStale =>
      '$path: allowlisted but no longer exists (stale entry)',
    FileLengthKind.allowlistShrunk =>
      '$path: allowlisted but now $lines lines (<= $limit); '
          'remove the allowlist entry',
    FileLengthKind.allowlistOverBaseline =>
      '$path: $lines lines exceeds its allowlist baseline of $baseline',
  };
}

/// The outcome of one scan: the issues, plus the counts the report prints.
class FileLengthReport {
  FileLengthReport({
    required this.maxLines,
    required this.roots,
    required this.scanned,
    required this.excluded,
    required this.issues,
  });

  final int maxLines;

  /// The root tokens as given (sorted for deterministic output).
  final List<String> roots;

  /// `.dart` files that were scanned, relative to the root, sorted.
  final List<String> scanned;

  /// `.dart` files skipped by the exclude patterns, sorted.
  final List<String> excluded;

  /// Every violation and allowlist problem, sorted by path.
  final List<FileLengthIssue> issues;

  bool get ok => issues.isEmpty;
}

/// A scanned file with its line count.
class _ScannedFile {
  _ScannedFile(this.path, this.lines);
  final String path;
  final int lines;
}

/// One allowlist entry: a path and the line count it was allowed at.
class _AllowlistEntry {
  _AllowlistEntry(this.path, this.lines);
  final String path;
  final int lines;
}

/// The `zci file-length-check` command.
///
///   zci file-length-check [--max-lines N] [--roots csv] [--exclude glob ...]
///                         [--allowlist path] [--format text|json]
///
/// Exit codes: `0` every scanned file is within the ceiling and the allowlist
/// is clean; `1` a file exceeds the ceiling or the allowlist is stale/shrunk/
/// over-baseline; `2` bad arguments, an unreadable allowlist, a missing root,
/// or zero non-excluded files matched (fails closed — never a silent pass).
class FileLengthCheck {
  FileLengthCheck({required this.root, void Function(String)? emit})
    : emit = emit ?? stdout.writeln;

  /// The repository root every root/allowlist/path is relative to.
  final String root;

  final void Function(String) emit;

  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'max-lines',
        defaultsTo: '$kDefaultMaxLines',
        help: 'The ceiling; fail closed when below 1 or not an integer.',
      )
      ..addOption(
        'roots',
        defaultsTo: kDefaultRoots,
        help:
            'Comma-separated roots or globs, relative to the repository root.',
      )
      ..addMultiOption(
        'exclude',
        help:
            'Extra glob patterns to skip; the generated-output excludes '
            'are always active.',
      )
      ..addOption(
        'allowlist',
        help: 'Ratchet allowlist (path + recorded baseline). Only shrinks.',
      )
      ..addOption(
        'format',
        defaultsTo: 'text',
        allowed: const <String>['text', 'json'],
        help: 'Output format; deterministic, no timestamps or absolute paths.',
      )
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      emit('file-length-check: ${error.message}\n\n${_usage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }

    final maxLines = int.tryParse(args['max-lines'] as String);
    if (maxLines == null || maxLines < 1) {
      emit(
        'file-length-check: --max-lines must be an integer >= 1 '
        '(got "${args['max-lines']}")\n\n${_usage(parser)}',
      );
      return 2;
    }
    final format = args['format'] as String;
    if (format != 'text' && format != 'json') {
      emit(
        'file-length-check: --format must be text or json '
        '(got "$format")\n\n${_usage(parser)}',
      );
      return 2;
    }

    final rootTokens = _splitRoots(args['roots'] as String);
    final excludePatterns = <String>[
      ...kDefaultExcludes,
      ...(args['exclude'] as List<String>),
    ];

    final allowlistPath = args['allowlist'] as String?;
    final List<_AllowlistEntry> allowlist = <_AllowlistEntry>[];
    if (allowlistPath != null) {
      final read = _readAllowlist(p.join(root, allowlistPath));
      if (read.error != null) {
        emit(
          'file-length-check: allowlist "$allowlistPath" is ${read.error}\n\n'
          '${_usage(parser)}',
        );
        return 2;
      }
      allowlist.addAll(read.entries);
    }

    final scan = _scan(rootTokens, excludePatterns);
    if (scan.error != null) {
      emit('file-length-check: ${scan.error}\n\n${_usage(parser)}');
      return 2;
    }
    if (scan.scanned.isEmpty) {
      emit(
        'file-length-check: no non-excluded .dart files matched under '
        'roots "${rootTokens.join(',')}" (fail closed)\n\n${_usage(parser)}',
      );
      return 2;
    }

    final report = _evaluate(
      scanned: scan.scanned,
      excluded: scan.excluded,
      allowlist: allowlist,
      maxLines: maxLines,
      roots: rootTokens,
    );

    if (format == 'json') {
      emit(_renderJson(report));
    } else {
      emit(_renderText(report));
    }
    return report.ok ? 0 : 1;
  }

  FileLengthReport _evaluate({
    required List<_ScannedFile> scanned,
    required List<String> excluded,
    required List<_AllowlistEntry> allowlist,
    required int maxLines,
    required List<String> roots,
  }) {
    final byPath = <String, _AllowlistEntry>{
      for (final entry in allowlist) entry.path: entry,
    };
    final issues = <FileLengthIssue>[];

    // Allowlist problems first, so a pruned/rot entry is never masked by a
    // file that merely passes.
    for (final entry in allowlist) {
      final file = File(p.join(root, entry.path));
      if (!file.existsSync()) {
        issues.add(
          FileLengthIssue(
            path: entry.path,
            kind: FileLengthKind.allowlistStale,
            lines: 0,
            limit: maxLines,
            baseline: entry.lines,
          ),
        );
        continue;
      }
      final lines = _countLines(file);
      if (lines <= maxLines) {
        issues.add(
          FileLengthIssue(
            path: entry.path,
            kind: FileLengthKind.allowlistShrunk,
            lines: lines,
            limit: maxLines,
            baseline: entry.lines,
          ),
        );
      } else if (lines > entry.lines) {
        issues.add(
          FileLengthIssue(
            path: entry.path,
            kind: FileLengthKind.allowlistOverBaseline,
            lines: lines,
            limit: maxLines,
            baseline: entry.lines,
          ),
        );
      }
    }

    for (final file in scanned) {
      if (file.lines <= maxLines) continue;
      final entry = byPath[file.path];
      if (entry != null && file.lines <= entry.lines) {
        continue; // within allowance
      }
      issues.add(
        FileLengthIssue(
          path: file.path,
          kind: FileLengthKind.exceeded,
          lines: file.lines,
          limit: maxLines,
        ),
      );
    }

    issues.sort((a, b) => a.path.compareTo(b.path));
    return FileLengthReport(
      maxLines: maxLines,
      roots: List<String>.of(roots)..sort(),
      scanned: scanned.map((f) => f.path).toList()..sort(),
      excluded: excluded,
      issues: issues,
    );
  }

  ({List<_ScannedFile> scanned, List<String> excluded, String? error}) _scan(
    List<String> rootTokens,
    List<String> excludePatterns,
  ) {
    final found = <_ScannedFile>[];
    final excluded = <String>[];
    for (final token in rootTokens) {
      final expanded = _expandRoot(token);
      if (expanded == null) {
        return (
          scanned: found,
          excluded: excluded,
          error: 'root "$token" does not exist',
        );
      }
      for (final dir in expanded) {
        _collectDartFiles(
          _resolveRootPath(dir),
          excludePatterns,
          found,
          excluded,
        );
      }
    }
    // Overlapping roots can scan a shared file twice; report each path once.
    final seenScanned = <String>{};
    final scanned = <_ScannedFile>[
      for (final f in found)
        if (seenScanned.add(f.path)) f,
    ];
    final uniqueExcluded = <String>{...excluded}.toList();
    return (scanned: scanned, excluded: uniqueExcluded, error: null);
  }

  /// The real path of a scan root: a symlinked root is resolved to its target
  /// so `--roots linklib` (link → `lib`) scans the target instead of exiting 2,
  /// while `_collectDartFiles` still refuses to follow symlinks during the walk.
  String _resolveRootPath(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.link) {
      return path;
    }
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return path;
    }
  }

  void _collectDartFiles(
    String path,
    List<String> excludePatterns,
    List<_ScannedFile> found,
    List<String> excluded,
  ) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.file) {
      if (p.extension(path) == '.dart') {
        final rel = _relative(path);
        if (_matchesAny(excludePatterns, rel)) {
          excluded.add(rel);
        } else {
          found.add(_ScannedFile(rel, _countLines(File(path))));
        }
      }
      return;
    }
    if (type != FileSystemEntityType.directory) return;
    final children = Directory(path).listSync(followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final child in children) {
      if (child is Directory) {
        _collectDartFiles(child.path, excludePatterns, found, excluded);
      } else if (child is File && p.extension(child.path) == '.dart') {
        final rel = _relative(child.path);
        if (_matchesAny(excludePatterns, rel)) {
          excluded.add(rel);
        } else {
          found.add(_ScannedFile(rel, _countLines(child)));
        }
      }
    }
  }

  List<String>? _expandRoot(String token) {
    if (!token.contains('*') && !token.contains('?')) {
      final path = p.join(root, token);
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.directory ||
          type == FileSystemEntityType.file) {
        return [path];
      }
      return null;
    }
    return _expandGlobDirs(token.split('/'), 0, root);
  }

  List<String> _expandGlobDirs(
    List<String> segments,
    int index,
    String current,
  ) {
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
          results.addAll(_expandGlobDirs(segments, index + 1, child.path));
        }
      }
      return results;
    }
    if (segment != '*' && segment != '**') {
      final next = p.join(current, segment);
      if (FileSystemEntity.typeSync(next) != FileSystemEntityType.directory) {
        return const <String>[];
      }
      return _expandGlobDirs(segments, index + 1, next);
    }
    final results = <String>[];
    if (segment == '**') {
      // `**` also matches zero segments.
      results.addAll(_expandGlobDirs(segments, index + 1, current));
    }
    final children = Directory(current).listSync()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final child in children) {
      if (child is Directory) {
        results.addAll(_expandGlobDirs(segments, index + 1, child.path));
      }
    }
    return results;
  }

  bool _matchesAny(List<String> patterns, String path) =>
      patterns.any((pattern) => matchesGlob(pattern, path));

  int _countLines(File file) {
    // POSIX wc -l: the number of newline characters.
    final chunks = file.readAsBytesSync();
    var count = 0;
    for (final byte in chunks) {
      if (byte == 0x0A) count++;
    }
    return count;
  }

  String _relative(String path) =>
      p.relative(path, from: root).replaceAll(p.separator, '/');

  List<String> _splitRoots(String csv) => csv
      .split(',')
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList();

  ({List<_AllowlistEntry> entries, String? error}) _readAllowlist(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      return (entries: <_AllowlistEntry>[], error: 'missing');
    }
    final entries = <_AllowlistEntry>[];
    final seen = <String>{};
    final none = <_AllowlistEntry>[];
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length != 2) {
        return (entries: none, error: 'malformed');
      }
      final count = int.tryParse(parts[1]);
      if (count == null) {
        return (entries: none, error: 'malformed');
      }
      final bad = !seen.add(parts[0])
          ? 'contains duplicate entry "${parts[0]}"'
          : count < 1
          ? 'has non-positive baseline for "${parts[0]}"'
          : !insideResolved(root, p.join(root, parts[0]))
          ? 'escapes repository root: "${parts[0]}"'
          : null;
      if (bad != null) return (entries: none, error: bad);
      entries.add(_AllowlistEntry(parts[0], count));
    }
    return (entries: entries, error: null);
  }

  String _renderText(FileLengthReport report) {
    final buffer = StringBuffer();
    buffer.writeln(
      'file-length-check: max-lines=${report.maxLines} '
      'roots=${report.roots.join(',')} '
      'scanned=${report.scanned.length} excluded=${report.excluded.length}',
    );
    if (report.ok) {
      buffer.writeln(
        'OK: all ${report.scanned.length} file(s) within '
        '${report.maxLines} lines',
      );
      return buffer.toString();
    }
    for (final issue in report.issues) {
      buffer.writeln('$issue');
    }
    buffer.writeln('file-length-check: ${report.issues.length} issue(s)');
    return buffer.toString();
  }

  String _renderJson(FileLengthReport report) {
    final issues = <Map<String, Object?>>[
      for (final issue in report.issues)
        {
          'kind': _kindName(issue.kind),
          'path': issue.path,
          'lines': issue.lines,
          'limit': issue.limit,
          if (issue.baseline != null) 'baseline': issue.baseline,
        },
    ];
    final payload = <String, Object?>{
      'ok': report.ok,
      'maxLines': report.maxLines,
      'roots': report.roots,
      'scanned': report.scanned.length,
      'excluded': report.excluded.length,
      'issues': issues,
    };
    final encoder = JsonEncoder.withIndent('  ');
    return '${encoder.convert(payload)}\n';
  }

  static String _kindName(FileLengthKind kind) => switch (kind) {
    FileLengthKind.exceeded => 'exceeded',
    FileLengthKind.allowlistStale => 'allowlist-stale',
    FileLengthKind.allowlistShrunk => 'allowlist-shrunk',
    FileLengthKind.allowlistOverBaseline => 'allowlist-over-baseline',
  };

  String _usage(ArgParser parser) =>
      '''
Usage: zci file-length-check [options]

Enforce a physical line-count ceiling on hand-written .dart files.

  --max-lines <int>     Ceiling (default $kDefaultMaxLines). Exit 2 when < 1
                        or not an integer (fail closed).
  --roots <csv>         Comma-separated roots or globs, relative to the
                        repository root (default "$kDefaultRoots").
                        A literal root that does not exist exits 2.
  --exclude <glob>      Extra glob patterns to skip (repeatable). The
                        generated-output excludes are always active and cannot
                        be removed.
  --allowlist <path>    Ratchet allowlist: one "<path> <baseline-lines>" per
                        line (comments with #). An entry that is stale, that
                        is now <= --max-lines, or whose file grew past the
                        baseline exits 1 — allowlists only shrink, never rot.
  --format <text|json>  Output (default text). Deterministic and sorted; no
                        timestamps or absolute paths.

Counting: POSIX wc -l strict — the count is the number of newline characters,
so a file without a trailing newline counts one line fewer than it has
visual lines.

Exit codes: 0 pass, 1 violation or allowlist problem, 2 config error or zero
non-excluded files matched (fail closed).

${parser.usage}''';
}
