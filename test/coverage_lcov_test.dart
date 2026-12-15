import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

const String sampleLcov = '''
TN:
SF:/work/pkg/lib/src/a.dart
DA:1,1
DA:2,0
DA:3,4
LF:3
LH:2
end_of_record
SF:/work/pkg/lib/b.dart
DA:1,0
LF:1
LH:0
end_of_record
SF:/Users/someone/.pub-cache/hosted/pub.dev/yaml-3.1.4/lib/src/parser.dart
DA:10,1
DA:11,0
LF:2
LH:1
end_of_record
SF:/work/pkg/test/a_test.dart
DA:1,1
LF:1
LH:1
end_of_record
''';

void main() {
  group('parse', () {
    test('reads DA entries and recomputes LF/LH from them', () {
      final report = LcovReport.parse(sampleLcov);
      expect(report.records, hasLength(4));
      final first = report.records.first;
      expect(first.path, '/work/pkg/lib/src/a.dart');
      expect(first.found, 3);
      expect(first.hit, 2);
      expect(first.uncovered, 1);
      expect(first.uncoveredLines, <int>[2]);
    });

    test('ignores the other line types format_coverage writes', () {
      // FN/FNDA/BRDA describe functions and branches; the gate measures lines.
      // Ignoring them is a decision, so a report that carries them still parses.
      final report = LcovReport.parse('''
TN:
SF:/work/pkg/lib/a.dart
FN:1,main
FNDA:0,main
DA:1,0
BRDA:1,0,0,0
LF:1
LH:0
end_of_record
''');
      expect(report.records.single.found, 1);
      expect(report.records.single.uncoveredLines, <int>[1]);
    });

    test('a record with no executable lines is kept, not invented', () {
      // A declaration-only file (`library;`) records LF:0. It must not read as
      // "100% covered by accident" — it reads as nothing to cover.
      final report = LcovReport.parse('''
SF:/work/pkg/lib/declarations.dart
LF:0
LH:0
end_of_record
''');
      expect(report.records.single.found, 0);
      expect(report.records.single.lines, isEmpty);
    });

    test('an empty report parses and holds no records', () {
      expect(LcovReport.parse('').records, isEmpty);
    });

    test('a DA entry outside any record is a malformed report', () {
      expect(
        () => LcovReport.parse('DA:1,1\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('a record that is never closed is a malformed report', () {
      // Fail closed: a truncated report must not read as "only the lines I saw".
      expect(
        () => LcovReport.parse('SF:/work/pkg/lib/a.dart\nDA:1,1\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('a negative line number or hit count is a malformed report', () {
      for (final entry in <String>['DA:-1,0', 'DA:1,-1']) {
        expect(
          () => LcovReport.parse('SF:/a.dart\n$entry\nend_of_record\n'),
          throwsA(isA<LcovFormatException>()),
          reason: entry,
        );
      }
    });

    test('an error names the real line of the report', () {
      expect(
        () => LcovReport.parse('SF:/a.dart\nDA:1,1\nDA:oops\nend_of_record\n'),
        throwsA(
          isA<LcovFormatException>().having(
            (error) => error.toString(),
            'message',
            contains('line 3'),
          ),
        ),
      );
    });

    test('a DA entry that is not "<line>,<hits>" is a malformed report', () {
      expect(
        () => LcovReport.parse('SF:/a.dart\nDA:oops\nend_of_record\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('a negative DA entry is a malformed report', () {
      // Coverage counts cannot be negative: a report saying so is corrupt, and
      // a corrupt report must not be summed into a percentage. Both halves of
      // the check are pinned: a negative line number AND negative hits.
      for (final da in ['DA:-1,1', 'DA:1,-1']) {
        expect(
          () => LcovReport.parse('SF:/a.dart\n$da\nend_of_record\n'),
          throwsA(isA<LcovFormatException>()),
          reason: da,
        );
      }
    });

    test('an SF: opened twice before end_of_record is a malformed report', () {
      expect(
        () => LcovReport.parse('SF:/a.dart\nSF:/b.dart\nend_of_record\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('an empty SF: path is a malformed report', () {
      expect(
        () => LcovReport.parse('SF:\nend_of_record\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('end_of_record without an SF: is a malformed report', () {
      expect(
        () => LcovReport.parse('end_of_record\n'),
        throwsA(isA<LcovFormatException>()),
      );
    });

    test('the exception names the report as malformed', () {
      // The message is what a CI log shows; it must say what was rejected.
      expect(
        LcovFormatException('line 3 has an empty SF: path').toString(),
        'malformed lcov report: line 3 has an empty SF: path',
      );
    });
  });

  group('under', () {
    test('keeps only the package\'s own tree, not pub-cache or tests', () {
      // The lcov carries every transitive dependency and the suite itself; the
      // measurement is the package's lib/.
      final records = LcovReport.parse(sampleLcov).under('/work/pkg/lib');
      expect(records.map((record) => record.path), <String>[
        '/work/pkg/lib/src/a.dart',
        '/work/pkg/lib/b.dart',
      ]);
    });

    test('a root already ending in / is not double-slashed', () {
      final records = LcovReport.parse(sampleLcov).under('/work/pkg/lib/');
      expect(records.map((record) => record.path), <String>[
        '/work/pkg/lib/src/a.dart',
        '/work/pkg/lib/b.dart',
      ]);
    });

    test('a sibling whose name only shares a prefix is not inside', () {
      // `/work/pkg/lib_extra` must not count as `/work/pkg/lib`.
      final report = LcovReport.parse('''
SF:/work/pkg/lib_extra/a.dart
DA:1,0
end_of_record
''');
      expect(report.under('/work/pkg/lib'), isEmpty);
    });
  });

  group('FileCoverage', () {
    test('names the uncovered lines and the percentage', () {
      final record = LcovReport.parse(sampleLcov).records.first;
      final coverage = FileCoverage(path: 'lib/src/a.dart', record: record);
      expect(coverage.lines, 3);
      expect(coverage.covered, 2);
      expect(coverage.uncoveredLines, <int>[2]);
      expect(coverage.percent, closeTo(66.67, 0.01));
    });

    test('a file with no executable lines is not a division by zero', () {
      final coverage = FileCoverage(
        path: 'lib/declarations.dart',
        record: LcovRecord(
          path: '/work/pkg/lib/declarations.dart',
          lines: const [],
        ),
      );
      expect(coverage.percent, 100);
      expect(coverage.uncoveredLines, isEmpty);
    });

    test(
      'dropping a line rewrites the record, and the rewrite is idempotent',
      () {
        final record = LcovReport.parse(sampleLcov).records.first;
        final exempted = record.withoutLine(3);
        expect(exempted.found, 2);
        expect(exempted.hit, 1);
        expect(exempted.uncoveredLines, <int>[2]);
        expect(
          exempted.withoutLine(3).found,
          2,
          reason: 'a line already dropped is not dropped twice',
        );
      },
    );
  });
}
