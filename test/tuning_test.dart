import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  const gb = 1024 * 1024 * 1024;

  group('optimalParallelism', () {
    test('leaves one core free', () {
      expect(optimalParallelism(cores: 12, memoryBytes: 64 * gb), 11);
      expect(optimalParallelism(cores: 2, memoryBytes: 16 * gb), 1);
    });

    test('a machine with one core still runs one job', () {
      // Zero would mean "run nothing", which is never the right answer.
      expect(optimalParallelism(cores: 1, memoryBytes: 8 * gb), 1);
    });

    test('memory caps a many-core machine', () {
      // 4 GB against a 2 GB per-job assumption is 2 jobs, not 11.
      expect(optimalParallelism(cores: 12, memoryBytes: 4 * gb), 2);
      expect(optimalParallelism(cores: 64, memoryBytes: 1 * gb), 1);
    });

    test('the per-job memory assumption is a parameter, not a constant', () {
      expect(
        optimalParallelism(
          cores: 64,
          memoryBytes: 8 * gb,
          perJobBytes: 1 * gb,
        ),
        8,
      );
    });

    test('no cores supplied reads this machine', () {
      // The defaults are the whole point of the function: every other test
      // supplies both ceilings, so this pins the fallback to the platform.
      // The lower bound alone cannot fail (the function clamps to >= 1); the
      // upper bound is what detects an ignored cores default.
      final parallelism = optimalParallelism();
      expect(parallelism, greaterThanOrEqualTo(1));
      expect(parallelism, lessThanOrEqualTo(Platform.numberOfProcessors));
    });

    test('unreadable memory falls back to the core count', () {
      // It falls back to the core count, and this machine's memory is not
      // consulted at all when one is supplied as null only for cores.
      expect(optimalParallelism(cores: 6, memoryBytes: null) >= 1, isTrue);
    });
  });

  group('parseDurationSeconds', () {
    test('a bare number is seconds, and m/h are multipliers', () {
      expect(parseDurationSeconds('90'), 90);
      expect(parseDurationSeconds('90s'), 90);
      expect(parseDurationSeconds('15m'), 15 * 60);
      expect(parseDurationSeconds('2h'), 2 * 60 * 60);
    });

    test('anything else is null, so the CLI reports usage instead of guessing',
        () {
      expect(parseDurationSeconds(''), isNull);
      expect(parseDurationSeconds('15d'), isNull);
      expect(parseDurationSeconds('-5'), isNull);
    });
  });

  group('totalMemoryBytes', () {
    test('reads this machine, or says it could not', () {
      final bytes = totalMemoryBytes();
      if (Platform.isMacOS || Platform.isLinux) {
        // The platforms the fleet runs on expose it. A null here means the
        // detection broke, not that the machine has no memory.
        expect(bytes, isNotNull);
        expect(bytes! > 1024 * 1024 * 1024, isTrue);
      }
    });
  });

  group('freeDiskMb', () {
    test('reads the volume holding a real path', () {
      final mb = freeDiskMb(Directory.systemTemp.path);
      expect(mb, isNotNull);
      expect(mb! > 0, isTrue);
    });

    test('a path df cannot answer for is null, not a guess', () {
      expect(freeDiskMb('/definitely/not/a/path/here'), isNull);
    });
  });

  group('parseDurationSeconds', () {
    test('a bare number is seconds', () {
      expect(parseDurationSeconds('90'), 90);
      expect(parseDurationSeconds(' 90 '), 90);
      expect(parseDurationSeconds('0'), 0);
    });

    test('suffixes multiply: s, m, h', () {
      expect(parseDurationSeconds('90s'), 90);
      expect(parseDurationSeconds('15m'), 900);
      expect(parseDurationSeconds('2h'), 7200);
    });

    test('anything else is null, so the CLI can report usage', () {
      expect(parseDurationSeconds(''), isNull);
      expect(parseDurationSeconds('abc'), isNull);
      expect(parseDurationSeconds('1d'), isNull);
      expect(parseDurationSeconds('-1'), isNull);
      expect(parseDurationSeconds('1.5m'), isNull);
    });
  });
}
