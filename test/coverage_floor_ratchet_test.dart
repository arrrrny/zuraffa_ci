/// The coverage floor is a ratchet, not a slogan.
///
/// `coverage-floor.txt` holds the floors CI holds this package's own `lib/` to
/// — `bash scripts/check_coverage.sh --floor-file coverage-floor.txt`, where
/// the gate itself is `zuraffa_ci`'s `zci coverage` (one published
/// implementation, a one-line adapter per repository). The file is either one
/// number (the calibrated default) or `<os> <number>` lines that override it
/// per OS, because a suite's reachable line count differs by platform. The
/// mutation backlog in this fleet already lives by the same rule, so it is
/// stated once here and enforced in every repository that carries a floor:
///
///   **a floor never goes down, and it only ever moves up toward 100.**
///
/// Raising a floor is a one-line commit: `coverage-floor.txt` and
/// [recordedFloors] move together. Lowering it fails this test. "The branch
/// would otherwise be red" is not a reason to lower a floor — if a change
/// really did remove coverage, the fix is the missing test.
///
/// Two more things are asserted, because a floor is worth exactly what its
/// wiring is worth:
///
///   * some workflow actually runs the gate against the committed floor — a
///     number nothing checks is a comment with a decimal point;
///   * the fleet record (`doc/coverage-fleet.md`, in `zuraffa_ci`) accounts for
///     every repository, including any that is not gated yet and why.
///
/// The gate's own behaviour is covered by `zuraffa_ci`'s suite; this test only
/// judges this repository's committed half of the contract.
library;

import 'dart:io';

import 'package:test/test.dart';

/// The highest floor this repository has ever committed, per entry.
///
/// A bare number is keyed `default`; an `<os> <number>` line is keyed by its
/// OS. Move an entry up in the same commit that raises `coverage-floor.txt`.
/// It never decreases — that is the whole ratchet.
const Map<String, double> recordedFloors = <String, double>{'default': 92.96};

/// The repositories the fleet record must account for.
///
/// A repository missing from the record is a repository nobody can answer "is
/// 100% enforced here?" about, which is the same as not being enforced.
const List<String> fleetRepos = <String>[
  'zuraffa_core',
  'zorphy',
  'zuraffa_codegen',
  'zuraffa',
  'zuraffa_flutter',
  'zuraffa_ci',
];

/// Parses floor lines into `os -> floor`, a bare number keyed `default`.
///
/// Mirrors the shape `zci coverage --floor-file` reads: comments and blank
/// lines are not entries, and an OS declared twice is ambiguous, not merged.
Map<String, double> parseFloors(List<String> lines) {
  final floors = <String, double>{};
  for (final (index, raw) in lines.indexed) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final fields = line.split(RegExp(r'\s+'));
    if (fields.length > 2) {
      throw FormatException('line ${index + 1}: "$line" is not a floor');
    }
    final floor = double.tryParse(fields.last);
    if (floor == null) {
      throw FormatException(
        'line ${index + 1}: "${fields.last}" is not a number',
      );
    }
    final key = fields.length == 1 ? 'default' : fields.first;
    if (floors.containsKey(key)) {
      throw FormatException('line ${index + 1}: $key is declared twice');
    }
    floors[key] = floor;
  }
  return floors;
}

/// The floors the gate is handed, as committed.
Map<String, double> committedFloors() {
  final file = File('coverage-floor.txt');
  expect(
    file.existsSync(),
    isTrue,
    reason:
        'coverage-floor.txt is the floor CI reads. Without it the gate either '
        'runs at its default (100%) or is not wired at all — neither is a '
        'committed floor.',
  );
  final floors = parseFloors(file.readAsLinesSync());
  expect(
    floors,
    isNotEmpty,
    reason:
        'coverage-floor.txt declares no floor: at least the calibrated '
        'default (one number) or one `<os> <number>` entry is required.',
  );
  return floors;
}

