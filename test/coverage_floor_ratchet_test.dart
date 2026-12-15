/// The coverage floor is a ratchet, not a slogan.
///
/// `coverage-floor.txt` holds the one number CI holds this package's own `lib/`
/// to — `bash scripts/check_coverage.sh --min "$(cat coverage-floor.txt)"`,
/// where the gate itself is `zuraffa_ci`'s `zci coverage` (one published
/// implementation, a one-line adapter per repository). The mutation backlog in
/// this fleet already lives by the same rule, so it is stated once here and
/// enforced in every repository that carries a floor:
///
///   **a floor never goes down, and it only ever moves up toward 100.**
///
/// Raising the floor is a one-line commit: `coverage-floor.txt` and
/// [recordedFloor] move together. Lowering it fails this test. "The branch
/// would otherwise be red" is not a reason to lower a floor — if a change
/// really did remove coverage, the fix is the missing test.
///
/// Two more things are asserted, because a floor is worth exactly what its
/// wiring is worth:
///
///   * some workflow actually runs the gate against the committed floor — a
///     number nothing checks is a comment with a decimal point;
///   * the fleet record (`doc/coverage-fleet.md`, in `zuraffa_ci`) accounts for
///     every repository, including the one that is exempt and why.
///
/// The gate's own behaviour is covered by `zuraffa_ci`'s suite; this test only
/// judges this repository's committed half of the contract.
library;

import 'dart:io';

import 'package:test/test.dart';

/// The highest floor this repository has ever committed.
///
/// Move it up in the same commit that raises `coverage-floor.txt`. It never
/// decreases — that is the whole ratchet.
const double recordedFloor = 90.26;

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

/// The floor the gate is handed, as committed.
double committedFloor() {
  final file = File('coverage-floor.txt');
  expect(
    file.existsSync(),
    isTrue,
    reason:
        'coverage-floor.txt is the floor CI reads. Without it the gate either '
        'runs at its default (100%) or is not wired at all — neither is a '
        'committed floor.',
  );
  final lines = file
      .readAsLinesSync()
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  expect(
    lines,
    hasLength(1),
    reason:
        'coverage-floor.txt is ONE line: the percentage '
        r'`scripts/check_coverage.sh --min "$(cat coverage-floor.txt)"` is '
        'handed. Found $lines.',
  );
  final floor = double.tryParse(lines.single);
  expect(
    floor,
    isNotNull,
    reason:
        '"${lines.single}" is not a number, so `cat coverage-floor.txt` would '
        'reach `zci coverage --min` as a usage error (exit 2) rather than a '
        'floor.',
  );
  return floor!;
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
  test('coverage-floor.txt parses: one line, one number, 0..100', () {
    final floor = committedFloor();
    expect(
      floor,
      greaterThanOrEqualTo(0),
      reason: 'a negative floor is not a floor.',
    );
    expect(
      floor,
      lessThanOrEqualTo(100),
      reason:
          '100 is the destination this floor moves toward, never past it: '
          '$floor is not a line-coverage percentage.',
    );
  });

  test('the floor never goes down', () {
    final floor = committedFloor();
    expect(
      floor,
      greaterThanOrEqualTo(recordedFloor),
      reason:
          'A floor never goes down. coverage-floor.txt reads $floor but the '
          'highest floor recorded here is $recordedFloor: a lowered floor '
          'buys a green run by measuring less, which is the one thing this '
          'ratchet exists to stop. If a change really did remove coverage, '
          'the fix is the missing test — and raising a floor moves BOTH '
          'coverage-floor.txt and recordedFloor in the same commit.',
    );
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
          'No workflow runs `scripts/check_coverage.sh --min '
          r'"$(cat coverage-floor.txt)"`. The shim is the adapter and the floor '
          'is the number, but a number no job passes to the gate enforces '
          'nothing: wire the step into the cheapest job that already resolves '
          'dependencies and runs the suite.',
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
            'exempt with the reason.',
      );
    }
    expect(
      text,
      contains('zuraffa_flutter'),
      reason: 'the exempted repository must be named, never skipped silently.',
    );
  });
}
