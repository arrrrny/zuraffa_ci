import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'harness.dart';

/// Runs REQ-01 through REQ-06.
Future<void> runReq01To06(ExampleHarness harness, String repoRoot) async {
  await _req01VersionAndTuning(harness, repoRoot);
  await _req02ModelAndExpression(harness);
  await _req03WorkflowLoaderAndPlan(harness);
  _req04SecretsAndMasking(harness);
  await _req05RunnerArtifactsAndCleanup(harness);
  await _req06ProgressAndReporting(harness);
}

Future<void> _req01VersionAndTuning(
  ExampleHarness harness,
  String repoRoot,
) async {
  final pubspec = loadYaml(
    File(p.join(repoRoot, 'pubspec.yaml')).readAsStringSync(),
  ) as YamlMap;
  final expectedName = pubspec['name'] as String;
  final expectedVersion = pubspec['version'] as String;

  checkEq(packageName, expectedName, 'packageName');
  checkEq(packageVersion, expectedVersion, 'packageVersion');
  check(
    engineVersionLine.contains(packageName) &&
        engineVersionLine.contains(packageVersion),
    'engineVersionLine must contain name and version: $engineVersionLine',
  );

  final par = optimalParallelism(
    cores: 12,
    memoryBytes: 16 * 1024 * 1024 * 1024,
    testConcurrency: 2,
  );
  check(par >= 1 && par <= 5, 'optimalParallelism(12c, 16GB, -j 2) = $par');
  checkEq(
    optimalParallelism(cores: 1, memoryBytes: 1),
    1,
    'optimalParallelism floor',
  );
  checkEq(
    optimalParallelism(
      cores: 5,
      memoryBytes: 64 * 1024 * 1024 * 1024,
      testConcurrency: 0,
    ),
    4,
    'optimalParallelism clamps testConcurrency=0 to 1',
  );

  checkEq(parseDurationSeconds('5m'), 300, 'parseDurationSeconds(5m)');
  checkEq(parseDurationSeconds('30s'), 30, 'parseDurationSeconds(30s)');
  checkEq(
    parseDurationSeconds('not-a-duration'),
    null,
    'parseDurationSeconds invalid',
  );

  await withTempDir('zci_ex_req01_', (dir) async {
    final disk = freeDiskMb(dir.path);
    check(disk == null || disk > 0, 'freeDiskMb returned $disk');
  });
  final mem = totalMemoryBytes();
  check(mem == null || mem > 0, 'totalMemoryBytes returned $mem');

  harness.pass('REQ-01', 'Version, Engine Identity & Tuning');
}

Future<void> _req02ModelAndExpression(ExampleHarness harness) async {
  await withTempDir('zci_ex_req02_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', 'name: demo\n');
    final step = CiStep(
      name: 'Run tests',
      id: 'test_step',
      run: 'echo \${{ env.GREETING }}',
      ifCondition: "secrets.API_TOKEN != ''",
      env: const <String, String>{'STEP_FLAG': '1'},
    );
    final job = CiJob(
      id: 'verify',
      name: 'Verify',
      needs: const <String>['prep'],
      matrix: const <String, List<String>>{
        'os': <String>['ubuntu-latest'],
      },
      steps: <CiStep>[step],
      env: const <String, String>{'GREETING': 'hello'},
      outputs: const <String, String>{'ver': '1'},
    );
    final workflow = CiWorkflow(
      file: 'ci.yml',
      name: 'CI',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'verify': job},
    );
    check(workflow.runsOnPullRequest, 'workflow runs on pull_request');
    check(job.isParameterised, 'job with matrix is parameterised');
    check(step.isRunnable, 'run step is runnable');

    final ctx = ExpressionContext(
      repoRoot: dir.path,
      runnerTemp: dir,
      baseBranch: 'master',
      headBranch: 'feat/demo',
      eventName: 'pull_request',
      workflowFile: 'ci.yml',
      matrix: const <String, String>{'sdk': 'stable'},
      env: const <String, String>{'GREETING': 'hello'},
      secrets: const <String, String>{'API_TOKEN': 'tok-12345'},
      inputs: const <String, String>{'profile': 'kernel'},
      vars: const <String, String>{'MODE': 'fast'},
      needsOutputs: const <String, Map<String, String>>{
        'prep': <String, String>{'sha': 'abc123'},
      },
      stepsOutputs: const <String, Map<String, String>>{
        'meta': <String, String>{'tag': 'v1'},
      },
    );

    checkEq(
      ctx.expand(
        '\${{ matrix.sdk }}|\${{ env.GREETING }}|\${{ secrets.API_TOKEN }}|'
        '\${{ inputs.profile }}|\${{ vars.MODE }}|\${{ github.event_name }}|'
        '\${{ needs.prep.outputs.sha }}|\${{ steps.meta.outputs.tag }}',
      ),
      'stable|hello|tok-12345|kernel|fast|pull_request|abc123|v1',
      'ExpressionContext.expand',
    );
    checkEq(ctx.expand('\${{ secrets.MISSING }}'), '', 'unset secret is empty');
    checkEq(
      evaluateCondition("secrets.API_TOKEN != '' && vars.MODE == 'fast'", ctx),
      true,
      'evaluateCondition true',
    );
    checkEq(
      evaluateCondition("secrets.MISSING != ''", ctx),
      false,
      'evaluateCondition false',
    );
    checkEq(
      evaluateCondition('github.event.pull_request.unknown_field == 1', ctx),
      null,
      'evaluateCondition unknown context returns null',
    );

    checkThrows<UnsupportedExpression>(
      () => ctx.expand('\${{ github.event.pull_request.unknown_field }}'),
      'unsupported github event field throws',
    );
    final cfgErr = checkThrows<CiConfigError>(
      () => throw CiConfigError('bad config'),
      'CiConfigError preserves message',
    );
    checkEq(cfgErr.message, 'bad config', 'CiConfigError.message');
  });

  harness.pass('REQ-02', 'Workflow Model & Expression Context');
}

