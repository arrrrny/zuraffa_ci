part of 'command.dart';

/// A `package:test` compact/expanded progress line.
final RegExp _testProgressLine = RegExp(
  r'^\s*\d+:\d+ \+(\d+)(?: -(\d+))?(?: ~(\d+))?: (.*)$',
);

/// The counters of one runner progress line, or null for other output.
///
/// Tolerant by contract: anything that does not match the reporter's shape is
/// ignored, never fatal.
({int passed, int failed, int skipped, String? file})? _parseTestLine(
  String line,
) {
  final match = _testProgressLine.firstMatch(line);
  if (match == null) return null;
  final tail = match.group(4) ?? '';
  return (
    passed: int.parse(match.group(1)!),
    failed: int.tryParse(match.group(2) ?? '') ?? 0,
    skipped: int.tryParse(match.group(3) ?? '') ?? 0,
    file: RegExp(r'[^\s:]+_test\.dart').firstMatch(tail)?.group(0),
  );
}

/// Normalizes repeatable and comma-separated tag lists; rejects blank entries.
List<String> _parseTags(List<String> raw, String flag) {
  final tags = <String>[];
  for (final entry in raw) {
    for (final piece in entry.split(',')) {
      final tag = piece.trim();
      if (tag.isEmpty) {
        throw FormatException('$flag contains a blank tag entry');
      }
      tags.add(tag);
    }
  }
  return tags;
}
