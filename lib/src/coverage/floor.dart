part of 'command.dart';

/// A floor table read from `coverage-floor.txt`.
///
/// The format is one entry per line; comments take a whole line:
///
///     # calibrated on the Linux CI runner
///     # a one-number file is the calibrated default for every host
///     61.0
///     # a per-OS override
///     linux 61.0
///     darwin 55.2
///
/// A host grades against its own entry; with none it is warned and graded
/// against the calibrated entry instead - never silently against whatever it
/// happens to measure.
class _CoverageFloor {
  _CoverageFloor({required this.entries, this.defaultFloor});

  final Map<String, double> entries;
  final double? defaultFloor;

  static _CoverageFloor parse(String contents) {
    final entries = <String, double>{};
    double? fallback;
    final lines = contents.split('\n');
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final fields = line.split(RegExp(r'\s+'));
      final where = 'line ${index + 1} ("$line")';
      if (fields.length > 2) {
        throw _FloorFormatException(
          '$where: write "<os> <percent>" or one percent',
        );
      }
      final value = double.tryParse(fields.last);
      // NaN is neither < 0 nor > 100, and it crashes the percentage
      // formatting later: refuse it (and any infinity) as a usage error here.
      if (value == null || !value.isFinite || value < 0 || value > 100) {
        throw _FloorFormatException(
          '$where: "${fields.last}" is not a percentage between 0 and 100',
        );
      }
      if (fields.length == 1) {
        if (fallback != null) {
          throw _FloorFormatException(
            '$where: the default floor is declared twice',
          );
        }
        fallback = value;
        continue;
      }
      final os = normalizeOsName(fields.first);
      if (entries.containsKey(os)) {
        throw _FloorFormatException(
          '$where: ${fields.first} is declared twice',
        );
      }
      entries[os] = value;
    }
    if (entries.isEmpty && fallback == null) {
      throw _FloorFormatException('no floor declared');
    }
    return _CoverageFloor(entries: entries, defaultFloor: fallback);
  }

  /// The floor [host] is graded against, and the warning saying so when the
  /// host has no entry of its own.
  _FloorChoice resolve(String host, String? calibratedOs) {
    final own = entries[host];
    if (own != null) return _FloorChoice(floor: own, source: host);
    for (final candidate in <String?>[calibratedOs, 'linux']) {
      final entry = candidate == null ? null : entries[candidate];
      if (entry != null) {
        return _FloorChoice(
          floor: entry,
          source: candidate,
          warning:
              'no entry for $host; grading against the calibrated '
              '$candidate floor $entry',
        );
      }
    }
    if (defaultFloor != null) {
      // A one-number file IS the calibrated floor for every host: only a
      // per-OS table (a host is expected to have an entry) or a known
      // off-platform target makes the missing entry worth a warning.
      final warn = entries.isNotEmpty || calibratedOs != null;
      return _FloorChoice(
        floor: defaultFloor!,
        warning: warn
            ? 'no entry for $host; grading against the calibrated default '
                  '$defaultFloor'
            : null,
      );
    }
    final highest = entries.entries.reduce(
      (a, b) => a.value >= b.value ? a : b,
    );
    return _FloorChoice(
      floor: highest.value,
      source: highest.key,
      warning:
          'no entry for $host and no calibrated default; grading against the '
          'highest declared floor ${highest.value} (${highest.key})',
    );
  }
}

/// A resolved floor and where it came from.
class _FloorChoice {
  _FloorChoice({required this.floor, this.source, this.warning});

  final double floor;
  final String? source;
  final String? warning;
}

/// A malformed floor table: the caller reports it as a usage error.
class _FloorFormatException implements Exception {
  _FloorFormatException(this.message);

  final String message;
}