/// This repository's root: the nearest ancestor carrying `.github/workflows`.
///
/// `dart test` runs with the package as the working directory, which is the
/// repository root for a single-package repo and one level below it in a
/// monorepo. Walking up keeps this test's text identical everywhere.
Directory repositoryRoot() {
  var directory = Directory.current;
  for (var depth = 0; depth < 4; depth++) {
    if (Directory('${directory.path}/.github/workflows').existsSync()) {
      return directory;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  fail('no .github/workflows above ${Directory.current.path}');
}

/// Every workflow file's text, by path.
Map<String, String> workflows() {
  final directory = Directory('${repositoryRoot().path}/.github/workflows');
  final sources = <String, String>{};
  for (final entity in directory.listSync()) {
    if (entity is! File) continue;
    if (!entity.path.endsWith('.yml') && !entity.path.endsWith('.yaml')) {
      continue;
    }
    sources[entity.path] = entity.readAsStringSync();
  }
  return sources;
}

/// [source] with its YAML comment lines removed.
///
/// Judging code, not prose: the mutation gate in this fleet learned the same
/// lesson (#399) — a manifest named in a comment is not a sweep. A workflow
/// that merely MENTIONS the gate is not running it.
String withoutComments(String source) => source
    .split('\n')
    .where((line) => !line.trimLeft().startsWith('#'))
    .join('\n');

void main() {
  test('coverage-floor.txt parses: entries 0..100', () {
    final floors = committedFloors();
    for (final entry in floors.entries) {
      expect(
        entry.value,
        greaterThanOrEqualTo(0),
        reason: 'a negative floor is not a floor (${entry.key}).',
      );
      expect(
        entry.value,
        lessThanOrEqualTo(100),
        reason:
            '100 is the destination a floor moves toward, never past it: '
            '${entry.value} (${entry.key}) is not a line-coverage percentage.',
      );
    }
  });

  test('per-OS entries parse beside the calibrated default', () {
    expect(
      parseFloors(<String>[
        '# calibrated on the Linux CI runner',
        '',
        '61.0',
        'linux 61.0',
        'darwin 55.2',
      ]),
      <String, double>{'default': 61.0, 'linux': 61.0, 'darwin': 55.2},
    );
    expect(
      () => parseFloors(<String>['linux 61.0', 'linux 62.0']),
      throwsFormatException,
      reason: 'one OS, one floor: a duplicate is ambiguous, not a merge',
    );
    expect(() => parseFloors(<String>['linux high']), throwsFormatException);
  });

  test('the floor never goes down', () {
    final floors = committedFloors();
    for (final entry in recordedFloors.entries) {
      expect(
        floors,
        contains(entry.key),
        reason:
            'coverage-floor.txt lost the ${entry.key} entry. A floor that '
            'disappears is a floor that went down.',
      );
      expect(
        floors[entry.key],
        greaterThanOrEqualTo(entry.value),
        reason:
            'A floor never goes down. coverage-floor.txt reads '
            '${floors[entry.key]} for ${entry.key} but the highest floor '
            'recorded here is ${entry.value}: a lowered floor buys a green run '
            'by measuring less, which is the one thing this ratchet exists to '
            'stop. If a change really did remove coverage, the fix is the '
            'missing test — and raising a floor moves BOTH coverage-floor.txt '
            'and recordedFloors in the same commit.',
      );
    }
  });

  test('a floor nothing checks is a slogan: a workflow runs the gate', () {
    final wired = <String>[];
    for (final source in workflows().values) {
      final code = withoutComments(source);
      if (code.contains('scripts/check_coverage.sh') &&
          code.contains('coverage-floor.txt')) {
        wired.add(source);
      }
    }
    expect(
      wired,
      isNotEmpty,
      reason:
          'No workflow runs `scripts/check_coverage.sh --floor-file '
          'coverage-floor.txt` (or another invocation naming both). The shim '
          'is the adapter and the floor is the number, but a number no job '
          'passes to the gate enforces nothing: wire the step into the '
          'cheapest job that already resolves dependencies and runs the suite.',
    );
  });

  test('the fleet record accounts for every repository', () {
    final record = File('doc/coverage-fleet.md');
    if (!record.existsSync()) {
      // Only `zuraffa_ci` carries the fleet record; the other repositories
      // point at it. Presence is asserted where it lives.
      return;
    }
    final text = record.readAsStringSync();
    for (final repo in fleetRepos) {
      expect(
        text,
        contains(repo),
        reason:
            '$repo is missing from doc/coverage-fleet.md, so the record '
            'cannot answer "is 100% enforced everywhere?". Every repository is '
            'either gated with a measured percentage and a floor, or named as '
            'not gated yet with the reason.',
      );
    }
    expect(
      text,
      contains('zuraffa_flutter'),
      reason:
          'a repository that is not gated yet must be named, never skipped silently.',
    );
  });
}