Future<void> _req03WorkflowLoaderAndPlan(ExampleHarness harness) async {
  await withTempDir('zci_ex_req03_', (dir) async {
    writeFile(dir.path, '.github/workflows/reusable.yml', '''
name: Reusable
on:
  workflow_call:
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: echo reused
''');
    writeFile(dir.path, '.github/workflows/ci.yml', '''
name: CI
on: [pull_request]
jobs:
  matrix_job:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [ubuntu-latest, macos-latest]
        dart: [stable, beta]
        exclude:
          - os: macos-latest
            dart: beta
        include:
          - os: ubuntu-latest
            dart: stable
            extra: yes
    steps:
      - run: echo matrix
  called:
    needs: matrix_job
    uses: ./.github/workflows/reusable.yml
  remote_missing:
    uses: arrrrny/missing/.github/workflows/none.yml@0123456789abcdef0123456789abcdef01234567
  mut_changed:
    runs-on: ubuntu-latest
    steps:
      - run: dart run zuraffa_mutation_gate:zmutation_gate --changed-only
  mut_full:
    runs-on: ubuntu-latest
    steps:
      - run: dart run zuraffa_mutation_gate:zmutation_gate --run mutation-scope.xml
''');

    final loader = WorkflowLoader(dir.path);
    final workflows = loader.loadPullRequestWorkflows();
    checkEq(workflows.length, 1, 'loaded pull_request workflow count');
    final wf = workflows.single;
    check(wf.jobs.containsKey('called__check'), 'local reusable job inlined');
    final calleeJob = wf.jobs['called__check']!;
    check(
      calleeJob.secrets != null &&
          calleeJob.secrets!.isEmpty &&
          !calleeJob.inheritsSecrets,
      'caller without secrets: must isolate callee secrets',
    );
    check(
      wf.jobs['remote_missing']?.unresolvedReusableWorkflow != null,
      'remote missing workflow retained as unresolved',
    );

    final builder = PlanBuilder(includeMutationSweeps: false, hostOs: 'linux');
    final List<WorkflowPlan> plans = builder.build(workflows);
    checkEq(plans.length, 1, 'built plan count');
    final List<PlannedJob> jobs = plans.single.jobs;
    final matrixJobs = jobs.where((j) => j.job.id == 'matrix_job').toList();
    checkEq(matrixJobs.length, 3, 'matrix cartesian minus exclude');
    check(
      matrixJobs.any((j) => j.matrix['extra'] == 'yes'),
      'matrix include merged',
    );
    check(
      jobs.indexWhere((j) => j.job.id == 'called__check') >
          jobs.indexWhere((j) => j.job.id == 'matrix_job'),
      'reusable job ordered after needs',
    );
    check(
      plans.single.notes.any((n) => n.contains('remote_missing')),
      'plan notes mention skipped remote workflow',
    );

    checkEq(
      mutationScopeOf(wf.jobs['matrix_job']!),
      MutationScope.none,
      'non-mutation job scope',
    );
    checkEq(
      mutationScopeOf(wf.jobs['mut_changed']!),
      MutationScope.changed,
      'changed-only mutation job scope',
    );
    checkEq(
      mutationScopeOf(wf.jobs['mut_full']!),
      MutationScope.full,
      'full mutation job scope',
    );
  });

  // Cycle detection raises CiConfigError.
  await withTempDir('zci_ex_req03_cycle_', (dir) async {
    writeFile(dir.path, '.github/workflows/a.yml', '''
name: A
on: [pull_request]
jobs:
  call_b:
    uses: ./.github/workflows/b.yml
''');
    writeFile(dir.path, '.github/workflows/b.yml', '''
name: B
on:
  workflow_call:
jobs:
  call_a:
    uses: ./.github/workflows/a.yml
''');
    checkThrows<CiConfigError>(
      () => WorkflowLoader(dir.path).loadPullRequestWorkflows(),
      'workflow cycle throws CiConfigError',
    );
  });

  // Nesting depth > 5 raises CiConfigError.
  await withTempDir('zci_ex_req03_depth_', (dir) async {
    for (var i = 0; i <= 6; i++) {
      final body = i == 6
          ? '''
name: W$i
on:
  workflow_call:
jobs:
  leaf:
    runs-on: ubuntu-latest
    steps:
      - run: echo leaf
'''
          : '''
name: W$i
on: ${i == 0 ? '[pull_request]' : '{workflow_call: {}}'}
jobs:
  next:
    uses: ./.github/workflows/w${i + 1}.yml
''';
      writeFile(dir.path, '.github/workflows/w$i.yml', body);
    }
    checkThrows<CiConfigError>(
      () => WorkflowLoader(dir.path).loadPullRequestWorkflows(),
      'workflow nesting > 5 throws CiConfigError',
    );
  });

  harness.pass('REQ-03', 'Workflow Loading & Plan Expansion');
}

