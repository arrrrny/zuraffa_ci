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

    test('every lib/src source is listed in mutation-scope.xml', () {
      final sources = _dartSources('lib/src', root: root);
      expect(sources, isNotEmpty, reason: 'no sources found under lib/src');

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
      final workflow =
          loadYaml(File('$root/.github/workflows/ci.yml').readAsStringSync())
              as Map<Object?, Object?>;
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
      final swept = RegExp(
        r'--shard \$\{\{ matrix\.shard \}\}/(\d+)',
      ).firstMatch(sweep);
      expect(swept, isNotNull, reason: 'the sweep must shard by the matrix');
      expect(int.parse(swept!.group(1)!), shards.length);

      final graded = RegExp(r'--shards (\d+)').firstMatch(
        runOf(jobs['mutation-gate'] as Map<Object?, Object?>, '--aggregate'),
      );
      expect(graded, isNotNull, reason: 'the aggregate must declare a count');
      expect(int.parse(graded!.group(1)!), shards.length);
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
