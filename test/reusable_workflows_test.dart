import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The reusable `workflow_call` providers this repository publishes.
const List<String> reusableWorkflows = <String>[
  'reusable-dart.yml',
  'reusable-flutter.yml',
  'reusable-federated-plugin.yml',
  'reusable-zuraffa-app.yml',
];

void main() {
  late String root;

  setUpAll(() async => root = await _packageRoot());

  String path(String file) => p.join(root, '.github', 'workflows', file);

  Map<Object?, Object?> document(String file) =>
      loadYaml(File(path(file)).readAsStringSync()) as Map<Object?, Object?>;

  test('each reusable workflow is workflow_call-only, least privilege', () {
    final loaded = <String, CiWorkflow>{
      for (final workflow in WorkflowLoader(root).loadAll())
        workflow.file: workflow,
    };

    for (final file in reusableWorkflows) {
      final workflow = loaded[file];
      expect(workflow, isNotNull, reason: '$file did not parse');
      expect(workflow!.triggers, <String>['workflow_call'], reason: file);

      final doc = document(file);
      expect(doc['permissions'], <String, String>{
        'contents': 'read',
      }, reason: '$file needs an explicit minimal permissions block');

      final on = (doc['on'] ?? doc[true]) as Map<Object?, Object?>;
      final call = on['workflow_call'] as Map<Object?, Object?>;
      final inputs = call['inputs'] as Map<Object?, Object?>;
      for (final input in inputs.entries) {
        final value = input.value as Map<Object?, Object?>;
        expect(value['type'], isNotNull, reason: '$file: ${input.key}');
      }
    }
  });

  test('every third-party action is pinned to a 40-hex commit sha', () {
    final pin = RegExp(
      r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}$',
    );

    for (final file in reusableWorkflows) {
      // The parsed document, not the raw text: a commented example must not
      // count as an action this workflow runs.
      final uses = _uses(document(file)).toList();

      expect(uses, isNotEmpty, reason: '$file must run something');
      for (final action in uses) {
        if (action.startsWith('./')) continue;
        expect(pin.hasMatch(action), isTrue, reason: '$file: $action');
      }
    }
  });

  test('run: blocks bind workflow inputs through env, never inline them', () {
    for (final file in reusableWorkflows) {
      final doc = document(file);
      final jobs = doc['jobs'] as Map<Object?, Object?>;
      for (final entry in jobs.entries) {
        final job = entry.value as Map<Object?, Object?>;
        final steps = (job['steps'] ?? <Object?>[]) as List<Object?>;
        for (var i = 0; i < steps.length; i++) {
          final step = steps[i] as Map<Object?, Object?>;
          final run = step['run'];
          if (run == null) continue;
          final text = run is String ? run : (run as List<Object?>).join(' ');
          expect(
            text.contains(r'${{ inputs.'),
            isFalse,
            reason:
                '$file: job ${entry.key} step ${i + 1} interpolates a '
                'workflow input inside run: — bind it through env: and '
                'expand the quoted variable instead',
          );
        }
      }
    }
  });

  test('every reusable workflow expands into runnable jobs when called', () {
    for (final file in reusableWorkflows) {
      final caller = Directory.systemTemp.createTempSync(
        'zuraffa_ci_reusable_',
      );
      addTearDown(() => caller.deleteSync(recursive: true));
      final workflows = Directory(p.join(caller.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, file))
          .writeAsStringSync(File(path(file)).readAsStringSync());

      final doc = document(file);
      final on = (doc['on'] ?? doc[true]) as Map<Object?, Object?>;
      final call = on['workflow_call'] as Map<Object?, Object?>;
      final inputs = call['inputs'] as Map<Object?, Object?>;
      final withLines = <String>[
        for (final input in inputs.entries)
          if ((input.value as Map<Object?, Object?>)['default'] != null)
            '      ${input.key}: '
                '${_yamlScalar((input.value as Map<Object?, Object?>)['default'])}',
      ];

      File(p.join(workflows.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/$file
    with:
${withLines.join('\n')}
''');

      final loaded = WorkflowLoader(caller.path).loadForEvent('pull_request');
      expect(loaded, hasLength(1), reason: file);
      final jobs = loaded.single.jobs;
      expect(jobs, isNotEmpty, reason: '$file expanded into no jobs');
      expect(
        jobs.keys,
        everyElement(startsWith('ci__')),
        reason: '$file: caller ids are namespaced',
      );
      for (final job in jobs.values) {
        expect(job.steps, isNotEmpty, reason: '$file: ${job.id} has no steps');
      }
    }
  });

  test('the Dart gates set Flutter up before any SDK command', () {
    // A package whose root pubspec declares `environment.flutter` (the
    // endorsed federated plugin root, so `pub publish` accepts
    // `flutter.plugin.platforms`) and a federated Flutter workspace, whose
    // members declare `flutter: sdk: flutter`, both resolve only from
    // FLUTTER_ROOT or a `flutter` executable on PATH. A GitHub-hosted runner
    // has neither, so setup-dart alone leaves the job in version solving
    // before any gate executes (issues #147, #184).
    for (final file in const [
      'reusable-dart.yml',
      'reusable-federated-plugin.yml',
    ]) {
      final doc = document(file);
      final jobs = doc['jobs'] as Map<Object?, Object?>;
      expect(jobs, isNotEmpty, reason: file);
      for (final entry in jobs.entries) {
        final steps =
            ((entry.value as Map<Object?, Object?>)['steps'] as List<Object?>)
                .cast<Map<Object?, Object?>>();
        final flutter = steps.indexWhere(
          (step) => ((step['uses'] as String?) ?? '').startsWith(
            'subosito/flutter-action@',
          ),
        );
        expect(
          flutter,
          isNonNegative,
          reason: '$file ${entry.key}: no Flutter setup step',
        );
        final firstCommand = steps.indexWhere((step) {
          final run = step['run'];
          return run is String && RegExp(r'\b(dart|flutter) ').hasMatch(run);
        });
        expect(
          firstCommand,
          isNonNegative,
          reason: '$file ${entry.key}: runs no SDK command',
        );
        expect(
          flutter,
          lessThan(firstCommand),
          reason:
              '$file ${entry.key}: Flutter must be on PATH before the first '
              'dart/flutter command',
        );

        // flutter-action prepends Flutter's bundled Dart to PATH, and that
        // Dart trails Dart stable between releases: a caller whose
        // `environment.sdk` is newer than Flutter's would fail at
        // `dart pub get` with the very version-solving error #184 fixes.
        // Flutter still runs first for FLUTTER_ROOT (pub reads it to find
        // the Flutter SDK); setup-dart then restores Dart stable, and
        // `dart --version` records which SDK the gate runs.
        if (file == 'reusable-dart.yml') {
          final setupDart = steps.indexWhere(
            (step) => ((step['uses'] as String?) ?? '').startsWith(
              'dart-lang/setup-dart@',
            ),
          );
          expect(
            setupDart,
            greaterThan(flutter),
            reason:
                '$file ${entry.key}: Dart stable must follow the Flutter '
                'setup that prepends its bundled Dart to PATH',
          );
          final version = steps.indexWhere(
            (step) => step['run'] == 'dart --version',
          );
          expect(
            version,
            greaterThan(setupDart),
            reason: '$file ${entry.key}: assert the dart on PATH',
          );
          final pubGet = steps.indexWhere(
            (step) => step['run'] == 'dart pub get',
          );
          expect(
            pubGet,
            greaterThan(version),
            reason: '$file ${entry.key}: assert dart before resolving',
          );
          expect(
            (steps[flutter]['with'] as Map<Object?, Object?>?)?['cache'],
            isTrue,
            reason: '$file ${entry.key}: the Flutter SDK is cached',
          );
        }
      }
    }
  });

  test('the app pr-lane checks out full history for the tdd branch audit', () {
    // `zfa tdd verify --branch` audits the commits between a base ref and
    // HEAD: a depth-1 checkout has neither the base ref nor the branch
    // history, so the tdd step exits 2 before the gate can run.
    final doc = document('reusable-zuraffa-app.yml');
    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final lane = jobs['pr-lane'] as Map<Object?, Object?>;
    final checkout = (lane['steps'] as List<Object?>)
        .cast<Map<Object?, Object?>>()
        .firstWhere(
          (step) =>
              ((step['uses'] as String?) ?? '').startsWith('actions/checkout@'),
        );
    final withOptions = checkout['with'] as Map<Object?, Object?>?;
    expect(
      withOptions?['fetch-depth'],
      0,
      reason: 'the tdd branch audit needs the base ref and the branch history',
    );
  });

  test('the app pr-lane installs the zfa CLI its gate invokes', () {
    // `zci app-gate` runs `zfa audit`, `zfa tdd verify --branch` and
    // `zfa proof check`; `dart pub get` never puts a dependency's executables
    // on PATH, so the lane must activate the CLI before the gate or the first
    // zfa step dies.
    final doc = document('reusable-zuraffa-app.yml');
    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final lane = jobs['pr-lane'] as Map<Object?, Object?>;
    final runs = <String>[];
    for (final step in lane['steps'] as List<Object?>) {
      final run = (step as Map<Object?, Object?>)['run'];
      if (run is String) runs.add(run);
    }
    final gate = runs.indexWhere((run) => run.contains('app-gate'));
    expect(gate, isNonNegative, reason: 'the pr-lane runs the app gate');
    final before = runs.take(gate).join('\n');
    expect(before, contains('dart pub global activate zuraffa'));
    expect(before, contains(r'$HOME/.pub-cache/bin'));
    expect(before, contains('GITHUB_PATH'));
  });

  test('the app pr-lane pins the zuraffa CLI version through env (A2)', () {
    // An unpinned `dart pub global activate zuraffa` pulls whatever is on
    // pub.dev at build time: a reproducibility hole and a supply-chain
    // window. The lane takes a `zuraffa-version` input with a pinned
    // default and binds it through env, never inline interpolation.
    final doc = document('reusable-zuraffa-app.yml');
    final on =
        doc[true] as Map<Object?, Object?>? ??
        doc['on'] as Map<Object?, Object?>?;
    final call = (on?['workflow_call'] as Map<Object?, Object?>?) ?? {};
    final inputs = call['inputs'] as Map<Object?, Object?>?;
    final versionInput = inputs?['zuraffa-version'] as Map<Object?, Object?>?;
    final versionDefault = versionInput?['default'] as String?;
    expect(
      versionDefault,
      isNotNull,
      reason: 'the zuraffa-version input is declared',
    );
    expect(
      RegExp(r'^\d+\.\d+\.\d+').hasMatch(versionDefault ?? ''),
      true,
      reason: 'the default is a pinned version, not "latest" or empty',
    );

    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final lane = jobs['pr-lane'] as Map<Object?, Object?>;
    for (final step in lane['steps'] as List<Object?>) {
      final stepMap = step as Map<Object?, Object?>;
      final run = stepMap['run'];
      if (run is String && run.contains('pub global activate zuraffa')) {
        final env = stepMap['env'] as Map<Object?, Object?>?;
        expect(
          env,
          isNotNull,
          reason: 'the activation binds the version through env',
        );
        expect(
          (env!['INPUT_ZURAFFA_VERSION'] as String?) ?? '',
          contains('inputs.zuraffa-version'),
          reason: 'INPUT_ZURAFFA_VERSION comes from the workflow input',
        );
        expect(
          run,
          isNot(contains(r'${{ inputs.')),
          reason: 'the version is never interpolated inline',
        );
        return;
      }
    }
    fail('no zuraffa activation step found in the app pr-lane');
  });

  test('CI is latest-run; a release workflow is never made cancelable', () {
    // The newest run certifies the cumulative HEAD: consecutive merges share
    // one workflow/ref group and cancel the superseded run. A release,
    // publish or deploy run is the opposite case -- canceling it mid-publish
    // leaves a half-released version -- so those groups never cancel.
    final ci = document('ci.yml');
    final concurrency = ci['concurrency'] as Map<Object?, Object?>;
    expect(concurrency['cancel-in-progress'], true);
    expect(
      concurrency['group'],
      r'${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}',
    );
    expect(
      (ci['on'] as Map<Object?, Object?>)['pull_request'],
      containsPair('types', containsAll(<String>['closed'])),
    );

    final workflows = Directory(p.join(root, '.github', 'workflows'));
    for (final file in workflows.listSync().whereType<File>()) {
      final name = p.basename(file.path).toLowerCase();
      if (!RegExp(r'release|publish|deploy').hasMatch(name)) continue;
      final doc = loadYaml(file.readAsStringSync()) as Map<Object?, Object?>;
      final group = doc['concurrency'];
      if (group is! Map) continue;
      expect(
        group['cancel-in-progress'],
        isNot(true),
        reason: '$name: a release run is never canceled by the next push',
      );
    }
  });

  test(
    'the file-length-check gate runs by default and opts out at 0',
    () async {
      // Pins issue #202 point 3: the reusable workflows expose the 600-LOC
      // gate as a step that runs with the default and is skipped only on the
      // explicit opt-out (max-file-lines: 0), through the real plan/condition
      // machinery (not just YAML presence).
      for (final entry in <String, bool>{
        '0': false, // explicit opt-out
        '600': true, // explicit ceiling
        'default': true, // omitted -> the input default 600 runs the gate
      }.entries) {
        final dir = Directory.systemTemp.createTempSync('zuraffa_ci_mfl_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final wf = Directory(p.join(dir.path, '.github', 'workflows'))
          ..createSync(recursive: true);
        File(
          p.join(wf.path, 'reusable-dart.yml'),
        ).writeAsStringSync(File(path('reusable-dart.yml')).readAsStringSync());
        final withLine = entry.key == 'default'
            ? ''
            : '      max-file-lines: ${entry.key}\n';
        File(p.join(wf.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/reusable-dart.yml
    with:
$withLine''');
        final workflows = WorkflowLoader(dir.path).loadForEvent('pull_request');
        expect(workflows, hasLength(1), reason: entry.key);
        final plan = PlanBuilder(includeMutationSweeps: false)
            .build(workflows)
            .single;
        final job = plan.jobs.firstWhere((j) => j.job.id.contains('analyze'));
        final expectedInput = entry.key == 'default' ? '600' : entry.key;
        expect(
          job.inputs['max-file-lines'],
          expectedInput,
          reason: '${entry.key}: the input is bound (default 600 when omitted)',
        );
        final step = job.job.steps.firstWhere(
          (s) =>
              s.ifCondition != null &&
              s.ifCondition!.contains('max-file-lines'),
        );
        final ctx = ExpressionContext(
          repoRoot: Directory.current.path,
          runnerTemp: Directory.systemTemp.createTempSync('zci_ctx_'),
          inputs: job.inputs,
        );
        final runs = evaluateCondition(step.ifCondition!, ctx) ?? false;
        expect(
          runs,
          entry.value,
          reason:
              'max-file-lines=${entry.key} should '
              '${entry.value ? 'run' : 'skip'} the file-length-check step',
        );
      }
    },
  );

  test('the test job takes a configurable timeout and carries the coverage floor in one suite run', () async {
    // Pins issue #224: the reusable test job's timeout is the test-timeout
    // input (default 20, today's cap) and a caller can enforce a coverage
    // floor (coverage-min) in the test job's single suite run — the coverage
    // gate drives the suite and exits 1 when the floor is not met (3 when the
    // suite itself fails) — so a heavy full-call
    // neither dies at the 20-minute cap nor runs the suite twice.
    Future<Map<String, Object?>> planFor(Map<String, String> withInputs) async {
      final dir = Directory.systemTemp.createTempSync('zuraffa_ci_224_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final wf = Directory(p.join(dir.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(
        p.join(wf.path, 'reusable-dart.yml'),
      ).writeAsStringSync(File(path('reusable-dart.yml')).readAsStringSync());
      final withLines = withInputs.entries
          .map((e) => '      ${e.key}: ${e.value}')
          .join('\n');
      File(p.join(wf.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/reusable-dart.yml
    with:
$withLines''');
      final workflows = WorkflowLoader(dir.path).loadForEvent('pull_request');
      expect(workflows, hasLength(1), reason: 'the caller loads');
      final plan = PlanBuilder(includeMutationSweeps: false)
          .build(workflows)
          .single;
      final testJob = plan.jobs.firstWhere(
        (j) => j.job.id.contains('test') && !j.job.id.contains('analyze'),
      );
      final ctx = ExpressionContext(
        repoRoot: Directory.current.path,
        runnerTemp: Directory.systemTemp.createTempSync('zci_ctx_'),
        inputs: testJob.inputs,
      );
      bool runs(String needle) => testJob.job.steps.any(
        (s) =>
            (s.run ?? '').contains(needle) &&
            (s.ifCondition == null ||
                (evaluateCondition(s.ifCondition!, ctx) ?? false)),
      );
      String? stepRun(String needle) {
        for (final s in testJob.job.steps) {
          if ((s.run ?? '').contains(needle) &&
              (s.ifCondition == null ||
                  (evaluateCondition(s.ifCondition!, ctx) ?? false))) {
            return s.run;
          }
        }
        return null;
      }

      // The raw document: the plan does not resolve job-level expressions, so
      // the job cap is pinned here.
      final doc = loadYaml(
        File(p.join(root, '.github', 'workflows', 'reusable-dart.yml'))
            .readAsStringSync(),
      ) as Map<Object?, Object?>;
      final job =
          (doc['jobs'] as Map<Object?, Object?>)['test']
              as Map<Object?, Object?>;
      final call = (doc['on'] ?? doc[true]) as Map<Object?, Object?>;
      final inputs =
          (call['workflow_call'] as Map<Object?, Object?>)['inputs']
              as Map<Object?, Object?>;
      Object? inputDefault(String name) {
        final input = inputs[name];
        return input is Map ? input['default'] : null;
      }

      return <String, Object?>{
        'timeoutExpr': job['timeout-minutes'],
        'testTimeoutDefault': inputDefault('test-timeout'),
        'coverageMinDefault': inputDefault('coverage-min'),
        'boundTestTimeout': testJob.inputs['test-timeout'],
        'boundCoverageMin': testJob.inputs['coverage-min'],
        'coverage': runs('zci coverage'),
        'coverageRun': stepRun('zci coverage'),
        'coverageEnv': (job['steps'] as List<Object?>)
            .cast<Map<Object?, Object?>>()
            .firstWhere(
              (s) => (s['run'] as String? ?? '').contains('zci coverage'),
            )['env'],
        'plainTest': runs('dart test -j'),
      };
    }

    // The heavy full-call: a 300-minute cap and a 90% floor, one suite run.
    final heavy = await planFor({'test-timeout': '300', 'coverage-min': '90'});
    expect(
      heavy['timeoutExpr'],
      r'${{ inputs.test-timeout }}',
      reason: 'the test job cap is the test-timeout input',
    );
    expect(
      heavy['boundTestTimeout'],
      '300',
      reason: 'test-timeout: 300 is bound',
    );
    expect(
      heavy['coverage'],
      isTrue,
      reason: 'coverage-min: 90 runs the coverage gate',
    );
    expect(
      heavy['plainTest'],
      isFalse,
      reason: 'the coverage run replaces the plain suite — no double run',
    );
    expect(
      heavy['boundCoverageMin'],
      '90',
      reason: 'coverage-min: 90 is bound',
    );
    expect(
      heavy['coverageRun'],
      contains(r'--min "$INPUT_COVERAGE_MIN"'),
      reason: 'the coverage step expands the env-bound --min from the input',
    );
    expect(
      heavy['coverageRun'],
      contains(r'--test-concurrency "$INPUT_TEST_CONCURRENCY"'),
      reason: 'the coverage step expands the env-bound concurrency cap',
    );
    final coverageEnv = heavy['coverageEnv'] as Map<Object?, Object?>;
    expect(
      coverageEnv['INPUT_COVERAGE_MIN'],
      r'${{ inputs.coverage-min }}',
      reason: 'the floor input crosses into the step as an env value',
    );
    expect(
      coverageEnv['INPUT_TEST_CONCURRENCY'],
      r'${{ inputs.test-concurrency }}',
      reason: 'the concurrency input crosses into the step as an env value',
    );

    // The default caller: today's 20-minute cap and a plain suite, no floor.
    final defaults = await planFor(<String, String>{});
    expect(
      defaults['testTimeoutDefault'],
      20,
      reason: 'the default timeout is today’s 20',
    );
    expect(defaults['coverageMinDefault'], 0, reason: 'no floor by default');
    expect(
      defaults['boundTestTimeout'],
      '20',
      reason: 'the default is bound when omitted',
    );
    expect(defaults['coverage'], isFalse, reason: 'no floor by default');
    expect(
      defaults['plainTest'],
      isTrue,
      reason: 'the default runs the plain suite',
    );
  });

  test('reusable-dart.yml adds upload-coverage-artifact / coverage-artifact-name and uploads the coverage head (issue #376)', () {
    // Pins issue #376: the reusable test job gains an opt-in artifact upload so
    // a caller with its own floor keeps the single suite run and still hands a
    // PR mutation caller the coverage. Default off (existing behavior
    // unchanged); when on AND a floor is set, the job writes coverage/lcov.head
    // (`git rev-parse HEAD`) and uploads lcov.info + lcov.head under the named
    // artifact, SHA-pinned, if-no-files-found: error. Structure is asserted on
    // the raw document (the plan does not bind `with` expressions); the plan
    // checks gate activity on/off/no-floor.
    final doc = document('reusable-dart.yml');
    final call = ((doc['on'] ?? doc[true]) as Map)['workflow_call'] as Map;
    final inputs = call['inputs'] as Map<Object?, Object?>;

    // The new inputs, with the acceptance defaults.
    final uploadInput = inputs['upload-coverage-artifact'];
    expect(
      uploadInput,
      isNotNull,
      reason: 'upload-coverage-artifact input is missing',
    );
    expect(
      (uploadInput as Map)['type'],
      'boolean',
      reason: 'upload-coverage-artifact must be a boolean input',
    );
    expect(
      uploadInput['default'],
      isFalse,
      reason: 'upload-coverage-artifact must default to false',
    );

    final nameInput = inputs['coverage-artifact-name'];
    expect(
      nameInput,
      isNotNull,
      reason: 'coverage-artifact-name input is missing',
    );
    expect(
      (nameInput as Map)['type'],
      'string',
      reason: 'coverage-artifact-name must be a string input',
    );
    expect(
      nameInput['default'],
      'pr-coverage',
      reason: "coverage-artifact-name must default to 'pr-coverage'",
    );

    // The test job's raw steps.
    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final testJob = jobs['test'] as Map<Object?, Object?>;
    final steps = (testJob['steps'] as List<Object?>)
        .cast<Map<Object?, Object?>>();

    // The upload step: actions/upload-artifact pinned to a 40-hex sha, named
    // from coverage-artifact-name, if-no-files-found: error, uploading both
    // lcov.info and lcov.head, gated on the floor AND the opt-in.
    final uploadRaw = steps.firstWhere(
      (s) =>
          s['uses'] is String &&
          (s['uses'] as String).startsWith('actions/upload-artifact@'),
    );
    final uploadUses = uploadRaw['uses'] as String;
    expect(
      RegExp(r'^actions/upload-artifact@[0-9a-f]{40}$').hasMatch(uploadUses),
      isTrue,
      reason: 'actions/upload-artifact must be pinned to a 40-hex commit sha',
    );
    final uploadWith = uploadRaw['with'] as Map<Object?, Object?>;
    expect(
      uploadWith['name'],
      r'${{ inputs.coverage-artifact-name }}',
      reason: 'the upload name must be coverage-artifact-name',
    );
    expect(
      uploadWith['if-no-files-found'],
      'error',
      reason: 'the upload must set if-no-files-found: error',
    );
    final uploadPath = uploadWith['path'] is String
        ? uploadWith['path'] as String
        : (uploadWith['path'] as List).join('\n');
    expect(
      uploadPath,
      contains('coverage/lcov.info'),
      reason: 'the upload must include coverage/lcov.info',
    );
    expect(
      uploadPath,
      contains('coverage/lcov.head'),
      reason: 'the upload must include coverage/lcov.head',
    );
    final uploadIf = '${uploadRaw['if'] ?? ''}';
    expect(
      uploadIf,
      contains('upload-coverage-artifact'),
      reason: 'the upload must be gated on upload-coverage-artifact',
    );
    expect(
      uploadIf,
      contains("coverage-min != '0'"),
      reason: 'the upload must be gated on a non-zero coverage-min',
    );

    // The head write step: records the commit into coverage/lcov.head, gated
    // on the same floor + opt-in.
    final headRaw = steps.firstWhere(
      (s) =>
          s['run'] is String &&
          (s['run'] as String).contains('rev-parse HEAD') &&
          (s['run'] as String).contains('coverage/lcov.head'),
    );
    expect(
      (headRaw['run'] as String).trim(),
      contains('git rev-parse HEAD > coverage/lcov.head'),
      reason:
          'the head write must record the commit SHA into coverage/lcov.head',
    );
    final headIf = '${headRaw['if'] ?? ''}';
    expect(
      headIf,
      contains('upload-coverage-artifact'),
      reason: 'the head write must be gated on upload-coverage-artifact',
    );
    expect(
      headIf,
      contains("coverage-min != '0'"),
      reason: 'the head write must be gated on a non-zero coverage-min',
    );

    // Gate activity via the plan: on+floor runs both; off+floor and
    // on+no-floor run neither.
    bool stepActive(
      Map<String, String> withInputs,
      bool Function(CiStep) match,
    ) {
      final dir = Directory.systemTemp.createTempSync('zuraffa_ci_376_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final wf = Directory(p.join(dir.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(
        p.join(wf.path, 'reusable-dart.yml'),
      ).writeAsStringSync(File(path('reusable-dart.yml')).readAsStringSync());
      final withLines = withInputs.entries
          .map((e) => '      ${e.key}: ${e.value}')
          .join('\n');
      File(p.join(wf.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/reusable-dart.yml
    with:
$withLines''');
      final workflows = WorkflowLoader(dir.path).loadForEvent('pull_request');
      expect(workflows, hasLength(1), reason: 'the caller loads');
      final plan = PlanBuilder(includeMutationSweeps: false)
          .build(workflows)
          .single;
      final testJobPlan = plan.jobs.firstWhere(
        (j) => j.job.id.contains('test') && !j.job.id.contains('analyze'),
      );
      final ctx = ExpressionContext(
        repoRoot: Directory.current.path,
        runnerTemp: Directory.systemTemp.createTempSync('zci_ctx_'),
        inputs: testJobPlan.inputs,
      );
      return testJobPlan.job.steps.any(
        (s) =>
            match(s) &&
            (s.ifCondition == null ||
                (evaluateCondition(s.ifCondition!, ctx) ?? false)),
      );
    }

    // On + floor: the head write and the upload both run.
    expect(
      stepActive(<String, String>{
        'coverage-min': '90',
        'upload-coverage-artifact': 'true',
      }, (s) => s.isUploadArtifact),
      isTrue,
      reason: 'upload on + floor must upload',
    );
    expect(
      stepActive(
        <String, String>{
          'coverage-min': '90',
          'upload-coverage-artifact': 'true',
        },
        (s) =>
            (s.run ?? '').contains('rev-parse HEAD') &&
            (s.run ?? '').contains('coverage/lcov.head'),
      ),
      isTrue,
      reason: 'upload on + floor must write lcov.head',
    );

    // Off + floor: neither runs (default behavior unchanged).
    expect(
      stepActive(<String, String>{
        'coverage-min': '90',
        'upload-coverage-artifact': 'false',
      }, (s) => s.isUploadArtifact),
      isFalse,
      reason: 'upload off must not upload, even with a floor',
    );
    expect(
      stepActive(
        <String, String>{
          'coverage-min': '90',
          'upload-coverage-artifact': 'false',
        },
        (s) =>
            (s.run ?? '').contains('rev-parse HEAD') &&
            (s.run ?? '').contains('coverage/lcov.head'),
      ),
      isFalse,
      reason: 'upload off must not write lcov.head',
    );

    // On + no floor: the plain suite runs, neither writes nor uploads.
    expect(
      stepActive(<String, String>{
        'coverage-min': '0',
        'upload-coverage-artifact': 'true',
      }, (s) => s.isUploadArtifact),
      isFalse,
      reason: 'upload on with coverage-min 0 must not upload (no floor)',
    );
    expect(
      stepActive(
        <String, String>{
          'coverage-min': '0',
          'upload-coverage-artifact': 'true',
        },
        (s) =>
            (s.run ?? '').contains('rev-parse HEAD') &&
            (s.run ?? '').contains('coverage/lcov.head'),
      ),
      isFalse,
      reason: 'upload on with coverage-min 0 must not write lcov.head',
    );
  });

  test(
    'the flutter analyze and test jobs carry the 60-minute budget (issue #287)',
    () {
      // Pins issue #287: the engine derives a job's per-step ceiling from its
      // `timeout-minutes` (JobBudget.boundStepTimeout = min(remaining, ceiling)
      // in lib/src/runner/job_budget.dart), so the analyze/test job cap IS the
      // per-step cap. ci__analyze was killed at 1796s against the old 30-minute
      // cap (1800s); the jobs raise it to 60 (3600s) so a heavy step on a
      // loaded host finishes inside the job budget.
      final doc = document('reusable-flutter.yml');
      final jobs = doc['jobs'] as Map<Object?, Object?>;

      for (final id in ['analyze', 'test']) {
        final job = jobs[id] as Map<Object?, Object?>;
        expect(
          job['timeout-minutes'],
          60,
          reason: '$id job timeout-minutes should be 60 (issue #287)',
        );
      }
    },
  );

  test('the ci.yml test job carries the 60-minute budget (issue #383)', () {
    // Pins issue #383: the full-coverage step (check_coverage.sh over the
    // whole suite) was SIGTERM'd at the 20-minute ci.yml test-job cap under
    // 4-way agent load on a 2-core host. The cap must sit above the
    // full-suite runtime under load; 60 follows the issue #287 precedent
    // (reusable-flutter analyze/test raised 30→60 for the same failure).
    final ci = document('ci.yml');
    final jobs = ci['jobs'] as Map<Object?, Object?>;
    final test = jobs['test'] as Map<Object?, Object?>;
    expect(
      test['timeout-minutes'],
      60,
      reason: 'ci.yml test job timeout-minutes should be 60 (issue #383)',
    );
  });

  test('the ci.yml dogfood job carries the 35-minute budget (issue #410)', () {
    // Pins issue #410: the dogfood job (self-dogfood, re-runs analyze/test via
    // scripts/local_ci.sh --job analyze --job test) was SIGTERM'd by its own
    // 20-minute cap — its ~29m coverage step was killed at 19m45s under host
    // load with zero test failures. The cap must sit above the full-suite
    // runtime under load; 35 is the issue's explicit value (the test job's
    // 60 came from #383 and stays separate).
    final ci = document('ci.yml');
    final jobs = ci['jobs'] as Map<Object?, Object?>;
    final dogfood = jobs['dogfood'] as Map<Object?, Object?>;
    expect(
      dogfood['timeout-minutes'],
      35,
      reason: 'ci.yml dogfood job timeout-minutes should be 35 (issue #410)',
    );
  });

  test('the federated manifest job excludes generated *.zorphy.dart from its format gate', () {
    // Issue #249: the blanket `dart format --set-exit-if-changed .` is red on a
    // committed generated `*.zorphy.dart` — the zorphy emitter emits them
    // unformatted, regeneration via build_runner is a verified no-op, and
    // hand-editing generated code is forbidden. The gate must cover every
    // hand-written .dart and skip the generated ones, mirroring zuraffa_ui's
    // own format job.
    final doc = document('reusable-federated-plugin.yml');
    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final manifest = jobs['manifest'] as Map<Object?, Object?>;
    final steps = (manifest['steps'] as List<Object?>)
        .cast<Map<Object?, Object?>>();
    final formatStep = steps.firstWhere(
      (step) =>
          step['run'] is String &&
          (step['run'] as String).contains('dart format'),
    );
    final run = formatStep['run'] as String;

    // Not the bare blanket over the whole workspace (the reported red)...
    expect(
      run,
      isNot('dart format --set-exit-if-changed .'),
      reason: 'the manifest job must not blanket-format the workspace',
    );
    // ...it must exclude the generated *.zorphy.dart files.
    expect(
      run,
      contains('zorphy'),
      reason: 'the format gate must exclude generated *.zorphy.dart',
    );
    // ...it formats the tracked file list, never a bare directory target:
    // a trailing `.` would re-include the generated *.zorphy.dart and
    // restore the reported red (review nitpick 2).
    expect(
      run,
      contains('git ls-files'),
      reason: 'the format gate must format the tracked file list, not the workspace',
    );
    expect(
      RegExp(r'(^|\s)\.(\s|$)').hasMatch(run),
      isFalse,
      reason: 'the format gate must not pass a bare directory target to dart format',
    );
  });

  test('the federated workflow passes file-length-roots (default packages/*/lib) to file-length-check', () {
    // Issue #303: in a federated plugin workspace the members live under
    // packages/*/lib, not a root lib/, so the step must pass --roots or
    // file-length-check exits 2 (root "lib" does not exist) or silently
    // skips the members.
    final doc = document('reusable-federated-plugin.yml');
    final call =
        ((doc['on'] ?? doc[true]) as Map)['workflow_call']
            as Map<Object?, Object?>;
    final inputs = call['inputs'] as Map<Object?, Object?>;

    // The new input: a string defaulting to packages/*/lib.
    final rootsInput = inputs['file-length-roots'];
    expect(rootsInput, isNotNull, reason: 'file-length-roots input is missing');
    final rootsDef = rootsInput as Map<Object?, Object?>;
    expect(
      rootsDef['type'],
      'string',
      reason: 'file-length-roots must be a string input',
    );
    expect(
      rootsDef['default'],
      'packages/*/lib',
      reason: 'file-length-roots must default to packages/*/lib',
    );

    // The file-length-check step forwards it, still with --max-lines.
    final jobs = doc['jobs'] as Map<Object?, Object?>;
    final manifest = jobs['manifest'] as Map<Object?, Object?>;
    final steps = (manifest['steps'] as List<Object?>)
        .cast<Map<Object?, Object?>>();
    final step = steps.firstWhere(
      (s) => s['name'] == 'file-length-check (600-LOC ceiling)',
    );
    final run = step['run'] as String;
    expect(
      run,
      contains(r'--roots "$INPUT_FILE_LENGTH_ROOTS"'),
      reason: 'the file-length-check step expands the env-bound --roots',
    );
    expect(
      run,
      contains('--max-lines'),
      reason: 'the file-length-check step must still pass --max-lines',
    );
    final env = step['env'] as Map<Object?, Object?>;
    expect(
      env['INPUT_FILE_LENGTH_ROOTS'],
      r'${{ inputs.file-length-roots }}',
      reason: 'the roots input crosses into the step as an env value',
    );

    // And it still expands cleanly when called with the new input bound.
    final dir = Directory.systemTemp.createTempSync('zuraffa_ci_flr_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final wf = Directory(p.join(dir.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(wf.path, 'reusable-federated-plugin.yml')).writeAsStringSync(
      File(path('reusable-federated-plugin.yml')).readAsStringSync(),
    );
    File(p.join(wf.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/reusable-federated-plugin.yml
    with:
      file-length-roots: "packages/*/lib"
''');
    final loaded = WorkflowLoader(dir.path).loadForEvent('pull_request');
    expect(loaded, hasLength(1), reason: 'the caller loads');
    final plan = PlanBuilder(includeMutationSweeps: false).build(loaded).single;
    expect(
      plan.jobs,
      isNotEmpty,
      reason: 'the federated workflow expands into jobs',
    );
  });

  test('the proof step ternary expands for every manifest profile', () {
    // reusable-dart.yml:150 / reusable-flutter.yml:107:
    //   dart run zuraffa_ci:zci proof-check
    //   ${{ inputs.manifest-profile == 'app' && '--app .' || '' }}
    for (final entry in <MapEntry<String, List<String>>>[
      MapEntry<String, List<String>>('reusable-dart.yml', <String>[
        'app',
        'kernel',
      ]),
      MapEntry<String, List<String>>('reusable-flutter.yml', <String>[
        'app',
        'ecosystem-flutter',
      ]),
    ]) {
      for (final profile in entry.value) {
        final dir = Directory.systemTemp.createTempSync('zuraffa_ci_proof_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final wf = Directory(p.join(dir.path, '.github', 'workflows'))
          ..createSync(recursive: true);
        File(p.join(wf.path, entry.key))
            .writeAsStringSync(File(path(entry.key)).readAsStringSync());
        File(p.join(wf.path, 'caller.yml')).writeAsStringSync('''
name: caller
on:
  pull_request:
permissions:
  contents: read
jobs:
  ci:
    uses: ./.github/workflows/${entry.key}
    with:
      manifest-profile: $profile
''');
        final workflows = WorkflowLoader(dir.path).loadForEvent('pull_request');
        expect(workflows, hasLength(1), reason: entry.key);
        final plan = PlanBuilder(includeMutationSweeps: false)
            .build(workflows)
            .single;
        // The proof step lives in its own job (`ci__proof`), so find the job
        // that carries it rather than assuming the `test` job.
        final proofJob = plan.jobs.firstWhere(
          (job) =>
              job.job.steps.any((s) => (s.run ?? '').contains('proof-check')),
        );
        final ctx = ExpressionContext(
          repoRoot: dir.path,
          runnerTemp: Directory(p.join(dir.path, 'tmp'))..createSync(),
          inputs: proofJob.inputs,
        );
        final proof = proofJob.job.steps.firstWhere(
          (s) => (s.run ?? '').contains('proof-check'),
        );
        // The profile crosses into the step as an env value, and the shell
        // `case` maps it to the arguments — no input lands inline in run:.
        final envValue = proof.env['INPUT_MANIFEST_PROFILE'];
        expect(envValue, isNotNull, reason: entry.key);
        expect(
          ctx.expand(envValue!),
          profile,
          reason: '${entry.key}: the env value resolves to the caller profile',
        );
        final script = proof.run!;
        expect(script, contains('proof-check'), reason: entry.key);
        if (profile == 'app') {
          expect(
            script,
            contains('app) set -- --app . ;;'),
            reason: '${entry.key} manifest-profile=app must pass --app .',
          );
        } else {
          expect(
            script,
            contains('*) set -- ;;'),
            reason:
                '${entry.key} manifest-profile=$profile must fall through to '
                'no extra arguments — only the app case arms --app',
          );
        }
      }
    }
  });

  test('the proof gate pins zuraffa_codegen 8.0.0-dev.70 and no stale 66', () {
    // Pins issue #334: the three reusable proof workflows activate the
    // zuraffa_codegen the fleet resolves (8.0.0-dev.70). The old pin
    // (8.0.0-dev.66) must be gone from all three, and each must carry the
    // exact activate string with the new version.
    for (final file in const [
      'reusable-dart.yml',
      'reusable-federated-plugin.yml',
      'reusable-flutter.yml',
    ]) {
      final text = File(path(file)).readAsStringSync();
      expect(
        text,
        contains('dart pub global activate zuraffa_codegen 8.0.0-dev.70'),
        reason: '$file must activate zuraffa_codegen 8.0.0-dev.70',
      );
      expect(
        text,
        isNot(contains('8.0.0-dev.66')),
        reason: '$file must not carry the stale 8.0.0-dev.66 pin',
      );
    }
  });

  // `enforce-latest` (issue #429): a caller on the fleet's dev train asks the
  // analyze job to hold every `zuraffa_*` caret against the registry's latest
  // after `dart pub get`, so a PR cannot merge carrying a stale fleet caret.
  // Default false: every existing caller stays byte-identical.
  group('reusable-dart: enforce-latest', () {
    Map<Object?, Object?> analyzeJob() =>
        (document('reusable-dart.yml')['jobs']
                as Map<Object?, Object?>)['analyze']
            as Map<Object?, Object?>;

    List<Map<Object?, Object?>> analyzeSteps() =>
        (analyzeJob()['steps'] as List<Object?>).cast<Map<Object?, Object?>>();

    test('is a boolean input defaulting to false', () {
      final doc = document('reusable-dart.yml');
      final call = (doc['on'] ?? doc[true]) as Map<Object?, Object?>;
      final inputs =
          (call['workflow_call'] as Map<Object?, Object?>)['inputs']
              as Map<Object?, Object?>;
      final input = inputs['enforce-latest'] as Map<Object?, Object?>;

      expect(input['type'], 'boolean');
      expect(input['default'], false);
      expect(
        (input['description'] as String).toLowerCase(),
        contains('zci deps check'),
      );
    });

    test('the analyze job has a deps-check step gated on the input', () {
      final steps = analyzeSteps();
      final index = steps.indexWhere(
        (step) => (step['run'] as String? ?? '').contains('zci deps check'),
      );
      expect(index, greaterThan(0), reason: 'the step must exist');
      final step = steps[index];
      // The dual form is the convention: real GitHub compares the boolean,
      // the local plan stringifies workflow_call inputs (see the coverage
      // artifact gate above).
      expect(
        step['if'],
        "inputs.enforce-latest == true || inputs.enforce-latest == 'true'",
      );
      expect(step['name'], 'deps check (fleet carets at latest)');
    });

    test('the step runs after dart pub get and before dart analyze', () {
      final steps = analyzeSteps();
      int indexOf(String needle) => steps.indexWhere(
        (step) => (step['run'] as String? ?? '').contains(needle),
      );
      final pubGet = indexOf('dart pub get');
      final deps = indexOf('zci deps check');
      final analyze = indexOf('dart analyze --fatal-infos');
      expect(pubGet, greaterThanOrEqualTo(0));
      expect(deps, greaterThan(pubGet));
      expect(analyze, greaterThan(deps));
    });
  });
}

/// Every `uses:` value in a parsed workflow document, at any depth.
Iterable<String> _uses(Object? node) sync* {
  if (node is Map) {
    for (final entry in node.entries) {
      if (entry.key == 'uses' && entry.value is String) {
        yield entry.value as String;
      }
      yield* _uses(entry.value);
    }
  } else if (node is List) {
    for (final item in node) {
      yield* _uses(item);
    }
  }
}

String _yamlScalar(Object? value) {
  if (value is String) return "'${value.replaceAll("'", "''")}'";
  return '$value';
}

/// The package root, resolved from the package URI rather than the process
/// working directory (which concurrent suites may point elsewhere).
Future<String> _packageRoot() async {
  final resolved = await Isolate.resolvePackageUri(
    Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
  );
  return Directory(resolved!.toFilePath()).parent.parent.path;
}