void _req04SecretsAndMasking(ExampleHarness harness) {
  final multiLine = 'line-alpha-1234\nline-beta-5678';
  final token = 'tok/secret value+99';
  final resolved = resolveSecrets(<String, String>{
    'LOCAL_CI_SECRETS': jsonEncode(<String, String>{
      'API_TOKEN': 'json-old',
      'MULTI_KEY': multiLine,
    }),
    'LOCAL_CI_SECRET_API_TOKEN': token,
  });
  checkEq(resolved['API_TOKEN'], token, 'prefixed secret overrides JSON');
  checkEq(resolved['MULTI_KEY'], multiLine, 'JSON multi-line secret loaded');

  // Fail-closed contract (PR #350 / issue #331): malformed LOCAL_CI_SECRETS
  // JSON throws FormatException instead of being ignored.
  checkThrows<FormatException>(
    () =>
        resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '{not-valid-json'}),
    'malformed LOCAL_CI_SECRETS throws FormatException',
  );
  // A valid JSON non-object (e.g. an array) also throws FormatException.
  checkThrows<FormatException>(
    () => resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '[]'}),
    'non-object LOCAL_CI_SECRETS throws FormatException',
  );

  final masker = SecretMasker(<String>[token, multiLine, '', '   ']);
  check(masker.hasSecrets, 'masker has active needles');
  final rawOut =
      'ok prefix $token middle '
      '${base64.encode(utf8.encode(token))} '
      '${Uri.encodeComponent(token)} '
      'line-alpha-1234 line-beta-5678 ok suffix';
  final masked = masker.mask(rawOut);
  check(!masked.contains(token), 'raw secret masked');
  check(
    !masked.contains(base64.encode(utf8.encode(token))),
    'base64 secret masked',
  );
  check(
    !masked.contains(Uri.encodeComponent(token)),
    'url-encoded secret masked',
  );
  check(!masked.contains('line-alpha-1234'), 'first line masked');
  check(!masked.contains('line-beta-5678'), 'second line masked');
  check(
    masked.contains('ok prefix') && masked.contains('ok suffix'),
    'non-secret intact',
  );

  final emptyMasker = SecretMasker(<String>['', '   ']);
  checkEq(emptyMasker.mask('plain text'), 'plain text', 'empty secret no-op');

  harness.pass('REQ-04', 'Secrets Resolution & Output Masking');
}

