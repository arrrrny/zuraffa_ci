/// The lcov report, parsed into the thing the gate actually measures: the
/// executable lines of each source and how many of them ran.
///
/// `format_coverage` writes more than line data (`FN`, `FNDA`, `BRDA`, `TN`);
/// line coverage is what the gate holds to a floor, so the rest is dropped on
/// purpose rather than carried around and half-understood. `LF`/`LH` are
/// recomputed from the `DA` entries instead of trusted, because an exemption
/// drops `DA` entries and the two must not be able to disagree.
library;

/// One executable line of one source.
class LcovLine {
  const LcovLine(this.number, this.hits);

  final int number;
  final int hits;

  bool get covered => hits > 0;
}

/// One `SF:` … `end_of_record` block.
class LcovRecord {
  LcovRecord({required this.path, required List<LcovLine> lines})
    : lines = List<LcovLine>.unmodifiable(
        <LcovLine>[...lines]..sort((a, b) => a.number.compareTo(b.number)),
      );

  final String path;
  final List<LcovLine> lines;

  /// Executable lines found — `LF`, recomputed.
  int get found => lines.length;

  /// Executable lines hit — `LH`, recomputed.
  int get hit => lines.where((line) => line.covered).length;

  int get uncovered => found - hit;

  /// The line numbers that never ran, in source order.
  List<int> get uncoveredLines => <int>[
    for (final line in lines)
      if (!line.covered) line.number,
  ];

  /// The same record with [exempt]'s lines dropped.
  LcovRecord withoutLine(int number) => LcovRecord(
    path: path,
    lines: <LcovLine>[
      for (final line in lines)
        if (line.number != number) line,
    ],
  );
}

/// A report that cannot be trusted. Fail closed: a malformed report is never a
/// green.
class LcovFormatException implements Exception {
  LcovFormatException(this.message);

  final String message;

  @override
  String toString() => 'malformed lcov report: $message';
}

/// A whole lcov file.
class LcovReport {
  LcovReport(this.records);

  final List<LcovRecord> records;

  static LcovReport parse(String text) {
    final records = <LcovRecord>[];
    String? path;
    var lines = <LcovLine>[];
    var lineNumber = 0;

    for (final raw in text.split('\n')) {
      lineNumber += 1;
      final line = raw.trim();
      if (line.isEmpty) continue;

      if (line.startsWith('SF:')) {
        if (path != null) {
          throw LcovFormatException(
            'line $lineNumber opens SF:$path again before end_of_record',
          );
        }
        path = line.substring(3).trim();
        if (path.isEmpty) {
          throw LcovFormatException('line $lineNumber has an empty SF: path');
        }
        lines = <LcovLine>[];
        continue;
      }

      if (line.startsWith('DA:')) {
        if (path == null) {
          throw LcovFormatException(
            'line $lineNumber carries a DA: entry outside any SF: record',
          );
        }
        lines.add(_parseDa(line, path, lineNumber));
        continue;
      }

      if (line == 'end_of_record') {
        if (path == null) {
          throw LcovFormatException(
            'line $lineNumber closes a record that was never opened',
          );
        }
        records.add(LcovRecord(path: path, lines: lines));
        path = null;
        lines = <LcovLine>[];
        continue;
      }
      // FN/FNDA/LF/LH/BRDA/TN/version: line coverage does not need them.
    }

    if (path != null) {
      throw LcovFormatException(
        'the record for $path is not closed by '
        'end_of_record',
      );
    }
    return LcovReport(records);
  }

  static LcovLine _parseDa(String line, String path, int lineNumber) {
    final parts = line.substring(3).split(',');
    final number = int.tryParse(parts.first.trim());
    final hits = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;
    if (number == null || hits == null) {
      throw LcovFormatException(
        'line $lineNumber: a DA: entry for $path is not "DA:<line>,<hits>"',
      );
    }
    if (number < 0 || hits < 0) {
      throw LcovFormatException(
        'line $lineNumber: a DA: entry for $path has a negative number',
      );
    }
    return LcovLine(number, hits);
  }

  /// The records whose path sits under [root], i.e. the package's own sources —
  /// the lcov also carries every pub-cache dependency and the test files.
  List<LcovRecord> under(String root) {
    final normalizedRoot = root.replaceAll(r'\', '/');
    final prefix = normalizedRoot.endsWith('/')
        ? normalizedRoot
        : '$normalizedRoot/';
    return <LcovRecord>[
      for (final record in records)
        if (record.path.replaceAll(r'\', '/').startsWith(prefix)) record,
    ];
  }

  /// Combines multiple [reports] by path, summing hit counts for each line.
  ///
  /// Records are returned sorted by path and lines sorted by line number, so
  /// chunked coverage collection produces the same deterministic report order
  /// regardless of batch boundaries.
  static LcovReport merge(Iterable<LcovReport> reports) {
    final byPath = <String, Map<int, int>>{};
    for (final report in reports) {
      for (final record in report.records) {
        final lines = byPath.putIfAbsent(record.path, () => <int, int>{});
        for (final line in record.lines) {
          lines[line.number] = (lines[line.number] ?? 0) + line.hits;
        }
      }
    }
    final paths = byPath.keys.toList()..sort();
    return LcovReport(<LcovRecord>[
      for (final path in paths)
        LcovRecord(
          path: path,
          lines: <LcovLine>[
            for (final entry in byPath[path]!.entries)
              LcovLine(entry.key, entry.value),
          ],
        ),
    ]);
  }

  /// Serializes this report as deterministic lcov (`SF:`, sorted `DA:`, `LF:`,
  /// `LH:`, `end_of_record`).
  String toLcov() {
    final sorted = <LcovRecord>[...records]
      ..sort((a, b) => a.path.compareTo(b.path));
    final buffer = StringBuffer();
    for (final record in sorted) {
      buffer.writeln('SF:${record.path}');
      for (final line in record.lines) {
        buffer.writeln('DA:${line.number},${line.hits}');
      }
      buffer.writeln('LF:${record.found}');
      buffer.writeln('LH:${record.hit}');
      buffer.writeln('end_of_record');
    }
    return buffer.toString();
  }
}

/// One measured file, as the report and the JSON name it.
class FileCoverage {
  FileCoverage({required this.path, required this.record});

  /// The path relative to the package root (`lib/src/a.dart`).
  final String path;
  final LcovRecord record;

  int get lines => record.found;
  int get covered => record.hit;
  int get uncovered => record.uncovered;
  List<int> get uncoveredLines => record.uncoveredLines;

  double get percent => lines == 0 ? 100 : (covered / lines) * 100;
}
