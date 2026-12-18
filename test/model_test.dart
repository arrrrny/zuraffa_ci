import 'package:test/test.dart';
import 'package:zuraffa_ci/src/model.dart' as model;
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  group('CiJob.matrixCombinations', () {
    test('a job with no matrix has exactly one empty combination', () {
      final job = CiJob(
        id: 'analyze',
        name: 'analyze',
        needs: const <String>[],
        matrix: const <String, List<String>>{},
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(1));
      expect(job.matrixCombinations.single, isEmpty);
      expect(job.isParameterised, isFalse);
    });

    test('two dimensions produce the cartesian product', () {
      final job = CiJob(
        id: 'shard',
        name: 'shard',
        needs: const <String>[],
        matrix: const <String, List<String>>{
          'shard': <String>['0', '1', '2'],
          'sdk': <String>['3.5', '3.6'],
        },
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(6));
      expect(
        job.matrixCombinations.map((c) => '${c['shard']}-${c['sdk']}'),
        containsAll(<String>['0-3.5', '2-3.6']),
      );
    });

    test('exclude removes a matching combination', () {
      final job = CiJob(
        id: 'shard',
        name: 'shard',
        needs: const <String>[],
        matrix: const <String, List<String>>{
          'os': <String>['linux', 'macos'],
          'sdk': <String>['3.5', '3.6'],
        },
        matrixExclude: const <Map<String, String>>[
          <String, String>{'os': 'macos', 'sdk': '3.5'},
        ],
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(3));
      expect(
        job.matrixCombinations.map((c) => '${c['os']}-${c['sdk']}').toList(),
        isNot(contains('macos-3.5')),
      );
    });

    test('include extends combinations and adds one that fits none', () {
      final job = CiJob(
        id: 'build',
        name: 'build',
        needs: const <String>[],
        matrix: const <String, List<String>>{
          'os': <String>['linux', 'macos'],
        },
        matrixInclude: const <Map<String, String>>[
          <String, String>{'experimental': 'true'},
          <String, String>{'os': 'windows', 'experimental': 'true'},
        ],
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(3));
      expect(
        job.matrixCombinations.where((c) => c['experimental'] == 'true').length,
        3,
      );
      expect(
        job.matrixCombinations.map((c) => c['os']),
        containsAll(<String>['linux', 'macos', 'windows']),
      );
    });

    test('an include-only matrix is one combination per include entry', () {
      final job = CiJob(
        id: 'build',
        name: 'build',
        needs: const <String>[],
        matrix: const <String, List<String>>{},
        matrixInclude: const <Map<String, String>>[
          <String, String>{'os': 'ubuntu-latest', 'node': '18'},
          <String, String>{'os': 'windows-latest', 'node': '20'},
        ],
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(2));
      expect(
        job.matrixCombinations.map((c) => '${c['os']}-${c['node']}'),
        <String>['ubuntu-latest-18', 'windows-latest-20'],
      );
    });
  });

  group('CiStep', () {
    test('splits toolchain actions from ones a local run cannot honour', () {
      final checkout = CiStep(name: 'checkout', uses: 'actions/checkout@v4');
      final upload = CiStep(name: 'upload', uses: 'actions/upload-artifact@v4');
      final download = CiStep(
        name: 'download',
        uses: 'actions/download-artifact@v4',
      );
      final cache = CiStep(name: 'cache', uses: 'actions/cache@v4');
      final setup = CiStep(name: 'dart', uses: 'dart-lang/setup-dart@v1');
      final run = CiStep(name: 'run', run: 'dart test');

      expect(checkout.isToolchainAction, isTrue);
      expect(setup.isToolchainAction, isTrue);
      expect(upload.isToolchainAction, isFalse);
      expect(run.isRunnable, isTrue);
      expect(run.isUnsupportedAction, isFalse);
      // The two artifact actions are emulated, so a job using them is graded
      // rather than marked partial.
      expect(upload.isUploadArtifact, isTrue);
      expect(upload.isUnsupportedAction, isFalse);
      expect(download.isDownloadArtifact, isTrue);
      expect(download.isUnsupportedAction, isFalse);
      // Caches are a documented local no-op, not a gap: a job that restores
      // one must not be graded PARTIAL for it.
      expect(cache.isCacheAction, isTrue);
      expect(cache.isUnsupportedAction, isFalse);
      expect(
        CiStep(
          name: 'rust-cache',
          uses: 'Swatinem/rust-cache@v2',
        ).isCacheAction,
        isTrue,
      );
    });

    test('the SDK setup actions are toolchain actions with a probe target', () {
      CiStep step(String uses) => CiStep(name: uses, uses: uses);

      expect(step('subosito/flutter-action@v2').toolchainCommand, 'flutter');
      expect(step('dtolnay/rust-toolchain@stable').toolchainCommand, 'rustc');
      expect(step('actions/setup-node@v4').toolchainCommand, 'node');
      expect(step('actions/setup-java@v4').toolchainCommand, 'java');
      expect(step('ruby/setup-ruby@v1').toolchainCommand, 'ruby');
      expect(step('dart-lang/setup-dart@v1').toolchainCommand, 'dart');
      // Checkout installs nothing, so it has nothing to probe.
      expect(step('actions/checkout@v4').toolchainCommand, isNull);
      expect(step('actions/setup-node@v4').isToolchainAction, isTrue);
    });

    test('a blank run body is not runnable', () {
      expect(CiStep(name: 'empty', run: '   ').isRunnable, isFalse);
      expect(CiStep(name: 'none').isRunnable, isFalse);
    });
  });

  test('a mutation sweep job is recognised by its sharded id', () {
    CiJob job(String id, {Map<String, List<String>> matrix = const {}}) =>
        CiJob(
          id: id,
          name: id,
          needs: const <String>[],
          matrix: matrix,
          steps: const <CiStep>[],
        );

    expect(job('mutation_gate_shards').isMutationSweep, isTrue);
    expect(
      job('mutation-scope-shards').isMutationSweep,
      isTrue,
      reason: 'zuraffa_codegen spells the same job with hyphens',
    );
    expect(
      job(
        'mutation',
        matrix: <String, List<String>>{
          'shard': <String>['0', '1'],
        },
      ).isMutationSweep,
      isTrue,
      reason:
          'zuraffa_ci itself names the job `mutation` and shards the matrix',
    );
    expect(job('mutation_scope').isMutationSweep, isFalse);
    expect(
      job('mutation-scope-check').isMutationSweep,
      isFalse,
      reason: 'the scope check is a census, not a sweep',
    );
    expect(job('mutation-gate').isMutationSweep, isFalse);
    expect(job('test').isMutationSweep, isFalse);
  });

  group('normalizeOsName', () {
    test('folds every spelling of an OS onto one name', () {
      expect(model.normalizeOsName('macos-14'), 'darwin');
      expect(model.normalizeOsName('darwin'), 'darwin');
      expect(model.normalizeOsName('osx'), 'darwin');
      expect(model.normalizeOsName('ubuntu-latest'), 'linux');
      expect(model.normalizeOsName('linux'), 'linux');
      expect(model.normalizeOsName('windows-latest'), 'windows');
      expect(model.normalizeOsName('win32'), 'windows');
      expect(model.normalizeOsName('win'), 'windows');
    });

    test('trims, lower-cases and keeps an unknown kernel name', () {
      expect(model.normalizeOsName('  MacOS  '), 'darwin');
      expect(model.normalizeOsName('FreeBSD'), 'freebsd');
    });
  });

  group('runsOnOs', () {
    test('classifies every OS label the fleet uses', () {
      expect(model.runsOnOs(<String>['macos-14']), 'macos');
      expect(model.runsOnOs(<String>['mac']), 'macos');
      expect(model.runsOnOs(<String>['windows-latest']), 'windows');
      expect(model.runsOnOs(<String>['ubuntu-latest']), 'linux');
      expect(model.runsOnOs(<String>['linux']), 'linux');
      expect(model.runsOnOs(<String>['self-hosted']), isNull);
    });

    test('expands a matrix value, including spaced and dashed ids', () {
      expect(
        model.runsOnOs(
          <String>[r'${{ matrix.os }}'],
          matrix: const <String, String>{'os': 'ubuntu-latest'},
        ),
        'linux',
      );
      expect(
        model.runsOnOs(
          <String>[r'${{  matrix.sdk-version  }}'],
          matrix: const <String, String>{'sdk-version': 'linux'},
        ),
        'linux',
      );
      expect(
        model.runsOnOs(
          <String>[r'${{ matrix.B1 }}'],
          matrix: const <String, String>{'B1': 'macos-14'},
        ),
        'macos',
      );
    });
  });

  group('CiJob.isParameterised', () {
    CiJob job({
      Map<String, List<String>> matrix = const <String, List<String>>{},
      List<Map<String, String>> include = const <Map<String, String>>[],
    }) => CiJob(
      id: 'x',
      name: 'x',
      needs: const <String>[],
      matrix: matrix,
      matrixInclude: include,
      steps: const <CiStep>[],
    );

    test('a dimension alone or an include alone is enough', () {
      expect(
        job(
          matrix: const <String, List<String>>{
            'os': <String>['linux'],
          },
        ).isParameterised,
        isTrue,
      );
      expect(
        job(
          include: const <Map<String, String>>[
            <String, String>{'os': 'linux'},
          ],
        ).isParameterised,
        isTrue,
      );
      expect(job().isParameterised, isFalse);
    });
  });

  test('an unknown action is unsupported; a toolchain action is not', () {
    expect(CiStep(name: 'none').isUnsupportedAction, isFalse);
    expect(
      CiStep(
        name: 'unknown',
        uses: 'some/unknown-action@v1',
      ).isUnsupportedAction,
      isTrue,
    );
    expect(
      CiStep(name: 'checkout', uses: 'actions/checkout@v4').isUnsupportedAction,
      isFalse,
    );
  });

  test('isLocalAction is exactly the ./ prefix', () {
    expect(
      CiStep(name: 'a', uses: './.github/actions/x').isLocalAction,
      isTrue,
    );
    expect(
      CiStep(name: 'b', uses: 'actions/checkout@v4').isLocalAction,
      isFalse,
    );
    expect(CiStep(name: 'c', uses: null).isLocalAction, isFalse);
  });
}