Future<void> _req05RunnerArtifactsAndCleanup(ExampleHarness harness) async {
  await withTempDir('zci_ex_req05_', (dir) async {
    final repo = Directory(p.join(dir.path, 'repo'))..createSync();
    final temp = Directory(p.join(dir.path, 'tmp'))..createSync();
    final artifactRoot = Directory(p.join(dir.path, 'artifacts'));

    writeFile(repo.path, 'README.md', 'demo\n');
    writeFile(repo.path, '.github/workflows/ci.yml', '''
name: CI
on: [pull_request]
jobs:
  build:
    runs-on: ${Platform.operatingSystem == 'macos' ? 'macos-latest' : 'ubuntu-latest'}
    steps:
      - name: Emit secret and stage file
        run: |
          echo "leaked=\${{ secrets.DEMO_TOK }}"
          mkdir -p out
          echo "payload" > out/report.txt
      - name: Upload
        uses: actions/upload-artifact@v4
        with:
          name: report-art
          path: out/report.txt
      - name: Clean cache guarded
        run: flutter clean
  consume:
    needs: build
    runs-on: ${Platform.operatingSystem == 'macos' ? 'macos-latest' : 'ubuntu-latest'}
    steps:
      - name: Download
        uses: actions/download-artifact@v4
        with:
          name: report-art
          path: restored
      - name: Verify
        run: test -f restored/report.txt
''');
    initGitRepo(repo.path);

    const secret = 'demo-super-secret-value';
    final emitted = <String>[];
    final runner = LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: temp,
      verbose: true,
      secrets: const <String, String>{'DEMO_TOK': secret},
      onEvent: emitted.add,
    );
    final plan = PlanBuilder(includeMutationSweeps: false)
        .build(WorkflowLoader(repo.path).loadPullRequestWorkflows())
        .single;
    final List<JobResult> results = await runner.runPlan(plan);
    checkEq(results.length, 2, 'ran build and consume jobs');
    check(results.every((r) => !r.failed), 'passing workflow succeeded');
    final List<StepResult> buildSteps = results.first.steps;
    check(
      buildSteps.first.output.any((l) => l.contains('***')),
      'step output masked secret',
    );
    check(
      buildSteps.every((s) => !s.output.join('\n').contains(secret)),
      'secret never leaked in StepResult output',
    );
    check(
      emitted.any((l) => l.contains('SKIPPED-DESTRUCTIVE-CACHE-CMD')),
      'flutter clean intercepted without --allow-clean',
    );

    // Direct LocalArtifactStore verification.
    final store = LocalArtifactStore(artifactRoot);
    writeFile(repo.path, 'stage/data.txt', 'hello-artifact\n');
    final staged = store.upload(
      name: 'direct-art',
      paths: const <String>['stage/data.txt'],
      repoRoot: repo.path,
    );
    checkEq(staged.length, 1, 'LocalArtifactStore.upload staged 1 file');
    final restored = store.download(
      repoRoot: repo.path,
      destination: 'unpacked',
      name: 'direct-art',
    );
    checkEq(restored.single, 'direct-art', 'LocalArtifactStore.download');
    checkEq(
      File(p.join(repo.path, 'unpacked', 'data.txt')).readAsStringSync(),
      'hello-artifact\n',
      'restored artifact content',
    );

    // Failing step stops dependent job.
    writeFile(repo.path, '.github/workflows/fail.yml', '''
name: Fail
on: [pull_request]
jobs:
  first:
    runs-on: ${Platform.operatingSystem == 'macos' ? 'macos-latest' : 'ubuntu-latest'}
    steps:
      - name: Boom
        run: exit 7
  second:
    needs: first
    runs-on: ${Platform.operatingSystem == 'macos' ? 'macos-latest' : 'ubuntu-latest'}
    steps:
      - name: Should skip
        run: echo nope
''');
    final failWf = WorkflowLoader(repo.path)
        .loadPullRequestWorkflows()
        .firstWhere((w) => w.file == 'fail.yml');
    final failPlan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(failWf);
    final failResults = await runner.runPlan(failPlan);
    checkEq(failResults.length, 1, 'dependent job skipped after failure');
    check(failResults.single.failed, 'failing job marked failed');

    // JobWorktrees + JobWorkspace + uncommitted check.
    final worktrees = JobWorktrees(repoRoot: repo.path, runnerTemp: temp);
    check(
      worktrees.hasUncommittedChanges,
      'dirty temp repo detected by JobWorktrees.hasUncommittedChanges',
    );
    final wtPath = worktrees.checkout('verify', workflowFile: 'ci.yml');
    check(
      wtPath != null && Directory(wtPath).existsSync(),
      'worktree checked out',
    );
    final ws = JobWorkspace(
      root: wtPath!,
      temp: temp,
      emit: (_) {},
      worktree: Directory(wtPath),
    );
    check(ws.worktree!.existsSync(), 'JobWorkspace exposes worktree');
    worktrees.dispose();
    check(!Directory(wtPath).existsSync(), 'worktree removed on dispose');

    // CleanupRegistry runs callbacks newest-first.
    final registry = CleanupRegistry();
    final order = <String>[];
    registry.register(() => order.add('first'));
    registry.register(() => order.add('second'));
    check(registry.hasCallbacks, 'CleanupRegistry.hasCallbacks');
    await registry.runCleanup();
    checkEq(order.join(','), 'second,first', 'CleanupRegistry LIFO order');
    check(!registry.hasCallbacks, 'CleanupRegistry cleared after runCleanup');
  });

  harness.pass('REQ-05', 'Job Execution, Artifacts & Cleanup');
}

