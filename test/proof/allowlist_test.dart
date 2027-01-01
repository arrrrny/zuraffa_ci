import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A repository root with an allowlist carrying [entries]; `null` writes no
/// file at all, so the absent case is exercised too.
Directory rootWith(Object? entries) {
  final root = Directory.systemTemp.createTempSync('allowlist_mirror_');
  addTearDown(() => root.deleteSync(recursive: true));
  if (entries == null) return root;
  final file = File(p.join(root.path, ProofAllowlist.allowlistPath))
    ..parent.createSync(recursive: true);
  file.writeAsStringSync(
    entries is String ? entries : jsonEncode({'entries': entries}),
  );
  return root;
}

/// The reference instant every expiry is judged against.
final DateTime _now = DateTime(2027, 1, 1, 9, 30);

/// One well-formed entry expiring on [expires].
Map<String, Object?> entry(String expires) => <String, Object?>{
  'reason': 'legacy debt',
  'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
  'expires': expires,
};

void main() {
  group('ProofAllowlist shape', () {
    test('the allowlist path and required fields are pinned constants', () {
      expect(ProofAllowlist.allowlistPath, '.zfa/proof_allowlist.json');
      expect(ProofAllowlist.requiredFields, <String>[
        'reason',
        'issue',
        'expires',
      ]);
    });

    test('an absent allowlist is valid, vacuously, with no error', () {
      final result = ProofAllowlist.read(rootWith(null).path);

      expect(result.valid, isTrue);
      expect(result.error, isNull);
    });

    test('a JSON array at the top level is rejected as not an object', () {
      final result = ProofAllowlist.read(rootWith('[1, 2]').path);

      expect(result.valid, isFalse);
      expect(result.error, 'must be a JSON object with an "entries" map');
    });

    test('an object without an entries map is rejected', () {
      final result = ProofAllowlist.read(rootWith('{"allow": {}}').path);

      expect(result.valid, isFalse);
      expect(result.error, 'must be a JSON object with an "entries" map');
    });

    test('an entries node that is a list is rejected', () {
      final result = ProofAllowlist.read(rootWith('{"entries": []}').path);

      expect(result.valid, isFalse);
      expect(result.error, 'must be a JSON object with an "entries" map');
    });

    test('an empty entries map is valid: nothing to exempt', () {
      final result = ProofAllowlist.read(rootWith(<String, Object?>{}).path);

      expect(result.valid, isTrue);
    });
  });

  group('ProofAllowlist entries', () {
    test('a scalar entry is rejected, naming the path', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': 'just a string'}).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is not an object');
    });

    test('a list entry is rejected, naming the path', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <Object?>['reason'],
        }).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is not an object');
    });

    test('every missing field is named, in declaration order', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': <String, Object?>{}}).path,
      );

      expect(result.valid, isFalse);
      expect(
        result.error,
        'entry "lib/a.dart" is missing reason, issue, expires',
      );
    });

    test('a blank reason counts as missing', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <String, Object?>{
            'reason': '   ',
            'issue': 'https://example.invalid/1',
            'expires': '2030-01-01',
          },
        }).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is missing reason');
    });

    test('an empty-string issue counts as missing', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <String, Object?>{
            'reason': 'x',
            'issue': '',
            'expires': '2030-01-01',
          },
        }).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is missing issue');
    });

    test('a non-string reason counts as missing', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <String, Object?>{
            'reason': 42,
            'issue': 'https://example.invalid/1',
            'expires': '2030-01-01',
          },
        }).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is missing reason');
    });

    test('a null reason counts as missing', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <String, Object?>{
            'reason': null,
            'issue': 'https://example.invalid/1',
            'expires': '2030-01-01',
          },
        }).path,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is missing reason');
    });

    test('every problem is reported, joined with a semicolon', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': 'scalar',
          'lib/b.dart': <String, Object?>{},
          'lib/c.dart': entry('2020-01-01'),
        }).path,
        now: _now,
      );

      expect(result.valid, isFalse);
      expect(
        result.error,
        <String>[
          'entry "lib/a.dart" is not an object',
          'entry "lib/b.dart" is missing reason, issue, expires',
          'entry "lib/c.dart" expired on "2020-01-01"',
        ].join('; '),
      );
    });
  });

  group('ProofAllowlist expires', () {
    test('a future date is valid', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': entry('2030-06-15')}).path,
        now: _now,
      );

      expect(result.valid, isTrue, reason: result.error ?? '');
    });

    test('an expiry is valid through the last minute of its own day', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': entry('2027-01-01')}).path,
        now: DateTime(2027, 1, 1, 23, 59, 59),
      );

      expect(result.valid, isTrue, reason: result.error ?? '');
    });

    test('an expiry the day after the reference date is expired', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': entry('2026-12-31')}).path,
        now: DateTime(2027, 1, 1, 0, 0, 1),
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" expired on "2026-12-31"');
    });

    test('a surrounding-whitespace expiry is trimmed before it is parsed', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': entry('  2030-06-15  ')}).path,
        now: _now,
      );

      expect(result.valid, isTrue, reason: result.error ?? '');
    });

    test('a wrong-shape date is invalid, naming the expected shape', () {
      for (final bad in <String>[
        '2030/06/15',
        '20300615',
        '2030-6-15',
        '2030-06-15T00:00:00Z',
        '15-06-2030',
      ]) {
        final result = ProofAllowlist.read(
          rootWith(<String, Object?>{'lib/a.dart': entry(bad)}).path,
          now: _now,
        );

        expect(result.valid, isFalse, reason: '"$bad" should be rejected');
        expect(
          result.error,
          'entry "lib/a.dart" has an invalid expires date "$bad" '
          '(expected YYYY-MM-DD)',
        );
      }
    });

    test('an impossible calendar date is invalid', () {
      for (final bad in <String>['2030-02-30', '2030-04-31', '2030-13-01']) {
        final result = ProofAllowlist.read(
          rootWith(<String, Object?>{'lib/a.dart': entry(bad)}).path,
          now: _now,
        );

        expect(result.valid, isFalse, reason: '"$bad" should be rejected');
        expect(result.error, startsWith('entry "lib/a.dart" has an invalid'));
      }
    });

    test('a leap-day expiry is valid only on a leap year', () {
      final leap = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/a.dart': entry('2028-02-29')}).path,
        now: _now,
      );
      final nonLeap = ProofAllowlist.read(
        rootWith(<String, Object?>{'lib/b.dart': entry('2030-02-29')}).path,
        now: _now,
      );

      expect(leap.valid, isTrue, reason: leap.error ?? '');
      expect(nonLeap.valid, isFalse);
      expect(
        nonLeap.error,
        'entry "lib/b.dart" has an invalid expires date "2030-02-29" '
        '(expected YYYY-MM-DD)',
      );
    });

    test('a non-string expires is a missing field, not an invalid date', () {
      final result = ProofAllowlist.read(
        rootWith(<String, Object?>{
          'lib/a.dart': <String, Object?>{
            'reason': 'x',
            'issue': 'https://example.invalid/1',
            'expires': 20300615,
          },
        }).path,
        now: _now,
      );

      expect(result.valid, isFalse);
      expect(result.error, 'entry "lib/a.dart" is missing expires');
    });
  });

  test('a malformed JSON allowlist is rejected with the parser message', () {
    final result = ProofAllowlist.read(rootWith('{ not json').path);

    expect(result.valid, isFalse);
    expect(result.error, startsWith('is not valid JSON: '));
  });
}
