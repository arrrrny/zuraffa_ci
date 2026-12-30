import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A workflow whose steps are all fast shell commands, so the runner's real
/// behaviour (working directory, outputs, step conditions) is measured without
/// spending minutes.
const String _workflow = '''
name: runner fixture
on:
  pull_request:
env:
  GLOBAL_FLAG: on
jobs:
  producer:
    runs-on: ubuntu-latest
    outputs:
      verdict: \${{ steps.write.outputs.verdict }}
    steps:
      - name: write an output
        id: write
        run: echo "verdict=ok" >> "\$GITHUB_OUTPUT"
  consumer:
    needs: producer
    runs-on: ubuntu-latest
    steps:
      - name: read the upstream output
        run: echo "got=\${{ needs.producer.outputs.verdict }}" > out.txt
  failing:
    runs-on: ubuntu-latest
    steps:
      - name: fail on purpose
        run: exit 3
      - name: never runs
        run: touch never.txt
  envjob:
    runs-on: ubuntu-latest
    steps:
      - name: read the workflow env
        run: test "\$GLOBAL_FLAG" = "on" && echo "flag=\${{ env.GLOBAL_FLAG }}" > env.txt
  pathjob:
    runs-on: ubuntu-latest
    steps:
      - name: publish a directory on PATH
        run: |
          mkdir -p "\$RUNNER_TEMP/greeter"
          printf '#!/bin/sh\\necho hi-from-path\\n' > "\$RUNNER_TEMP/greeter/greet"
          chmod +x "\$RUNNER_TEMP/greeter/greet"
          echo "\$RUNNER_TEMP/greeter" >> "\$GITHUB_PATH"
      - name: run the binary the previous step published
        run: greet > path.txt
  envpathjob:
    runs-on: ubuntu-latest
    steps:
      - name: export a PATH through GITHUB_ENV
        run: |
          mkdir -p "\$RUNNER_TEMP/envbin"
          printf '#!/bin/sh\\necho hi-from-env-path\\n' > "\$RUNNER_TEMP/envbin/envgreet"
          chmod +x "\$RUNNER_TEMP/envbin/envgreet"
          echo "PATH=\$RUNNER_TEMP/envbin:\$PATH" >> "\$GITHUB_ENV"
      - name: run the binary the previous step exported
        run: envgreet > envpath.txt
  declaredenvjob:
    runs-on: ubuntu-latest
    env:
      PATH: \${{ runner.temp }}/declaredbin:/usr/bin:/bin
      PUB_CACHE: \${{ runner.temp }}/pubcache
    steps:
      - name: use the job's declared PATH and PUB_CACHE
        run: |
          mkdir -p "\$RUNNER_TEMP/declaredbin"
          printf '#!/bin/sh\\necho hi-from-declared-path\\n' > "\$RUNNER_TEMP/declaredbin/declaredgreet"
          chmod +x "\$RUNNER_TEMP/declaredbin/declaredgreet"
          declaredgreet > declared.txt
          case ":\$PATH:" in
            *":\$RUNNER_TEMP/pubcache/bin:"*) echo found ;;
            *) echo "missing \$RUNNER_TEMP/pubcache/bin from \$PATH"; exit 1 ;;
          esac
  shard:
    runs-on: ubuntu-latest
    steps:
      - name: write a report
        run: mkdir -p shard-out && echo "<report/>" > shard-out/report-0.xml
      - uses: actions/upload-artifact@v4
        with:
          name: mutation-shard-0
          path: shard-out
  grader:
    needs: shard
    runs-on: ubuntu-latest
    steps:
      - uses: actions/download-artifact@v4
        with:
          pattern: mutation-shard-*
          path: shard-reports
      - name: grade the shard's evidence
        run: test -f shard-reports/mutation-shard-0/report-0.xml && echo graded > graded.txt
  temp_shard:
    runs-on: ubuntu-latest
    steps:
      - name: prepare an archive in the job temp dir
        run: echo prepared > "\$RUNNER_TEMP/prepared-workspace.tar.gz"
      - uses: actions/upload-artifact@v4
        with:
          name: prepared-workspace
          path: \${{ runner.temp }}/prepared-workspace.tar.gz
  escape:
    runs-on: ubuntu-latest
    steps:
      - name: step outside the workspace
        working-directory: ..
        run: echo escaped > ../escaped.txt
  partial:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/cache@v4
        with:
          path: ~/.pub-cache
      - name: needs an event payload
        run: echo "\${{ github.event.pull_request.number }}"
      - name: still runs
        run: touch after.txt
  undeclared_producer:
    runs-on: ubuntu-latest
    steps:
      - name: write an output the job never declares
        id: write
        run: echo "hidden=leak" >> "\$GITHUB_OUTPUT"
  undeclared_consumer:
    needs: undeclared_producer
    runs-on: ubuntu-latest
    steps:
      - name: read an undeclared output
        run: echo "got=\${{ needs.undeclared_producer.outputs.hidden }}" > undeclared.txt
  warmup:
    runs-on: ubuntu-latest
    steps:
      - run: echo warmup
  matrix_producer:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        shard: [one, two]
    outputs:
      shard: \${{ steps.write.outputs.shard }}
    steps:
      - name: write the shard
        id: write
        run: |
          if [ "\${{ matrix.shard }}" = two ]; then sleep 1; fi
          echo "shard=\${{ matrix.shard }}" >> "\$GITHUB_OUTPUT"
  matrix_consumer:
    needs: matrix_producer
    runs-on: ubuntu-latest
    steps:
      - name: read the merged matrix output
        run: test "\${{ needs.matrix_producer.outputs.shard }}" = two
  slow:
    runs-on: ubuntu-latest
    steps:
      - name: outlive a fast sibling
        run: sleep 2
  fast:
    runs-on: ubuntu-latest
    steps:
      - run: echo fast > fast.txt
  fast_dependent:
    needs: fast
    runs-on: ubuntu-latest
    steps:
      - run: echo dependent > fast-dependent.txt
  upload_ignore:
    runs-on: ubuntu-latest
    steps:
      - name: produce, then upload nothing
        run: echo "producing"
      - name: upload a path nothing created
        uses: actions/upload-artifact@v4
        with:
          name: empty-ignore
          path: does-not-exist
          if-no-files-found: ignore
  upload_warn:
    runs-on: ubuntu-latest
    steps:
      - name: produce, then upload nothing
        run: echo "producing"
      - name: upload a path nothing created
        uses: actions/upload-artifact@v4
        with:
          name: empty-warn
          path: does-not-exist
          if-no-files-found: warn
  upload_default:
    runs-on: ubuntu-latest
    steps:
      - name: produce, then upload nothing
        run: echo "producing"
      - name: upload a path nothing created, no policy declared
        uses: actions/upload-artifact@v4
        with:
          name: empty-default
          path: does-not-exist
  upload_error:
    runs-on: ubuntu-latest
    steps:
      - name: produce, then upload nothing
        run: echo "producing"
      - name: upload a path nothing created
        uses: actions/upload-artifact@v4
        with:
          name: empty-error
          path: does-not-exist
          if-no-files-found: error
  upload_garbage:
    runs-on: ubuntu-latest
    steps:
      - name: produce, then upload nothing
        run: echo "producing"
      - name: upload a path nothing created, unrecognized policy
        uses: actions/upload-artifact@v4
        with:
          name: empty-garbage
          path: does-not-exist
          if-no-files-found: nonsense
  counter_emitter:
    runs-on: ubuntu-latest
    steps:
      - name: first
        run: "true"
      - name: second
        run: "true"
      - name: emit test counters
        run: |
          sleep 1
          printf '00:01 +5: a passing test\\r'
  phase_holder:
    runs-on: ubuntu-latest
    steps:
      - name: hold the phase line
        run: sleep 3
''';

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_run_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_rt_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  LocalCiRunner runner() => LocalCiRunner(
    repoRoot: repo.path,
    runnerTemp: runnerTemp,
    baseBranch: 'master',
    verbose: false,
  );

  WorkflowPlan planFor(Set<String> jobs) => PlanBuilder(
    includeMutationSweeps: false,
    jobFilter: jobs,
    hostOs: 'linux',
  ).buildForWorkflow(workflow);

  /// A parallel run isolates every job in a git worktree, so the fixture repo
  /// must be a committed checkout for those tests.
  void initGit() {
    for (final command in <List<String>>[
      <String>['init', '-q'],
      <String>['config', 'user.email', 't@x'],
      <String>['config', 'user.name', 't'],
      <String>['add', '-A'],
      <String>['commit', '-qm', 'fixture'],
    ]) {
      Process.runSync('git', <String>['-C', repo.path, ...command]);
    }
  }

  test('a working-directory outside the workspace is a config error', () async {
    await expectLater(
      runner().runPlan(planFor(<String>{'escape'})),
      throwsA(isA<CiConfigError>()),
    );
    expect(
      File(p.join(repo.path, '..', 'escaped.txt')).existsSync(),
      isFalse,
      reason: 'the step must never run outside the workspace',
    );
  });

  test(
    'a working-directory reached through a symlink outside the workspace is a '
    'config error',
    () async {
      final outside = Directory.systemTemp.createTempSync(
        'zuraffa_ci_outside_',
      );
      addTearDown(outside.deleteSync);
      Link(p.join(repo.path, 'escape-link')).createSync(outside.path);
      File(p.join(repo.path, '.github/workflows/escape_symlink.yaml'))
          .writeAsStringSync('''
name: escape symlink
on:
  pull_request:
jobs:
  escape:
    runs-on: ubuntu-latest
    steps:
      - name: run through the symlinked cwd
        working-directory: escape-link
        run: echo ran > escaped-marker.txt
''');
      final workflow = WorkflowLoader(repo.path)
          .loadAll()
          .firstWhere((w) => w.name == 'escape symlink');
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: <String>{'escape'},
        hostOs: 'linux',
      ).buildForWorkflow(workflow);

      await expectLater(runner().runPlan(plan), throwsA(isA<CiConfigError>()));
      expect(
        File(p.join(outside.path, 'escaped-marker.txt')).existsSync(),
        isFalse,
        reason: 'the step must never run through the symlinked directory',
      );
    },
  );

  test(
    'a working-directory reached through an in-repo symlink still runs',
    () async {
      Directory(p.join(repo.path, 'real')).createSync(recursive: true);
      File(p.join(repo.path, 'real', 'ok.txt')).writeAsStringSync('ok');
      Link(p.join(repo.path, 'alias')).createSync(p.join(repo.path, 'real'));
      File(p.join(repo.path, '.github/workflows/pos_symlink.yaml'))
          .writeAsStringSync('''
name: pos symlink
on:
  pull_request:
jobs:
  pos:
    runs-on: ubuntu-latest
    steps:
      - name: run through the in-repo symlinked cwd
        working-directory: alias
        run: test -f ok.txt && echo preserved
''');
      final workflow = WorkflowLoader(repo.path)
          .loadAll()
          .firstWhere((w) => w.name == 'pos symlink');
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: <String>{'pos'},
        hostOs: 'linux',
      ).buildForWorkflow(workflow);

      final results = await runner().runPlan(plan);
      expect(
        results.single.status,
        'PASS',
        reason: 'an in-repo symlink must resolve inside the workspace',
      );
    },
  );

  test('a repository root reached through a symlink still runs', () async {
    final real = Directory.systemTemp.createTempSync('zuraffa_ci_realroot_');
    addTearDown(() => real.deleteSync(recursive: true));
    final rootLink = p.join(
      real.parent.path,
      'rootlink-${p.basename(real.path)}',
    );
    Link(rootLink).createSync(real.path);
    Directory(p.join(real.path, '.github', 'workflows'))
        .createSync(recursive: true);
    File(p.join(real.path, '.github/workflows/ci.yaml')).writeAsStringSync('''
name: pos root link
on:
  pull_request:
jobs:
  pos:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
''');
    final plan = PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: <String>{'pos'},
      hostOs: 'linux',
    ).buildForWorkflow(WorkflowLoader(rootLink).loadAll().single);
    final results = await LocalCiRunner(
      repoRoot: rootLink,
      runnerTemp: runnerTemp,
      baseBranch: 'master',
      verbose: false,
    ).runPlan(plan);
    expect(
      results.single.status,
      'PASS',
      reason: 'a root spelled through a symlink must resolve inside itself',
    );
  });

  test(
    'a step output is not a job output unless the job declares it',
    () async {
      final results = await runner().runPlan(
        planFor(<String>{'undeclared_producer', 'undeclared_consumer'}),
      );

      final consumer = results.firstWhere(
        (result) => result.jobId == 'undeclared_consumer',
      );
      expect(consumer.status, 'PARTIAL');
      expect(consumer.notes.join('\n'), contains('unsupported expression'));
      expect(
        File(p.join(repo.path, 'undeclared.txt')).existsSync(),
        isFalse,
        reason: 'the leak would have let the consumer write the file',
      );
    },
  );

  test('a matrix job is settled only after every combination ran', () async {
    // warmup takes one parallel slot beside the first matrix cell, so the
    // second cell and the dependent are both ready in the next round: a runner
    // that settles the job id after the first cell lets the dependent start
    // while the second cell still runs, and it reads the first cell's output.
    initGit();
    final results =
        await LocalCiRunner(
          repoRoot: repo.path,
          runnerTemp: runnerTemp,
          verbose: false,
          parallelism: 2,
        ).runPlan(
          planFor(<String>{'warmup', 'matrix_producer', 'matrix_consumer'}),
        );

    expect(
      results.where((result) => result.jobId == 'matrix_producer'),
      hasLength(2),
    );
    final consumer = results.firstWhere(
      (result) => result.jobId == 'matrix_consumer',
    );
    expect(
      consumer.status,
      'PASS',
      reason:
          'the dependent must read the last combination, after all ran: '
          '${consumer.steps.map((step) => step.output.join(" ")).join(" | ")}',
    );
  });

  test('a fast branch starts while a slow sibling still runs', () async {
    initGit();
    final results = await LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      verbose: false,
      parallelism: 2,
    ).runPlan(planFor(<String>{'slow', 'fast', 'fast_dependent'}));

    final order = results.map((result) => result.jobId).toList();
    expect(order, containsAll(<String>['slow', 'fast', 'fast_dependent']));
    expect(
      order.indexOf('fast_dependent'),
      lessThan(order.indexOf('slow')),
      reason: 'the dependent of the fast job must not wait for the slow wave',
    );
  });

  test('a test-counter record names the emitting job\'s step count', () async {
    initGit();
    final events = <ProgressEvent>[];
    final progress = RunProgress(emit: events.add, minInterval: Duration.zero)
      ..start(jobs: 2);

    final results = await LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      baseBranch: 'master',
      verbose: false,
      parallelism: 2,
      progress: progress,
    ).runPlan(planFor(<String>{'counter_emitter', 'phase_holder'}));

    expect(results.map((result) => result.status), everyElement('PASS'));
    final record = events.singleWhere((event) => event.detail == 'tests +5');
    expect(
      record.completed,
      2,
      reason:
          'counter_emitter settled two steps before the record; the phase '
          'job has none',
    );
  });

  test(
    'a passing job carries its GITHUB_OUTPUT to the dependent job',
    () async {
      final results = await runner().runPlan(
        planFor(<String>{'producer', 'consumer'}),
      );

      expect(results.map((result) => result.status), everyElement('PASS'));
      expect(
        File(p.join(repo.path, 'out.txt')).readAsStringSync().trim(),
        'got=ok',
        reason: 'the consumer must expand needs.producer.outputs.verdict',
      );
    },
  );

  test(
    'a forced off-platform job runs natively and says which OS it targeted',
    () async {
      // `--run-off-platform` exists because the fleet's packages gate on
      // `ubuntu-latest`: without it every job on a macOS host is
      // INCONCLUSIVE-OFF-PLATFORM and a local run grades nothing. The job must
      // run, and the verdict must carry the OS it was written for so nobody
      // reports a macOS run as a Linux pass.
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: <String>{'envjob'},
        hostOs: 'windows',
        runOffPlatform: true,
      ).buildForWorkflow(workflow);

      final result = (await runner().runPlan(plan)).single;

      expect(result.status, 'PASS');
      expect(result.offPlatform, isFalse);
      expect(
        result.notes.join('\n'),
        allOf(contains('ran natively'), contains('(linux)')),
        reason: 'a forced job must name the OS it targets and this host',
      );
    },
  );

  test(r'a step can put a directory on PATH for the steps after it', () async {
    // `$GITHUB_PATH` is how a workflow makes a tool reachable: the shape
    // `dart pub global activate zorphy` + `echo "$HOME/.pub-cache/bin" >>
    // "$GITHUB_PATH"` appears in every job that then runs `zorphy build`. With
    // no `$GITHUB_PATH` the append targets an empty path and the step dies with
    // ": No such file or directory" — a failure that exists only in the
    // simulator (zuraffa_core's `golden` job).
    final results = await runner().runPlan(planFor(<String>{'pathjob'}));

    expect(
      results.single.status,
      'PASS',
      reason: results.single.steps
          .map((s) => '${s.name}: ${s.exitCode}')
          .join(', '),
    );
    expect(
      File(p.join(repo.path, 'path.txt')).readAsStringSync().trim(),
      'hi-from-path',
      reason: 'the second step must find the first step\'s binary on PATH',
    );
  });

  test('a PATH exported by a step reaches the next step', () async {
    // `$GITHUB_ENV` is the other way a step changes the environment of the
    // steps after it; the step PATH must keep it instead of overwriting it
    // with the ambient one.
    final results = await runner().runPlan(planFor(<String>{'envpathjob'}));

    expect(
      results.single.status,
      'PASS',
      reason: results.single.steps
          .map((s) => '${s.name}: ${s.exitCode}')
          .join(', '),
    );
    expect(
      File(p.join(repo.path, 'envpath.txt')).readAsStringSync().trim(),
      'hi-from-env-path',
    );
  });

  test('the step PATH keeps a job-declared PATH and PUB_CACHE', () async {
    // A workflow-scoped PUB_CACHE decides where `dart pub global activate`
    // installs, so it also decides which bin directory belongs on PATH.
    final results = await runner().runPlan(planFor(<String>{'declaredenvjob'}));

    expect(
      results.single.status,
      'PASS',
      reason: results.single.steps
          .map((s) => '${s.name}: ${s.exitCode}')
          .join(', '),
    );
    expect(
      File(p.join(repo.path, 'declared.txt')).readAsStringSync().trim(),
      'hi-from-declared-path',
    );
  });

  test('a failing step stops the job and reports FAIL', () async {
    final results = await runner().runPlan(planFor(<String>{'failing'}));

    expect(results.single.status, 'FAIL');
    expect(results.single.steps.first.exitCode, 3);
    expect(
      results.single.steps,
      hasLength(1),
      reason: 'later steps are not run',
    );
    expect(File(p.join(repo.path, 'never.txt')).existsSync(), isFalse);
  });

  test(
    'a workflow-level env reaches both the context and the process',
    () async {
      final results = await runner().runPlan(planFor(<String>{'envjob'}));

      expect(results.single.status, 'PASS');
      expect(
        File(p.join(repo.path, 'env.txt')).readAsStringSync().trim(),
        'flag=on',
        reason: r'${{ env.GLOBAL_FLAG }} and $GLOBAL_FLAG must both resolve',
      );
    },
  );

  test(
    'an unreproducible step is skipped and named, and the job is PARTIAL',
    () async {
      final results = await runner().runPlan(planFor(<String>{'partial'}));
      final result = results.single;

      expect(result.status, 'PARTIAL');
      expect(result.failed, isFalse);
      expect(result.notes.join('\n'), contains('is a no-op locally'));
      expect(
        result.notes.join('\n'),
        contains('github.event.pull_request.number'),
      );
      expect(
        File(p.join(repo.path, 'after.txt')).existsSync(),
        isTrue,
        reason: 'a skipped step must not stop the rest of the job',
      );
    },
  );

  test('keepGoing keeps unrelated jobs after a red one', () async {
    final results = await LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      verbose: false,
      keepGoing: true,
    ).runPlan(planFor(<String>{'failing', 'partial'}));

    expect(results.map((result) => result.jobId), <String>[
      'failing',
      'partial',
    ]);
    expect(results.first.status, 'FAIL');
    expect(results.last.status, 'PARTIAL');
  });

  test('a sweep stages a report and the grader restores it', () async {
    final results = await runner().runPlan(
      planFor(<String>{'shard', 'grader'}),
    );

    expect(results.map((result) => result.status), <String>['PASS', 'PASS']);
    expect(
      File(p.join(repo.path, 'graded.txt')).readAsStringSync().trim(),
      'graded',
      reason: 'the grader must find the artifact the sweep uploaded',
    );
    expect(
      results.first.notes.join('\n'),
      contains('staged 1 file(s) as "mutation-shard-0"'),
    );
  });

  test('an upload from the job temp dir is staged', () async {
    final results = await runner().runPlan(planFor(<String>{'temp_shard'}));

    expect(results.single.status, 'PASS');
    expect(
      results.single.notes.join('\n'),
      contains('staged 1 file(s) as "prepared-workspace"'),
      reason: r'${{ runner.temp }} is an allowed artifact root',
    );
  });

  group('upload-artifact if-no-files-found', () {
    test('ignore: an empty upload succeeds with a note and no gap', () async {
      final results = await runner().runPlan(
        planFor(<String>{'upload_ignore'}),
      );

      expect(results.single.status, 'PASS');
      expect(results.single.gaps, isEmpty);
      expect(
        results.single.notes.join('\n'),
        contains('nothing to upload for "empty-ignore"'),
        reason: 'ignore = the step succeeds; the note is not a gap',
      );
    });

    test('warn: an empty upload succeeds with a warning and no gap', () async {
      final results = await runner().runPlan(planFor(<String>{'upload_warn'}));

      expect(results.single.status, 'PASS');
      expect(results.single.gaps, isEmpty);
      expect(
        results.single.notes.join('\n'),
        contains('WARNING'),
        reason: 'warn = the step succeeds with a warning, no gap',
      );
    });

    test(
      'an unset if-no-files-found behaves as warn (the GitHub default)',
      () async {
        final results = await runner().runPlan(
          planFor(<String>{'upload_default'}),
        );

        expect(results.single.status, 'PASS');
        expect(results.single.gaps, isEmpty);
        expect(
          results.single.notes.join('\n'),
          contains('WARNING'),
          reason: 'an undeclared policy falls back to the GitHub default, warn',
        );
      },
    );

    test('error: an empty upload fails the job as today', () async {
      final results = await runner().runPlan(planFor(<String>{'upload_error'}));

      expect(results.single.status, 'FAIL');
      expect(results.single.gaps, isNotEmpty);
      expect(
        results.single.gaps.join('\n'),
        contains('nothing to upload for "empty-error"'),
      );
    });

    test(
      'an unrecognized policy fails loudly instead of reading green',
      () async {
        final results = await runner().runPlan(
          planFor(<String>{'upload_garbage'}),
        );

        expect(results.single.status, 'FAIL');
        expect(results.single.gaps, isNotEmpty);
        expect(
          results.single.gaps.join('\n'),
          contains('nothing to upload for "empty-garbage"'),
        );
      },
    );
  });

  test('the durations are measured, not assumed', () async {
    final results = await runner().runPlan(planFor(<String>{'producer'}));

    expect(results.single.seconds, greaterThan(0));
    expect(results.single.steps.single.seconds, greaterThan(0));
  });

  test('the public duration helper delegates to the one formatter', () {
    expect(LocalCiRunner.formatStepDuration(1.25), '1.3s');
    expect(LocalCiRunner.formatStepDuration(65), '1m5s');
  });

  test(
    'the plan stops at the first failing job instead of running the rest',
    () async {
      // The fixture's job order is producer, consumer, failing, partial, so
      // filtering to these two puts the red first and the survivor second.
      final results = await runner().runPlan(
        planFor(<String>{'failing', 'partial'}),
      );

      expect(results.map((result) => result.jobId), <String>['failing']);
      expect(results.single.status, 'FAIL');
      expect(
        File(p.join(repo.path, 'after.txt')).existsSync(),
        isFalse,
        reason: 'a job planned after a red one must not run',
      );
    },
  );
  group('step conditions', () {
    final context = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: Directory.systemTemp,
      baseBranch: 'master',
      stepsOutputs: const <String, Map<String, String>>{
        'emit': <String, String>{'run': 'true'},
        'swept': <String, String>{'scope': ''},
      },
    );

    test('runs a step whose condition holds', () {
      expect(
        evaluateCondition(r"steps.emit.outputs.run == 'true'", context),
        isTrue,
      );
      expect(
        evaluateCondition(r"${{ steps.emit.outputs.run == 'true' }}", context),
        isTrue,
      );
    });

    test('skips a step whose condition does not hold', () {
      expect(
        evaluateCondition(r"steps.swept.outputs.scope != ''", context),
        isFalse,
      );
      expect(
        evaluateCondition(r"steps.emit.outputs.run == 'false'", context),
        isFalse,
      );
    });

    test('honours always() beside a comparison', () {
      expect(
        evaluateCondition(
          r"always() && steps.emit.outputs.run == 'true'",
          context,
        ),
        isTrue,
      );
    });

    test('an unparseable or unresolvable condition is unknown, not false', () {
      // null makes the runner RUN the step and record a gap; returning false
      // would silently drop a step CI executes.
      expect(evaluateCondition('github.ref == main', context), isNull);
      expect(
        evaluateCondition(r"steps.absent.outputs.run == 'true'", context),
        isNull,
      );
    });

    test('a truncated or empty condition is unknown, not a crash', () {
      expect(evaluateCondition('', context), isNull);
      expect(evaluateCondition('github.event_name ==', context), isNull);
    });

    test('string equality is case-insensitive, as on GitHub', () {
      expect(evaluateCondition("'ABC' == 'abc'", context), isTrue);
    });

    test('fromJSON, toJSON and hashFiles are callable in an if:', () {
      expect(evaluateCondition(r"fromJSON('true') == true", context), isTrue);
      expect(evaluateCondition(r'''toJSON('x') == '"x"' ''', context), isTrue);
      expect(
        evaluateCondition(r"hashFiles('**/nothing-here') == ''", context),
        isTrue,
      );
      // A malformed argument is unknown, not a guessed verdict.
      expect(
        evaluateCondition(r"fromJSON('not json') == true", context),
        isNull,
      );
    });

    test('single quotes double an inner quote and keep backslashes', () {
      expect(evaluateCondition("'it''s' == 'it''s'", context), isTrue);
      expect(evaluateCondition(r"'foo\' == 'foo\'", context), isTrue);
      expect(evaluateCondition("'it''s' == 'its'", context), isFalse);
    });
  });

  group('workflow semantics', () {
    late Directory semanticsRepo;
    late Directory semanticsTemp;
    late CiWorkflow semanticsWorkflow;

    const semanticsYaml = '''
name: semantics
on:
  pull_request:
jobs:
  skipped:
    runs-on: ubuntu-latest
    if: false
    steps:
      - name: never
        run: touch never-if.txt
  skipped_dep:
    needs: skipped
    runs-on: ubuntu-latest
    steps:
      - name: must not run after a skipped need
        run: touch dependent-ran.txt
  failing:
    runs-on: ubuntu-latest
    outputs:
      verdict: \${{ steps.emit.outputs.verdict }}
    steps:
      - name: emit an output then fail
        id: emit
        run: |
          echo "verdict=bad" >> "\$GITHUB_OUTPUT"
          exit 1
  needs_output:
    needs: failing
    if: always() && needs.failing.outputs.verdict == 'bad'
    runs-on: ubuntu-latest
    steps:
      - name: runs when the need output matches
        run: touch needs-output-ran.txt
  advisory_quoted:
    runs-on: ubuntu-latest
    continue-on-error: 'true'
    steps:
      - name: hard failure
        run: exit 2
  advisory_matrix:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        experimental: [false, true]
    continue-on-error: \${{ matrix.experimental == 'true' }}
    steps:
      - name: hard failure
        run: exit 2
  sh_pipeline:
    runs-on: ubuntu-latest
    steps:
      - name: sh does not define pipefail
        shell: sh
        run: false | true
  bash_pipeline:
    runs-on: ubuntu-latest
    steps:
      - name: bash keeps pipefail
        run: false | true
  advisory_step:
    runs-on: ubuntu-latest
    steps:
      - name: fails but is advisory
        continue-on-error: true
        run: exit 4
      - name: still runs
        run: touch after-advisory.txt
  advisory_job:
    runs-on: ubuntu-latest
    continue-on-error: true
    steps:
      - name: hard failure
        run: exit 2
  cached:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/cache@v4
        with:
          path: ~/.pub-cache
      - uses: Swatinem/rust-cache@v2
      - name: real work
        run: touch cached-ok.txt
  containerized:
    runs-on: ubuntu-latest
    container:
      image: dart:stable
    services:
      redis:
        image: redis:7
    steps:
      - name: runs on the host
        run: touch container-ran.txt
  toolchain:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/setup-node@v4
      - name: after the toolchain
        run: touch node-ok.txt
  mac:
    runs-on: macos-14
    steps:
      - name: mac only
        run: touch mac-only.txt
  calibration:
    runs-on: macos-14
    steps:
      - name: a coverage floor calibrated for another OS
        run: |
          echo "coverage: FAIL - 55.22% < required 61.0%"
          echo "coverage: zci-off-platform-inconclusive: 55.22% < 61.0% floor; calibrated for linux, host darwin"
          exit 1
  timeout_only:
    runs-on: macos-14
    steps:
      - name: a test times out
        run: |
          echo "00:01 +0 -1: test/x_test.dart: slow [E]"
          echo "  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds."
          exit 1
  mixed_failure:
    runs-on: macos-14
    steps:
      - name: a timeout beside a real assertion failure
        run: |
          echo "00:01 +0 -1: test/x_test.dart: slow [E]"
          echo "  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds."
          echo "00:02 +0 -2: test/x_test.dart: asserts [E]"
          echo "  Expected: <1>"
          echo "    Actual: <2>"
          exit 1
  github_reporter_timeout:
    runs-on: macos-14
    steps:
      - name: a test times out under the GitHub reporter
        run: |
          echo "::group::❌ test/x_test.dart: slow (failed)"
          echo "TimeoutException after 0:01:30.000000: Test timed out after 1 minutes, 30 seconds."
          echo "dart:isolate  _RawReceivePort._handleMessage"
          echo "::endgroup::"
          echo "::group::✅ Passing tests"
          echo "✅ test/x_test.dart: fast"
          echo "::endgroup::"
          exit 1
  github_reporter_mixed:
    runs-on: macos-14
    steps:
      - name: an assertion group beside a timeout group
        run: |
          echo "::group::❌ test/x_test.dart: asserts (failed)"
          echo "Expected: <1>"
          echo "  Actual: <2>"
          echo "::endgroup::"
          echo "::group::❌ test/x_test.dart: slow (failed)"
          echo "TimeoutException after 0:01:30.000000: Test timed out after 1 minutes, 30 seconds."
          echo "::endgroup::"
          exit 1
  github_reporter_post_completion:
    runs-on: macos-14
    steps:
      - name: a post-completion error beside a timeout group
        run: |
          echo "::group::❌ test/x_test.dart: slow (failed)"
          echo "TimeoutException after 0:01:30.000000: Test timed out after 1 minutes, 30 seconds."
          echo "::endgroup::"
          echo "::group::❌ test/x_test.dart: teardown (failed after test completion)"
          echo "Expected: <1>"
          echo "  Actual: <2>"
          echo "::endgroup::"
          exit 1
  github_reporter_flaky_group:
    runs-on: macos-14
    steps:
      - name: a non-failure group replays a timeout after an assertion group
        run: |
          echo "::group::❌ test/x_test.dart: asserts (failed)"
          echo "Expected: <1>"
          echo "  Actual: <2>"
          echo "::endgroup::"
          echo "::group::⚠️ test/x_test.dart: slow (passed on attempt 1 of 2)"
          echo "TimeoutException after 0:00:30.000000: Test timed out after 30 seconds."
          echo "::endgroup::"
          exit 1
  off_env:
    runs-on: macos-14
    steps:
      - name: the off-platform target reaches the step
        run: echo "zp=\$ZCI_OFF_PLATFORM" > off-env.txt
  timeout_rewrite:
    runs-on: macos-14
    steps:
      - name: a fake dart records the suite flags
        run: |
          mkdir -p "\$RUNNER_TEMP/fakebin"
          printf '#!/bin/sh\\necho "\$@" > dart-args.txt\\n' > "\$RUNNER_TEMP/fakebin/dart"
          chmod +x "\$RUNNER_TEMP/fakebin/dart"
          PATH="\$RUNNER_TEMP/fakebin:\$PATH" dart test
''';

    setUp(() {
      semanticsRepo = Directory.systemTemp.createTempSync('zuraffa_ci_sem_');
      semanticsTemp = Directory.systemTemp.createTempSync('zuraffa_ci_semt_');
      final workflows = Directory(
        p.join(semanticsRepo.path, '.github', 'workflows'),
      )..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(semanticsYaml);
      semanticsWorkflow = WorkflowLoader(semanticsRepo.path).loadAll().single;
    });

    tearDown(() {
      semanticsRepo.deleteSync(recursive: true);
      semanticsTemp.deleteSync(recursive: true);
    });

    LocalCiRunner semanticsRunner({
      bool Function(String command)? hasExecutable,
      bool keepGoing = false,
      int? testTimeoutSeconds,
      RunProgress? progress,
    }) => LocalCiRunner(
      repoRoot: semanticsRepo.path,
      runnerTemp: semanticsTemp,
      verbose: false,
      keepGoing: keepGoing,
      testTimeoutSeconds: testTimeoutSeconds,
      progress: progress,
      hasExecutable: hasExecutable ?? (_) => true,
    );

    WorkflowPlan semanticsPlanAll(
      Set<String> jobs, {
      String hostOs = 'linux',
      bool runOffPlatform = false,
    }) => PlanBuilder(
      includeMutationSweeps: false,
      hostOs: hostOs,
      runOffPlatform: runOffPlatform,
      jobFilter: jobs,
    ).buildForWorkflow(semanticsWorkflow);

    WorkflowPlan semanticsPlan(
      String job, {
      String hostOs = 'linux',
      bool runOffPlatform = false,
    }) => semanticsPlanAll(
      <String>{job},
      hostOs: hostOs,
      runOffPlatform: runOffPlatform,
    );

    test(
      'a job-level if that is false skips the job without running it',
      () async {
        final results = await semanticsRunner().runPlan(
          semanticsPlan('skipped'),
        );

        expect(results.single.status, 'SKIPPED');
        expect(
          File(p.join(semanticsRepo.path, 'never-if.txt')).existsSync(),
          isFalse,
        );
      },
    );

    test('progress settles a skipped job as skipped', () async {
      final events = <ProgressEvent>[];
      final progress = RunProgress(emit: events.add)..start(jobs: 1);

      await semanticsRunner(progress: progress)
          .runPlan(semanticsPlan('skipped'));

      expect(events.last.detail, contains('settled: skipped'));
    });

    test('progress settles an advisory failure as failed', () async {
      final events = <ProgressEvent>[];
      final progress = RunProgress(emit: events.add)..start(jobs: 1);

      final results = await semanticsRunner(progress: progress)
          .runPlan(semanticsPlan('advisory_job'));

      expect(results.single.blocking, isFalse);
      expect(events.last.detail, contains('settled: failed'));
    });

    test(
      'continue-on-error on a step keeps the job running and passing',
      () async {
        final results = await semanticsRunner().runPlan(
          semanticsPlan('advisory_step'),
        );

        expect(results.single.status, 'PASS');
        expect(results.single.steps.first.passed, isFalse);
        expect(results.single.steps.first.advisory, isTrue);
        expect(
          File(p.join(semanticsRepo.path, 'after-advisory.txt')).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'continue-on-error on a job keeps the workflow from blocking',
      () async {
        final results = await semanticsRunner().runPlan(
          semanticsPlan('advisory_job'),
        );

        expect(results.single.failed, isTrue);
        expect(results.single.blocking, isFalse);
      },
    );

    test('cache actions are clean no-ops, not gaps', () async {
      final results = await semanticsRunner().runPlan(semanticsPlan('cached'));

      expect(results.single.status, 'PASS');
      expect(results.single.gaps, isEmpty);
      expect(
        File(p.join(semanticsRepo.path, 'cached-ok.txt')).existsSync(),
        isTrue,
      );
    });

    test('a container job is a named gap, and its steps still run', () async {
      final results = await semanticsRunner().runPlan(
        semanticsPlan('containerized'),
      );

      expect(results.single.status, 'PARTIAL');
      expect(
        results.single.notes.join('\n'),
        contains('container: dart:stable is not emulated'),
      );
      expect(
        results.single.notes.join('\n'),
        contains('services: redis are not emulated'),
      );
      expect(
        File(p.join(semanticsRepo.path, 'container-ran.txt')).existsSync(),
        isTrue,
      );
    });

    test('a toolchain action fails loudly when the tool is missing', () async {
      final results = await semanticsRunner(hasExecutable: (_) => false)
          .runPlan(semanticsPlan('toolchain'));

      expect(results.single.status, 'FAIL');
      expect(
        File(p.join(semanticsRepo.path, 'node-ok.txt')).existsSync(),
        isFalse,
      );
    });

    test(
      'a toolchain action is a clean no-op when the tool is present',
      () async {
        final results = await semanticsRunner(
          hasExecutable: (command) => command == 'node',
        ).runPlan(semanticsPlan('toolchain'));

        expect(results.single.status, 'PASS');
        expect(
          File(p.join(semanticsRepo.path, 'node-ok.txt')).existsSync(),
          isTrue,
        );
      },
    );

    test('an off-platform job is inconclusive and runs nothing', () async {
      final results = await semanticsRunner().runPlan(semanticsPlan('mac'));

      expect(results.single.status, 'INCONCLUSIVE-OFF-PLATFORM');
      expect(results.single.offPlatform, isTrue);
      expect(
        File(p.join(semanticsRepo.path, 'mac-only.txt')).existsSync(),
        isFalse,
      );
    });

    test('a forced off-platform job failing only on the coverage floor is '
        'inconclusive, not red', () async {
      // The zuraffa case: the suite is green, the floor is a Linux
      // measurement, and the job runs natively on another OS. The verdict
      // must not read as a code failure (zuraffa_ci#68).
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('calibration', runOffPlatform: true),
      )).single;

      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
      expect(result.calibrationOnly, isTrue);
      expect(result.failed, isTrue, reason: 'the step did fail');
      expect(
        result.notes.join('\n'),
        contains('calibrated for darwin'),
        reason: 'the verdict names the platform it is calibrated for',
      );
    });

    test('the same coverage failure on-platform is a plain FAIL', () async {
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('calibration', hostOs: 'macos'),
      )).single;

      expect(result.status, 'FAIL');
      expect(result.calibrationOnly, isFalse);
    });

    test(
      'a timeout-only failure in a forced off-platform job is inconclusive',
      () async {
        final result = (await semanticsRunner().runPlan(
          semanticsPlan('timeout_only', runOffPlatform: true),
        )).single;

        expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
        expect(result.calibrationOnly, isTrue);
        expect(result.notes.join('\n'), contains('per-test timeout'));
      },
    );

    test('a timeout beside a real assertion failure stays FAIL', () async {
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('mixed_failure', runOffPlatform: true),
      )).single;

      expect(result.status, 'FAIL');
      expect(
        result.calibrationOnly,
        isFalse,
        reason: 'one real assertion failure is enough to make the job red',
      );
    });

    test('a timeout under the GitHub reporter is inconclusive too', () async {
      // A step runs with GITHUB_ACTIONS=true, so package:test picks its GitHub
      // reporter: failures print as `::group::❌ … (failed)` blocks, not `[E]`
      // progress lines. The zorphy case (zuraffa_ci#72) is exactly this shape.
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('github_reporter_timeout', runOffPlatform: true),
      )).single;

      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
      expect(result.calibrationOnly, isTrue);
      expect(result.notes.join('\n'), contains('per-test timeout'));
    });

    test(
      'a GitHub-reporter timeout beside an assertion group stays FAIL',
      () async {
        final result = (await semanticsRunner().runPlan(
          semanticsPlan('github_reporter_mixed', runOffPlatform: true),
        )).single;

        expect(result.status, 'FAIL');
        expect(
          result.calibrationOnly,
          isFalse,
          reason:
              'the assertion group is not a timeout, however the next one ends',
        );
      },
    );

    test('a GitHub-reporter post-completion error beside a timeout stays '
        'FAIL', () async {
      // The reporter titles this group `(failed after test completion)`, not
      // `(failed)`: a matcher anchored on the suffix misses it and the job
      // reads calibration-only although it had a real non-timeout failure.
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('github_reporter_post_completion', runOffPlatform: true),
      )).single;

      expect(result.status, 'FAIL');
      expect(result.calibrationOnly, isFalse);
    });

    test('a non-failure GitHub group ends the block before it', () async {
      // The flaky-retry group `⚠️ … (passed on attempt 1 of 2)` replays the
      // failed attempt's TimeoutException. Without the ::endgroup:: terminator
      // the preceding assertion group swallows it and the job reads
      // INCONCLUSIVE instead of FAIL.
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('github_reporter_flaky_group', runOffPlatform: true),
      )).single;

      expect(result.status, 'FAIL');
      expect(result.calibrationOnly, isFalse);
    });

    test('a timeout is reported as a timeout on any platform', () async {
      final result = (await semanticsRunner().runPlan(
        semanticsPlan('timeout_only', hostOs: 'macos'),
      )).single;

      expect(result.status, 'FAIL');
      expect(
        result.notes.join('\n'),
        allOf(
          contains('per-test timeout'),
          contains('not an assertion failure'),
        ),
      );
    });

    test('the off-platform target reaches the step environment', () async {
      await semanticsRunner().runPlan(
        semanticsPlan('off_env', runOffPlatform: true),
      );

      expect(
        File(p.join(semanticsRepo.path, 'off-env.txt'))
            .readAsStringSync()
            .trim(),
        'zp=macos',
      );
    });

    test(
      'the per-test timeout is lifted to 90s in an off-platform job',
      () async {
        await semanticsRunner().runPlan(
          semanticsPlan('timeout_rewrite', runOffPlatform: true),
        );

        expect(
          File(p.join(semanticsRepo.path, 'dart-args.txt'))
              .readAsStringSync()
              .trim(),
          'test --timeout 90s',
        );
      },
    );

    test(
      'a declared per-test timeout wins over the off-platform default',
      () async {
        await semanticsRunner(testTimeoutSeconds: 120)
            .runPlan(semanticsPlan('timeout_rewrite', runOffPlatform: true));

        expect(
          File(p.join(semanticsRepo.path, 'dart-args.txt'))
              .readAsStringSync()
              .trim(),
          'test --timeout 120s',
        );
      },
    );

    test('an on-platform job keeps the suite\'s own timeout', () async {
      await semanticsRunner().runPlan(
        semanticsPlan('timeout_rewrite', hostOs: 'macos'),
      );

      expect(
        File(p.join(semanticsRepo.path, 'dart-args.txt'))
            .readAsStringSync()
            .trim(),
        'test',
      );
    });

    test('a dependent of an if-skipped job is skipped too', () async {
      final results = await semanticsRunner().runPlan(
        semanticsPlanAll(<String>{'skipped', 'skipped_dep'}),
      );

      // The dependent of an if-skipped job is skipped, recorded as a SKIPPED
      // result (issue #305) with the needs-failed reason, and never ran.
      final skippedDep = results.firstWhere((r) => r.jobId == 'skipped_dep');
      expect(skippedDep.status, 'SKIPPED');
      expect(
        skippedDep.notes.join('\n'),
        contains('skipped because a `needs` job failed'),
      );
      expect(
        File(p.join(semanticsRepo.path, 'dependent-ran.txt')).existsSync(),
        isFalse,
      );
    });

    test('if: always() after a failed need sees that need’s outputs', () async {
      await semanticsRunner(keepGoing: true)
          .runPlan(semanticsPlanAll(<String>{'failing', 'needs_output'}));

      expect(
        File(p.join(semanticsRepo.path, 'needs-output-ran.txt')).existsSync(),
        isTrue,
      );
    });

    test('a quoted continue-on-error is advisory', () async {
      final results = await semanticsRunner().runPlan(
        semanticsPlan('advisory_quoted'),
      );

      expect(results.single.failed, isTrue);
      expect(results.single.blocking, isFalse);
    });

    test(
      'an expression continue-on-error is expanded per matrix combination',
      () async {
        final results = await semanticsRunner(keepGoing: true)
            .runPlan(semanticsPlan('advisory_matrix'));

        expect(results, hasLength(2));
        expect(
          results
              .where((result) => result.continueOnError)
              .map((result) => result.matrix['experimental']),
          <String>['true'],
        );
        expect(
          results
              .where((result) => result.blocking)
              .map((result) => result.matrix['experimental']),
          <String>['false'],
        );
      },
    );

    test('shell: sh runs sh -e, without bash’s pipefail', () async {
      final results = await semanticsRunner().runPlan(
        semanticsPlan('sh_pipeline'),
      );

      expect(results.single.status, 'PASS');
    });

    test('the default bash shell keeps pipefail', () async {
      final results = await semanticsRunner().runPlan(
        semanticsPlan('bash_pipeline'),
      );

      expect(results.single.status, 'FAIL');
    });
  });

  group('parallel runs', () {
    late Directory gitRepo;
    late Directory gitTemp;
    late CiWorkflow parallelWorkflow;

    const parallelWorkflowYaml = '''
name: parallel fixture
on:
  pull_request:
jobs:
  alpha:
    runs-on: ubuntu-latest
    steps:
      - name: write the shared name
        run: |
          echo alpha > shard-config.xml
          test "\$(cat shard-config.xml)" = alpha
  beta:
    runs-on: ubuntu-latest
    steps:
      - name: write the shared name
        run: |
          sleep 0.3
          echo beta > shard-config.xml
          test "\$(cat shard-config.xml)" = beta
  first:
    runs-on: ubuntu-latest
    steps:
      - name: produce
        run: echo carved > produced.txt
  second:
    needs: first
    runs-on: ubuntu-latest
    steps:
      - name: only runs after the first job
        run: echo ordered > ordered.txt
  slow:
    runs-on: ubuntu-latest
    steps:
      - name: outlive the timeout
        run: sleep 30
  iso_alpha:
    runs-on: ubuntu-latest
    steps:
      - name: publish my env
        run: echo "OWN=alpha" >> "\$GITHUB_ENV"
      - name: mark
        id: mark
        uses: ./.github/actions/mark
        with:
          tag: alpha
      - name: let the other job publish its env
        run: sleep 0.5
      - name: only my own state is visible
        run: |
          test "\$OWN" = alpha
          test "\${{ steps.mark.outputs.marked }}" = alpha
  iso_beta:
    runs-on: ubuntu-latest
    steps:
      - name: publish my env
        run: echo "OWN=beta" >> "\$GITHUB_ENV"
      - name: mark
        id: mark
        uses: ./.github/actions/mark
        with:
          tag: beta
      - name: let the other job publish its env
        run: sleep 0.5
      - name: only my own state is visible
        run: |
          test "\$OWN" = beta
          test "\${{ steps.mark.outputs.marked }}" = beta
  escaping:
    runs-on: ubuntu-latest
    steps:
      - name: step outside the workspace
        working-directory: ..
        run: echo escaped > ../escaped.txt
  linger:
    runs-on: ubuntu-latest
    steps:
      - name: outlive the sibling that throws
        run: sleep 0.5
''';

    setUp(() {
      gitRepo = Directory.systemTemp.createTempSync('zuraffa_ci_par_');
      gitTemp = Directory.systemTemp.createTempSync('zuraffa_ci_part_');
      final workflows = Directory(p.join(gitRepo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml'))
          .writeAsStringSync(parallelWorkflowYaml);
      final action = Directory(
        p.join(gitRepo.path, '.github', 'actions', 'mark'),
      )..createSync(recursive: true);
      File(p.join(action.path, 'action.yml')).writeAsStringSync('''
name: mark
inputs:
  tag:
    default: none
outputs:
  marked:
    value: \${{ steps.emit.outputs.value }}
runs:
  using: composite
  steps:
    - name: emit
      id: emit
      shell: bash
      run: echo "value=\${{ inputs.tag }}" >> "\$GITHUB_OUTPUT"
''');
      Process.runSync('git', <String>['-C', gitRepo.path, 'init', '-q']);
      Process.runSync('git', <String>[
        '-C',
        gitRepo.path,
        'config',
        'user.email',
        't@x',
      ]);
      Process.runSync('git', <String>[
        '-C',
        gitRepo.path,
        'config',
        'user.name',
        't',
      ]);
      Process.runSync('git', <String>['-C', gitRepo.path, 'add', '-A']);
      Process.runSync('git', <String>[
        '-C',
        gitRepo.path,
        'commit',
        '-qm',
        'fixture',
      ]);
      parallelWorkflow = WorkflowLoader(gitRepo.path).loadAll().single;
    });

    tearDown(() {
      for (final dir in <Directory>[gitRepo, gitTemp]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    LocalCiRunner parallelRunner({int parallelism = 2, int? timeout}) =>
        LocalCiRunner(
          repoRoot: gitRepo.path,
          runnerTemp: gitTemp,
          baseBranch: 'master',
          verbose: false,
          parallelism: parallelism,
          stepTimeoutSeconds: timeout,
        );

    WorkflowPlan parallelPlan(Set<String> jobs) => PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: jobs,
      hostOs: 'linux',
    ).buildForWorkflow(parallelWorkflow);

    test('two jobs writing one filename each keep their own copy', () async {
      // The property the isolation exists for: both jobs write
      // shard-config.xml, and each must read back its own line.
      final results = await parallelRunner().runPlan(
        parallelPlan(<String>{'alpha', 'beta'}),
      );

      expect(results.map((result) => result.status), everyElement('PASS'));
      // Nothing leaked into the repository the worktrees came from.
      expect(
        File(p.join(gitRepo.path, 'shard-config.xml')).existsSync(),
        isFalse,
      );
    });

    test('jobs sharing a concurrency group never overlap', () async {
      // Two jobs of one run in the same group are queued on GitHub: the
      // second starts only after the first ends. Without that, gate_two's
      // marker lands while gate_one is still sleeping.
      final marker = Directory.systemTemp.createTempSync('zuraffa_ci_gate_');
      addTearDown(() => marker.deleteSync(recursive: true));
      File(p.join(gitRepo.path, '.github', 'workflows', 'gate.yaml'))
          .writeAsStringSync('''
name: gate fixture
on: [pull_request]
env:
  MARKER: ${marker.path}
jobs:
  gate_one:
    runs-on: ubuntu-latest
    concurrency:
      group: gate-\${{ github.workflow }}
    steps:
      - name: hold the group, then require the other job has not started
        run: |
          sleep 0.5
          test ! -f "\$MARKER/gate-two"
  gate_two:
    runs-on: ubuntu-latest
    concurrency: gate-gate.yaml
    steps:
      - name: take the group
        run: touch "\$MARKER/gate-two"
''');
      final gateWorkflow = WorkflowLoader(gitRepo.path)
          .loadAll()
          .firstWhere((workflow) => workflow.file == 'gate.yaml');

      final results = await parallelRunner().runPlan(
        PlanBuilder(
          includeMutationSweeps: false,
          hostOs: 'linux',
        ).buildForWorkflow(gateWorkflow),
      );

      expect(results.map((result) => result.status), everyElement('PASS'));
    });

    test('a serial run uses the repository itself', () async {
      final results = await parallelRunner(parallelism: 1)
          .runPlan(parallelPlan(<String>{'first'}));

      expect(results.single.status, 'PASS');
      expect(File(p.join(gitRepo.path, 'produced.txt')).existsSync(), isTrue);
    });

    test('a dependent job is held until the job it needs has run', () async {
      final results = await parallelRunner().runPlan(
        parallelPlan(<String>{'first', 'second'}),
      );

      expect(results.map((result) => result.status), everyElement('PASS'));
      expect(results.map((result) => result.jobId), <String>[
        'first',
        'second',
      ]);
      // Each job has its own checkout, exactly as on GitHub: a file one job
      // writes is not visible to the next unless it travels as an artifact.
      expect(File(p.join(gitRepo.path, 'ordered.txt')).existsSync(), isFalse);
    });

    test(
      'two concurrent jobs keep their own env and composite outputs',
      () async {
        // `_JobState` must be per job: with one shared field, each job's
        // `$GITHUB_ENV` write and composite output leak into the other's reads.
        final results = await parallelRunner().runPlan(
          parallelPlan(<String>{'iso_alpha', 'iso_beta'}),
        );

        expect(results.map((result) => result.status), everyElement('PASS'));
        expect(results.map((result) => result.jobId).toSet(), <String>{
          'iso_alpha',
          'iso_beta',
        });
      },
    );

    test('a step past the timeout is killed and fails its job', () async {
      final results = await parallelRunner(
        parallelism: 1,
        timeout: 1,
      ).runPlan(parallelPlan(<String>{'slow'}));

      final slow = results.single;
      expect(slow.status, 'FAIL');
      expect(slow.steps.single.timedOut, isTrue);
      expect(slow.steps.single.output.join('\n'), contains('timed out'));
    });

    test(
      'a thrown job waits for its siblings before the worktrees go',
      () async {
        await expectLater(
          parallelRunner().runPlan(
            parallelPlan(<String>{'escaping', 'linger'}),
          ),
          throwsA(isA<CiConfigError>()),
        );
        expect(
          File(p.join(gitRepo.path, '..', 'escaped.txt')).existsSync(),
          isFalse,
          reason: 'the escaping step must never run',
        );
      },
    );
  });

  group('multi-workflow isolation', () {
    late Directory repo;
    late Directory runnerTemp;

    const workflowA = '''
name: a
on: [pull_request]
jobs:
  prepare:
    runs-on: ubuntu-latest
    outputs:
      from_a: \${{ steps.emit.outputs.from_a }}
    steps:
      - name: emit
        id: emit
        run: echo "from_a=leaked" >> "\$GITHUB_OUTPUT"
  broken:
    runs-on: ubuntu-latest
    steps:
      - name: fail
        run: exit 1
  gate:
    needs: broken
    runs-on: ubuntu-latest
    steps:
      - name: never runs
        run: touch a-gate.txt
''';

    const workflowB = '''
name: b
on: [pull_request]
jobs:
  prepare:
    runs-on: ubuntu-latest
    outputs:
      from_b: \${{ steps.emit.outputs.from_b }}
    steps:
      - name: emit
        id: emit
        run: echo "from_b=fresh" >> "\$GITHUB_OUTPUT"
  consumer:
    needs: prepare
    runs-on: ubuntu-latest
    steps:
      - name: a sibling workflow's output is not visible
        run: echo "from_a=\${{ needs.prepare.outputs.from_a }}" > b-consumer.txt
      - name: my own workflow's output is visible
        run: test "\${{ needs.prepare.outputs.from_b }}" = fresh
  gate:
    runs-on: ubuntu-latest
    steps:
      - name: runs
        run: touch b-gate.txt
  after:
    needs: gate
    runs-on: ubuntu-latest
    steps:
      - name: runs after a same-id skip in another workflow
        run: touch b-after.txt
''';

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_multi_');
      runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_multit_');
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'a.yaml')).writeAsStringSync(workflowA);
      File(p.join(workflows.path, 'b.yaml')).writeAsStringSync(workflowB);
    });

    tearDown(() {
      for (final dir in <Directory>[repo, runnerTemp]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    WorkflowPlan planFor(CiWorkflow workflow) => PlanBuilder(
      includeMutationSweeps: false,
      hostOs: 'linux',
    ).buildForWorkflow(workflow);

    test('a job id\'s outputs do not leak across workflows', () async {
      // The CLI runs every workflow's plan on ONE runner (cli.dart's plan
      // loop), so `_jobOutputs` outlives a single workflow: keyed by bare job
      // id, a.yaml's `prepare` output leaks into b.yaml's `needs.prepare`.
      final workflows = WorkflowLoader(repo.path).loadAll();
      final a = workflows.firstWhere((workflow) => workflow.file == 'a.yaml');
      final b = workflows.firstWhere((workflow) => workflow.file == 'b.yaml');
      final runner = LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        verbose: false,
        keepGoing: true,
      );

      await runner.runPlan(planFor(a));
      final results = await runner.runPlan(planFor(b));

      final consumer = results.firstWhere(
        (result) => result.jobId == 'consumer',
      );
      // This engine reports an absent `needs` output as an unresolvable
      // expression (the step is skipped with a gap) rather than GitHub's
      // empty string: what matters here is that a.yaml's `from_a` is absent.
      expect(
        consumer.steps.first.skippedReason,
        contains('unsupported expression'),
        reason: 'needs.prepare.outputs.from_a must be empty in b.yaml',
      );
      expect(File(p.join(repo.path, 'b-consumer.txt')).existsSync(), isFalse);
      expect(
        consumer.steps.last.passed,
        isTrue,
        reason: 'b.yaml\'s own needs.prepare.outputs.from_b still resolves',
      );
    });

    test('a skipped job id does not skip another workflow\'s child', () async {
      // `_skipped` is the other half: a.yaml skips its `gate` (its need
      // failed), and a bare job-id set makes b.yaml's `after` skip too even
      // though b.yaml's `gate` ran and passed.
      final workflows = WorkflowLoader(repo.path).loadAll();
      final a = workflows.firstWhere((workflow) => workflow.file == 'a.yaml');
      final b = workflows.firstWhere((workflow) => workflow.file == 'b.yaml');
      final runner = LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        verbose: false,
        keepGoing: true,
      );

      await runner.runPlan(planFor(a));
      final results = await runner.runPlan(planFor(b));

      expect(
        results.map((result) => result.jobId),
        contains('after'),
        reason: 'a skipped same-id job in a.yaml must not skip b.yaml\'s child',
      );
      expect(File(p.join(repo.path, 'b-after.txt')).existsSync(), isTrue);
    });
  });

  group('per-test timeouts', () {
    test('a test that sleeps past its timeout reads as a timeout, not an '
        'assertion failure', () async {
      // The zorphy case: the file passes when run alone; under load a
      // subprocess test trips the 30s window. The classification must see a
      // timeout, and an off-platform job must read it as inconclusive.
      final root = await _packageRoot();
      final dir = Directory.systemTemp.createTempSync('zci_sleep_case_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      // The nested runner compiles through `<cwd>/.dart_tool/test/
      // incremental_kernel`, shared by every `dart test` in this checkout.
      // The coverage gate runs this suite while its bootstrap compiles every
      // lib source, so a nested run competes for a cache another run writes.
      // A throwaway root carrying a copy of the package config keeps the
      // resolution identical (dependency URIs are absolute, the root entry
      // is `../`) while the cache it compiles through belongs to nothing
      // else.
      final nestedRoot = _nestedPackageRoot(root);
      addTearDown(() {
        if (nestedRoot.existsSync()) nestedRoot.deleteSync(recursive: true);
      });
      // The test never completes, so the runner's per-test timeout is the
      // only event that can end it: no wall-clock race between a sleep and
      // the timeout decides the verdict.
      final file = File(p.join(dir.path, 'sleep_test.dart'))
        ..writeAsStringSync('''
import 'dart:async';
import 'package:test/test.dart';
void main() {
  test('sleeps past its timeout', () async {
    await Completer<void>().future;
  });
}
''');
      Future<StepResult> runNested() async {
        final process = await Process.run('dart', <String>[
          'test',
          '--timeout=1s',
          file.path,
        ], workingDirectory: nestedRoot.path);
        return StepResult(
          name: 'sleeping test',
          seconds: 2,
          exitCode: process.exitCode,
          output: '${process.stdout}\n${process.stderr}'
              .split('\n')
              .where((line) => line.isNotEmpty)
              .toList(),
        );
      }

      // The nested runner pays VM startup and compilation before its one
      // test runs; on a host shared with other gates that can be starved
      // into a failed start (a compile error, an OOM kill) that is not the
      // timeout under test. Retry those, bounded, so load cannot flip the
      // verdict while a real classification regression still fails here.
      final step = await _runNestedUntilSettled(runNested);
      final verdict = _nestedVerdict(step);
      if (verdict == _NestedVerdict.notStarted) {
        final detail =
            'the nested runner never reached the test in $_nestedAttempts '
            'attempts (last exit ${step.exitCode}):\n${step.output.join('\n')}';
        if (_failOnNestedStarvation(Platform.environment)) {
          // Hosted certification is fail-closed: five consecutive startup
          // failures on a dedicated runner are a real harness defect.
          fail(detail);
        }
        // Local multi-agent hosts can starve nested VM compilation; mark
        // inconclusive locally rather than flapping.
        markTestSkipped(detail);
        return;
      }
      expect(
        verdict,
        _NestedVerdict.classified,
        reason:
            'the nested output carries a timeout the classification '
            'missed:\n${step.output.join('\n')}',
      );
      expect(step.exitCode, isNot(0));
      expect(step.timedOutTests, 1);
      expect(step.calibrations.join('\n'), contains('per-test timeout'));

      final job = JobResult(
        workflowFile: 'ci.yaml',
        jobId: 'test',
        matrix: const <String, String>{},
        steps: <StepResult>[step],
        notes: const <String>[],
        seconds: 2,
        foreignOs: 'linux',
      );
      expect(job.calibrationOnly, isTrue);
      expect(job.status, 'INCONCLUSIVE-OFF-PLATFORM');
      // Generous on purpose: up to five nested runs, each paying VM startup
      // and compilation on a host shared with other agents' gates.
    }, timeout: const Timeout(Duration(minutes: 8)));

    test('a timeout under the GitHub reporter is a timeout too', () async {
      // A workflow step runs with GITHUB_ACTIONS=true, so package:test picks
      // its GitHub reporter: the failure is a `::group::❌ … (failed)` block
      // instead of an `[E]` progress line (zuraffa_ci#72). The classification
      // must see the timeout in that shape as well. The reporter is pinned:
      // test 1.34.0 prefers `failures-only` when it detects an AI agent in the
      // environment, even under GITHUB_ACTIONS, and this test is about the
      // GitHub shape, not about that default.
      final root = await _packageRoot();
      final dir = Directory.systemTemp.createTempSync('zci_sleep_gh_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final file = File(p.join(dir.path, 'sleep_test.dart'))
        ..writeAsStringSync('''
import 'dart:async';
import 'package:test/test.dart';
void main() {
  test('sleeps past its timeout', () async {
    await Future<void>.delayed(const Duration(seconds: 5));
  });
}
''');
      final process = await Process.run(
        'dart',
        <String>['test', '--reporter=github', '--timeout=1s', file.path],
        workingDirectory: root,
        environment: <String, String>{
          ...Platform.environment,
          'GITHUB_ACTIONS': 'true',
        },
      );
      expect(process.exitCode, isNot(0));
      final output = '${process.stdout}\n${process.stderr}'
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList();
      expect(
        output.join('\n'),
        contains('::group::❌'),
        reason: 'the GitHub reporter is the shape under test',
      );
      final step = StepResult(
        name: 'sleeping test',
        seconds: 2,
        exitCode: process.exitCode,
        output: output,
      );
      expect(step.timedOutTests, 1);
      expect(step.calibrations.join('\n'), contains('per-test timeout'));
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('nested timeout verdict', () {
    StepResult run(List<String> output, {int exitCode = 1}) => StepResult(
      name: 'nested',
      seconds: 1,
      exitCode: exitCode,
      output: output,
    );

    test('a classified timeout settles', () {
      expect(
        _nestedVerdict(
          run(<String>[
            '00:01 +0 -1: sleeps past its timeout [E]',
            '  TimeoutException after 0:00:01.000000: Test timed out after '
                '1 seconds.',
          ]),
        ),
        _NestedVerdict.classified,
      );
    });

    test('a timeout the classification misses is a regression, not a '
        'startup failure', () {
      // Truncated output: the exception is there, no failure block wraps it.
      expect(
        _nestedVerdict(
          run(<String>[
            'TimeoutException after 0:00:01.000000: Test timed out after '
                '1 seconds.',
            '00:01 +0 -1: Some tests failed.',
          ]),
        ),
        _NestedVerdict.misclassified,
      );
    });

    test('a runner that never started is not a verdict', () {
      expect(
        _nestedVerdict(
          run(<String>[
            '00:00 +0 -1: loading /tmp/sleep_test.dart [E]',
            '  Failed to load "/tmp/sleep_test.dart": Compilation failed',
          ]),
        ),
        _NestedVerdict.notStarted,
      );
    });

    test(
      'nested starvation fails closed under GITHUB_ACTIONS and skips locally',
      () {
        expect(
          _failOnNestedStarvation(const <String, String>{
            'GITHUB_ACTIONS': 'true',
          }),
          isTrue,
        );
        expect(
          _failOnNestedStarvation(const <String, String>{
            'GITHUB_ACTIONS': 'false',
          }),
          isFalse,
        );
        expect(_failOnNestedStarvation(const <String, String>{}), isFalse);
      },
    );

    test('a starved start is retried, a settled verdict is not', () async {
      final runs = <StepResult>[
        run(<String>['Failed to load: Compilation failed']),
        run(<String>['Failed to load: Compilation failed']),
        run(<String>[
          '00:01 +0 -1: sleeps past its timeout [E]',
          '  TimeoutException after 0:00:01.000000: Test timed out after '
              '1 seconds.',
        ]),
      ];
      var calls = 0;
      final step = await _runNestedUntilSettled(() async => runs[calls++]);
      expect(calls, 3);
      expect(_nestedVerdict(step), _NestedVerdict.classified);
    });

    test('the retry is bounded', () async {
      var calls = 0;
      final step = await _runNestedUntilSettled(() async {
        calls += 1;
        return run(<String>['Failed to load: Compilation failed']);
      });
      expect(calls, _nestedAttempts);
      expect(_nestedVerdict(step), _NestedVerdict.notStarted);
    });
  });

  group('issue 305: scheduling fixes', () {
    /// Writes [ci] (and [callee] as the reusable workflow it calls) into a
    /// fresh checkout, plans and runs it with `keepGoing`, and returns the
    /// results plus the repo root (for file assertions). Temp dirs are
    /// cleaned up on teardown. `keepGoing` keeps the loop alive past a
    /// failure so dependents are evaluated - skipped, or run by their `if:`
    /// - instead of the runner stopping before it reaches them; that
    /// evaluation is what these defects concern.
    Future<({List<JobResult> results, Directory repo})> runIssue305({
      required String ci,
      String? callee,
      Map<String, String> secrets = const <String, String>{},
    }) async {
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_305_');
      final temp = Directory.systemTemp.createTempSync('zuraffa_ci_305t_');
      addTearDown(() {
        if (repo.existsSync()) repo.deleteSync(recursive: true);
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(ci);
      if (callee != null) {
        File(p.join(workflows.path, 'callee.yml')).writeAsStringSync(callee);
      }
      final workflow = WorkflowLoader(repo.path)
          .loadAll()
          .firstWhere((w) => w.file.endsWith('ci.yaml'));
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        hostOs: 'linux',
      ).buildForWorkflow(workflow);
      final results = await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: temp,
        verbose: false,
        keepGoing: true,
        secrets: secrets,
      ).runPlan(plan);
      return (results: results, repo: repo);
    }

    test('a needs: cycle throws CiConfigError naming both jobs', () async {
      await expectLater(
        runIssue305(
          ci: '''
name: cycle
on: [pull_request]
jobs:
  cyc_a:
    runs-on: ubuntu-latest
    needs: [cyc_b]
    steps:
      - run: echo a
  cyc_b:
    runs-on: ubuntu-latest
    needs: [cyc_a]
    steps:
      - run: echo b
''',
        ),
        throwsA(
          isA<CiConfigError>().having(
            (error) => error.toString(),
            'message',
            allOf(contains('cyc_a'), contains('cyc_b')),
          ),
        ),
      );
    });

    test(
      'a dependent skipped by a failed needs is recorded as SKIPPED',
      () async {
        final run = await runIssue305(
          ci: '''
name: skip
on: [pull_request]
jobs:
  bad:
    runs-on: ubuntu-latest
    steps:
      - run: exit 1
  dependent:
    needs: [bad]
    runs-on: ubuntu-latest
    steps:
      - run: echo should-not-run
''',
        );

        expect(run.results.firstWhere((r) => r.jobId == 'bad').status, 'FAIL');
        final skipped = run.results.firstWhere((r) => r.jobId == 'dependent');
        expect(skipped.status, 'SKIPPED');
        expect(
          skipped.notes.join('\n'),
          contains('skipped because a `needs` job failed'),
        );
        expect(
          File(p.join(run.repo.path, 'should-not-run')).existsSync(),
          isFalse,
          reason: 'a skipped job must not run',
        );
      },
    );

    test(
      "if: always() && inputs.cleanup == 'yes' runs the dependent",
      () async {
        final run = await runIssue305(
          ci: '''
name: reusable-inputs
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    with:
      cleanup: 'yes'
''',
          callee: '''
name: callee
on:
  workflow_call:
    inputs:
      cleanup:
        type: string
jobs:
  cleanup_fails:
    runs-on: ubuntu-latest
    steps:
      - run: exit 1
  report:
    needs: [cleanup_fails]
    if: always() && inputs.cleanup == 'yes'
    runs-on: ubuntu-latest
    steps:
      - run: touch report-ran.txt
''',
        );
        expect(
          File(p.join(run.repo.path, 'report-ran.txt')).existsSync(),
          isTrue,
          reason: 'the if-gated dependent must run when inputs.cleanup is yes',
        );
        expect(
          run.results.any(
            (r) => r.jobId.endsWith('report') && r.status == 'PASS',
          ),
          isTrue,
          reason: 'the running dependent is recorded with a verdict',
        );
      },
    );

    test('a callee with secrets: {} cannot see the outer token in _runsDespiteFailedNeeds', () async {
      final run = await runIssue305(
        ci: '''
name: reusable-secrets
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/callee.yml
    secrets: {}
''',
        callee: '''
name: callee
on:
  workflow_call:
    secrets:
      TOKEN:
        required: false
jobs:
  cleanup_fails:
    runs-on: ubuntu-latest
    steps:
      - run: exit 1
  report2:
    needs: [cleanup_fails]
    if: always() && secrets.TOKEN != ''
    runs-on: ubuntu-latest
    steps:
      - run: touch report2-ran.txt
''',
        secrets: {'TOKEN': 's3cret'},
      );
      expect(
        File(p.join(run.repo.path, 'report2-ran.txt')).existsSync(),
        isFalse,
        reason: 'an empty secrets mapping must not leak the outer TOKEN',
      );
      // The executor re-gates a started job with the job's own secrets, so a
      // leaked start would still end SKIPPED with a job-if note. The observable
      // of the _runsDespiteFailedNeeds fix is that runPlan itself skips the
      // callee using its own (empty) secrets - the needs-failed note - rather
      // than starting it on the leaked TOKEN and letting the executor re-gate.
      final report2 = run.results.firstWhere(
        (r) => r.jobId.endsWith('report2'),
      );
      expect(report2.status, 'SKIPPED');
      expect(
        report2.notes.join('\n'),
        contains('skipped because a `needs` job failed'),
        reason:
            'runPlan must decide with the callee\'s own empty secrets, '
            'not leak the outer TOKEN and start it for the executor to skip',
      );
    });
  });
  group('step summary and step env expansion', () {
    late Directory repo;
    late Directory runnerTemp;
    late CiWorkflow workflow;

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_stepenv_');
      runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_stepenv_t_');
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(r'''
name: step env
on:
  pull_request:
jobs:
  summary:
    runs-on: ubuntu-latest
    steps:
      - name: write the step summary
        run: |
          echo "### summary works" >> "$GITHUB_STEP_SUMMARY"
          grep -q "summary works" "$GITHUB_STEP_SUMMARY"
  stepenvrun:
    runs-on: ubuntu-latest
    steps:
      - name: expand step env in run
        env:
          FOO: bar
        run: test "${{ env.FOO }}" = "bar" && echo ok > stepenv.txt
  stepenvwd:
    runs-on: ubuntu-latest
    steps:
      - name: make the directory
        run: mkdir -p sub
      - name: expand step env in working-directory
        env:
          DIR: sub
        working-directory: ${{ env.DIR }}
        run: pwd > wd.txt
  summaryagg:
    runs-on: ubuntu-latest
    steps:
      - name: append the first summary block
        run: echo "first block" >> "$GITHUB_STEP_SUMMARY"
      - name: append the second summary block
        run: echo "second block" >> "$GITHUB_STEP_SUMMARY"
''');
      workflow = WorkflowLoader(repo.path).loadAll().single;
    });

    tearDown(() {
      repo.deleteSync(recursive: true);
      runnerTemp.deleteSync(recursive: true);
    });

    LocalCiRunner runner() => LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      baseBranch: 'master',
      verbose: false,
    );

    Future<List<JobResult>> runJobs(Set<String> jobs) => runner().runPlan(
      PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: jobs,
        hostOs: 'linux',
      ).buildForWorkflow(workflow),
    );

    test(
      'a step writing to GITHUB_STEP_SUMMARY succeeds with a real path',
      () async {
        final results = await runJobs(<String>{'summary'});
        expect(
          results.single.status,
          'PASS',
          reason: results.single.steps
              .map((s) => '${s.name}: ${s.exitCode} ${s.skippedReason ?? ''}')
              .join(' | '),
        );
      },
    );

    test(
      'the job result aggregates per-step GITHUB_STEP_SUMMARY content',
      () async {
        final results = await runJobs(<String>{'summaryagg'});
        expect(results.single.status, 'PASS');
        expect(
          results.single.summary,
          '### append the first summary block\nfirst block\n\n'
          '### append the second summary block\nsecond block',
        );
      },
    );

    test('step env in step.run resolves env.FOO from step.env', () async {
      final results = await runJobs(<String>{'stepenvrun'});
      expect(
        results.single.status,
        'PASS',
        reason: results.single.steps
            .map((s) => '${s.name}: ${s.exitCode} ${s.skippedReason ?? ''}')
            .join(' | '),
      );
      expect(File(p.join(repo.path, 'stepenv.txt')).existsSync(), isTrue);
    });

    test(
      'step env in step.workingDirectory resolves env.DIR from step.env',
      () async {
        final results = await runJobs(<String>{'stepenvwd'});
        expect(
          results.single.status,
          'PASS',
          reason: results.single.steps
              .map((s) => '${s.name}: ${s.exitCode} ${s.skippedReason ?? ''}')
              .join(' | '),
        );
        final wd = File(p.join(repo.path, 'sub', 'wd.txt'));
        expect(
          wd.existsSync(),
          isTrue,
          reason: 'the step must run in the expanded directory',
        );
        expect(wd.readAsStringSync().trim(), endsWith(p.join('sub')));
      },
    );
  });
}

Future<String> _packageRoot() async {
  final resolved = await Isolate.resolvePackageUri(
    Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
  );
  return Directory(resolved!.toFilePath()).parent.parent.path;
}

/// How many nested `dart test` starts the per-test timeout test allows.
const int _nestedAttempts = 5;

/// What one nested `dart test` run says about the timeout it was asked to hit.
enum _NestedVerdict {
  /// The timeout ran and [StepResult] read it as one.
  classified,

  /// The output carries the timeout exception, but [StepResult] did not read
  /// it as one: a classification regression, never a load excuse.
  misclassified,

  /// The runner never reached the test (a compile error, a load error, an OOM
  /// kill): it says nothing about the classification.
  notStarted,
}

/// Reads a nested run's [step] into a [_NestedVerdict].
/// Hosted certification fails closed: five consecutive nested-VM startup
/// failures on a dedicated runner are a real harness defect, while a shared
/// local multi-agent host can legitimately starve compilation.
bool _failOnNestedStarvation(Map<String, String> environment) =>
    environment['GITHUB_ACTIONS'] == 'true';

_NestedVerdict _nestedVerdict(StepResult step) {
  if (step.timedOutTests == 1 && step.calibrations.isNotEmpty) {
    return _NestedVerdict.classified;
  }
  final output = step.output.join('\n');
  // The two lines package:test prints when a test outlives its timeout: the
  // same text the runner's timeout scan looks for.
  if (output.contains('TimeoutException after') ||
      output.contains('Test timed out after')) {
    return _NestedVerdict.misclassified;
  }
  return _NestedVerdict.notStarted;
}

/// Runs [run] until it yields a settled verdict, or [_nestedAttempts] runs
/// were spent.
Future<StepResult> _runNestedUntilSettled(
  Future<StepResult> Function() run,
) async {
  var step = await run();
  for (var attempt = 1; attempt < _nestedAttempts; attempt++) {
    if (_nestedVerdict(step) != _NestedVerdict.notStarted) break;
    step = await run();
  }
  return step;
}

/// A throwaway package root for a nested `dart test`: [root]'s resolution,
/// but its own `.dart_tool`, so its incremental kernel cache cannot race
/// another run's in the checkout.
Directory _nestedPackageRoot(String root) {
  final nested = Directory.systemTemp.createTempSync('zci_nested_root_');
  for (final name in <String>['pubspec.yaml', 'pubspec.lock']) {
    final source = File(p.join(root, name));
    if (source.existsSync()) source.copySync(p.join(nested.path, name));
  }
  final toolDir = Directory(p.join(nested.path, '.dart_tool'))
    ..createSync(recursive: true);
  File(p.join(root, '.dart_tool', 'package_config.json'))
      .copySync(p.join(toolDir.path, 'package_config.json'));
  return nested;
}