Future<void> _req06ProgressAndReporting(ExampleHarness harness) async {
  await withTempDir('zci_ex_req06_', (dir) async {
    final snapshot = p.join(dir.path, 'progress.json');
    final events = <ProgressEvent>[];
    var ticks = 0;
    final runProgress = RunProgress(
      emit: events.add,
      snapshotPath: snapshot,
      clock: () => Duration(milliseconds: ticks++ * 100),
      minInterval: Duration.zero,
    );
    runProgress.start(jobs: 1);
    runProgress.jobStarted('verify', steps: 1);
    runProgress.stepStarted('verify', 'Test');
    runProgress.stepFinished('verify', 'Test', passed: true);
    runProgress.jobSettled(outcome: 'done');
    runProgress.end(0);

    final kinds = events.map((e) => e.kind).toSet();
    check(
      kinds.contains(ProgressKind.start) &&
          kinds.contains(ProgressKind.progress) &&
          kinds.contains(ProgressKind.end),
      'ProgressKind start/progress/end recorded',
    );
    final decodedSnap =
        jsonDecode(File(snapshot).readAsStringSync()) as Map<Object?, Object?>;
    checkEq(decodedSnap['event'], 'end', 'snapshot records terminal end event');
    final tmpSidecars = dir
        .listSync()
        .where((e) => e.path.endsWith('.tmp'))
        .toList();
    check(tmpSidecars.isEmpty, 'no .tmp sidecar left by RunProgress');

    final job = CiJob(
      id: 'analyze',
      name: 'Analyze',
      needs: const <String>[],
      matrix: const <String, List<String>>{},
      steps: <CiStep>[CiStep(name: 'analyze', run: 'dart analyze')],
    );
    final wf = CiWorkflow(
      file: 'ci.yml',
      name: 'CI',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'analyze': job},
    );
    final omitted = CiWorkflow(
      file: 'release.yml',
      name: 'Release',
      triggers: const <String>['push'],
      jobs: const <String, CiJob>{},
    );
    final plans = PlanBuilder(includeMutationSweeps: false)
        .build(<CiWorkflow>[wf]);
    final results = <JobResult>[
      JobResult(
        workflowFile: 'ci.yml',
        jobId: 'analyze',
        matrix: const <String, String>{},
        steps: <StepResult>[
          StepResult(name: 'analyze', seconds: 1.2, exitCode: 0),
        ],
        notes: const <String>[],
        seconds: 1.2,
      ),
    ];

    final planText = renderPlan(plans);
    final resultText = renderResults(results);
    final jsonText = renderJson(
      repoRoot: dir.path,
      results: results,
      plans: plans,
    );
    final scopeText = renderScopeNotice(<CiWorkflow>[wf, omitted], plans);

    check(planText.contains('analyze'), 'renderPlan names job');
    check(resultText.contains('PASS'), 'renderResults shows verdict');
    final report = jsonDecode(jsonText) as Map<Object?, Object?>;
    checkEq(
      report['engine'],
      packageVersion,
      'renderJson engine matches version',
    );
    checkEq(report['passed'], true, 'renderJson passed true');
    check(scopeText.contains('release.yml'), 'renderScopeNotice names omitted');
    checkEq(formatSeconds(12.44), '12.4s', 'formatSeconds sub-minute');
    checkEq(formatSeconds(185), '3m05s', 'formatSeconds multi-minute');
  });

  harness.pass('REQ-06', 'Progress Events & Reporting');
}
