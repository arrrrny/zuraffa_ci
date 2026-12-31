// Copyright 2026, Zuraffa.
// License: BSD-3-Clause
// See LICENSE for the full text of the license

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/format.dart';

void main() {
  group('formatSeconds', () {
    test('formats sub-minute values with one decimal', () {
      expect(formatSeconds(9.5), '9.5s');
      expect(formatSeconds(0.4), '0.4s');
    });

    test('formats minutes zero-padded', () {
      expect(formatSeconds(65), '1m05s');
      expect(formatSeconds(600), '10m00s');
    });

    test('the 59.95s boundary rounds up to the minute form', () {
      expect(formatSeconds(59.9), '59.9s');
      expect(formatSeconds(59.95), '1m00s');
      expect(formatSeconds(59.96), '1m00s');
      expect(formatSeconds(119.6), '2m00s');
    });
  });
}
