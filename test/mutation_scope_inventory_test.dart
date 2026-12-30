import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';
import 'package:zuraffa_mutation_gate/zuraffa_mutation_gate.dart';

/// Every hand-written source under `lib/src/` is swept, and every exclusion is
/// still a proof.
///
/// `mutation-scope.xml` is the 100% gate's file set. Without this test a new
/// `lib/src` file can appear in no list at all: the instrument every verdict
/// depends on grows an ungraded part and no job says so. The same shape
/// `zorphy`, `zuraffa_codegen` and `zuraffa_mutation_gate` enforce over their
/// own trees.
///
/// It also re-proves the manifest itself: an exclusion whose pattern no longer
/// matches any source masks nothing (the mutant it was proved against is back
/// in scope), and a weights row for a file that is not swept (or a swept file
/// with no row) silently skews the shard partition.
void main() {
  group('the gate is complete', () {
    late String root;

    setUpAll(() async => root = await _packageRoot());

    test('every lib/src and lib/api_summary source is listed in mutation-scope.xml', () {
      final sources = <String>[
        ..._dartSources('lib/src', root: root),
        ..._dartSources('lib/api_summary', root: root),
      ]..sort();
      expect(
        sources,
        isNotEmpty,
        reason: 'no sources found under lib/src or lib/api_summary',
      );

      final scoped = _scopedFiles(File('$root/mutation-scope.xml'));

      final uncovered = sources.where((path) => !scoped.contains(path)).toList()
        ..sort();
      expect(
        uncovered,
        isEmpty,
        reason:
            'these sources are not swept — add them to mutation-scope.xml '
            'with a clean sweep:\n${uncovered.join('\n')}',
      );
    });

    test('every scoped entry names a real file exactly once', () {
      final scoped = _scopedFiles(File('$root/mutation-scope.xml'));

      expect(
        scoped.length,
        scoped.toSet().length,
        reason: 'a file listed twice is partitioned twice',
      );
      for (final path in scoped) {
        expect(
          File('$root/$path').existsSync(),
          isTrue,
          reason: 'the scope names a file that does not exist: $path',
        );
      }
    });

    test('every exclusion proof still covers a scoped source', () {
      final scope = MutationScope.parse(
        File('$root/mutation-scope.xml').readAsStringSync(),
      );
      final sources = <String, String>{
        for (final path in scope.explicitFiles)
          path: File('$root/$path').readAsStringSync(),
      };

      expect(
        scope.inertExclusions(sources),
        isEmpty,
        reason:
            'a proof that no longer matches its source masks nothing, so '
            'the mutant it was proved against is no longer excluded: '
            're-derive or delete it',
      );
    });

    test('the weights table describes exactly the scoped files', () {
      // A scoped file with no row partitions with mass 0 and lands wherever
      // there is room: the imbalance this whole file exists to prevent.
      final scoped = _scopedFiles(File('$root/mutation-scope.xml'));
      final table = <String>{};
      for (final line in File('$root/mutation-weights.txt').readAsLinesSync()) {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
        table.add(trimmed.split(RegExp(r'\s+')).first);
      }
      expect(table, scoped.toSet());
    });

    test('the shard matrix matches the sweep and the aggregate', () {
      // The sweep is hours long: a matrix that disagrees with `--shard n/N`
      // or with the aggregate's `--shards N` is only discovered after every
      // shard has run, as a red aggregate over a complete sweep.
      final workflow = loadYaml(
        File('$root/.github/workflows/mutation-daily.yml').readAsStringSync(),
      ) as Map<Object?, Object?>;
      final jobs = workflow['jobs'] as Map<Object?, Object?>;

      final mutation = jobs['mutation'] as Map<Object?, Object?>;
      final matrix =
          (mutation['strategy'] as Map<Object?, Object?>)['matrix']
              as Map<Object?, Object?>;
      final shards = (matrix['shard'] as List<Object?>).cast<num>().toList();
      expect(
        shards,
        List<num>.generate(shards.length, (index) => index),
        reason:
            'the matrix must be exactly 0..n-1: a gap leaves a slice '
            'unswept, a duplicate sweeps one twice and drops another',
      );

      String runOf(Map<Object?, Object?> job, String needle) =>
          (job['steps'] as List<Object?>)
              .cast<Map<Object?, Object?>>()
              .map((step) => '${step['run'] ?? ''}')
              .firstWhere((run) => run.contains(needle));

      final sweep = runOf(mutation, '--run mutation-scope.xml');
      final swept = RegExp(r'--shard \$\{\{ matrix\.shard \}\}/(\d+)')
          .firstMatch(sweep);
      expect(swept, isNotNull, reason: 'the sweep must shard by the matrix');
      expect(int.parse(swept!.group(1)!), shards.length);

      final graded = RegExp(r'--shards (\d+)').firstMatch(
        runOf(jobs['mutation-gate'] as Map<Object?, Object?>, '--aggregate'),
      );
      expect(graded, isNotNull, reason: 'the aggregate must declare a count');
      expect(int.parse(graded!.group(1)!), shards.length);
    });

    test('the shard budget keeps every slice under the job cap', () {
      // The sweep is the one gate that cannot be observed locally: a mutant
      // costs a full suite run, so a slice over the 350-minute job cap is
      // killed and uploads no report, and the aggregate goes red as a missing
      // shard. `--shard-budget` is what divides a heavy file; without it the
      // heaviest file is an indivisible slice whatever the shard count.
      final workflow = loadYaml(
        File('$root/.github/workflows/mutation-daily.yml').readAsStringSync(),
      ) as Map<Object?, Object?>;
      final jobs = workflow['jobs'] as Map<Object?, Object?>;
      final mutation = jobs['mutation'] as Map<Object?, Object?>;

      final sweep = (mutation['steps'] as List<Object?>)
          .cast<Map<Object?, Object?>>()
          .map((step) => '${step['run'] ?? ''}')
          .firstWhere((run) => run.contains('--run mutation-scope.xml'));
      final budgetMatch = RegExp(r'--shard-budget (\d+)').firstMatch(sweep);
      expect(
        budgetMatch,
        isNotNull,
        reason:
            'the sweep must cap one shard\'s mutant mass: a file heavier '
            'than the job cap is otherwise swept by no shard that completes',
      );
      final budget = int.parse(budgetMatch!.group(1)!);

      // 100 s/mutant is the high end measured on master (run 49911492332:
      // 90.5-91.7 s sustained, ~100 s on the slowest shard). The job cap is
      // 350 minutes; a budget that cannot finish under it is not a budget.
      const worstPerMutantSeconds = 100;
      expect(
        budget * worstPerMutantSeconds,
        lessThan(350 * 60),
        reason:
            'a $budget-mutant shard at $worstPerMutantSeconds s/mutant '
            'exceeds the 350-minute cap',
      );

      final weights = MutationWeights.parse(
        File('$root/mutation-weights.txt').readAsStringSync(),
      );
      // The census is what a split reads: a file total without its per-line
      // rows (or without span rows) makes the plan refuse to divide the file.
      for (final entry in weights.byPath.entries) {
        final perLine = weights.linesByPath[entry.key] ?? const <int, int>{};
        expect(
          perLine.values.fold<int>(0, (sum, count) => sum + count),
          entry.value,
          reason:
              'the per-line census of ${entry.key} disagrees with its total',
        );
        if (perLine.isEmpty) continue;
        expect(
          weights.spansByPath[entry.key]?.keys.toSet(),
          perLine.keys.toSet(),
          reason: 'every mutant line of ${entry.key} needs its span row',
        );
      }

      final matrix =
          (mutation['strategy'] as Map<Object?, Object?>)['matrix']
              as Map<Object?, Object?>;
      final shards = (matrix['shard'] as List<Object?>).length;
      final scoped = _scopedFiles(File('$root/mutation-scope.xml'));
      final plan = ShardPlan.partition(
        files: scoped,
        count: shards,
        weights: weights.byPath,
        lineWeights: weights.linesByPath,
        lineSpans: weights.spansByPath,
        budget: budget,
      );
      final masses = <int>[
        for (final units in plan.units)
          units.fold<int>(0, (sum, unit) => sum + unit.mass),
      ];
      expect(
        masses.where((mass) => mass > budget),
        isEmpty,
        reason: 'a shard over the budget is killed at the cap: $masses',
      );
      expect(
        masses.fold<int>(0, (sum, mass) => sum + mass),
        weights.byPath.values.fold<int>(0, (sum, mass) => sum + mass),
        reason: 'the slices must together sweep every mutant exactly once',
      );
      expect(
        plan.assigned,
        scoped,
        reason: 'the plan must sweep every scoped file exactly once',
      );
    });
  });
}

/// Every `.dart` source under [relative], repo-relative and sorted.
List<String> _dartSources(String relative, {required String root}) =>
    Directory('$root/$relative')
        .listSync(recursive: true)
        .whereType<File>()
        .map(
          (file) => file.path.replaceAll(r'\', '/').replaceFirst('$root/', ''),
        )
        .where((path) => path.endsWith('.dart'))
        .toList()
      ..sort();

List<String> _scopedFiles(File manifest) =>
    RegExp(r'<file>([^<]*)</file>')
        .allMatches(manifest.readAsStringSync())
        .map((match) => match.group(1)!.trim())
        .toList()
      ..sort();

/// The package root, resolved from the package URI rather than the process
/// working directory.
///
/// `dart test` runs suites concurrently and `Directory.current` is
/// process-wide: `cli_process_test.dart` points it at throwaway projects,
/// which is legitimate there and lethal for any sibling that reads
/// `mutation-scope.xml` by relative path. Resolving the root once here makes
/// these tests immune to it.
Future<String> _packageRoot() async {
  final resolved = await Isolate.resolvePackageUri(
    Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
  );
  // .../lib/zuraffa_ci.dart -> .../lib -> the package root.
  return Directory(resolved!.toFilePath()).parent.parent.path;
}
