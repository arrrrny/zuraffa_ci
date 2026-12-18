import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/runner/step_process.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The details of a step's process life that the end-to-end runner tests
/// observe only indirectly: the exact watchdog verdict lines, the line
/// buffering of a step's output, the session the step runs in, the kill
/// escalation, and the abort path's process-group signals.
const String _workflow = r'''
name: step process details
on:
  pull_request:
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - name: stay silent
        run: sleep 60
  hard:
    runs-on: ubuntu-latest
    steps:
      - name: outlive the hard ceiling
        run: sleep 60
  advisory:
    runs-on: ubuntu-latest
    steps:
      - name: a passing advisory step
        continue-on-error: true
        run: echo ok
      - name: a failing advisory step
        continue-on-error: true
        run: exit 7
  output:
    runs-on: ubuntu-latest
    steps:
      - name: split a secret across two writes
        run: |
          printf 'token-'
          sleep 0.5
          printf 'value\n'
      - name: a passing step
        run: echo fine
  sh_errexit:
    runs-on: ubuntu-latest
    steps:
      - name: a failing command stops an sh step
        shell: sh
        run: |
          false
          echo survived > survived.txt
  destructive:
    runs-on: ubuntu-latest
    steps:
      - name: clean the cache
        run: flutter clean
  leader:
    runs-on: ubuntu-latest
    steps:
      - name: the step shell is a session leader
        run: |
          test "$$" = "$(ps -o sid= -p $$ | tr -d ' ')"
  detached:
    runs-on: ubuntu-latest
    steps:
      - name: leave a pipe holder outside the group
        run: |
          setsid sleep 30 &
          echo $! > detached.pid
''';

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_spd_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_spdt_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  LocalCiRunner runner({
    int? idle,
    int? hard,
    void Function(String line)? onEvent,
  }) => LocalCiRunner(
    repoRoot: repo.path,
    runnerTemp: runnerTemp,
    baseBranch: 'master',
    verbose: false,
    idleTimeoutSeconds: idle,
    stepTimeoutSeconds: hard,
    secrets: <String, String>{'DEPLOY_TOKEN': 'token-value'},
    onEvent: onEvent,
  );

  WorkflowPlan planFor(String job) => PlanBuilder(
    includeMutationSweeps: false,
    jobFilter: <String>{job},
    hostOs: 'linux',
  ).buildForWorkflow(workflow);

  Future<JobResult> runJob(
    String job, {
    int? idle,
    int? hard,
    void Function(String line)? onEvent,
  }) => runner(
    idle: idle,
    hard: hard,
    onEvent: onEvent,
  ).runPlan(planFor(job)).then((results) => results.single);

  test(
    'the idle kill records its window in the output and the event',
    () async {
      final events = <String>[];
      final result = await runJob(
        'idle',
        idle: 1,
        hard: 30,
        onEvent: events.add,
      );

      expect(result.hung, isTrue);
      expect(
        result.steps.single.output,
        contains('idle for 1s - killed the process group'),
      );
      expect(
        events,
        contains('    │ step was idle for 1s - killing its process group'),
      );
      expect(
        result.steps.single.output.any((line) => line.contains('timed out')),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('the hard kill records its ceiling and stays prompt', () async {
    final events = <String>[];
    final result = await runJob('hard', idle: 30, hard: 1, onEvent: events.add);

    expect(result.steps.single.timedOut, isTrue);
    expect(result.steps.single.output, contains('timed out after 1s'));
    expect(
      events,
      contains('    │ step exceeded 1s - killing its process group'),
    );
    expect(
      result.steps.single.seconds,
      lessThan(2.5),
      reason: 'the timeout kill must not wait for a wrapper pid file',
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('advisory is true only for an advisory step that failed', () async {
    final result = await runJob('advisory');

    expect(result.steps, hasLength(2));
    expect(result.steps.first.exitCode, 0);
    expect(result.steps.first.advisory, isFalse);
    expect(result.steps.first.passed, isTrue);
    expect(result.steps.last.exitCode, 7);
    expect(result.steps.last.advisory, isTrue);
    expect(result.steps.last.passed, isFalse);
  });

  test('a secret split across chunks is still masked as one value', () async {
    final result = await runJob('output');
    final output = result.steps.first.output.join('\n');

    expect(output, contains('***'));
    expect(output, isNot(contains('token-')));
  });

  test('a measured duration is small for a fast step', () async {
    final result = await runJob('output');

    expect(result.steps.last.seconds, greaterThan(0));
    expect(result.steps.last.seconds, lessThan(60));
  });

  test('the sh shell keeps set -e', () async {
    final result = await runJob('sh_errexit');

    expect(result.status, 'FAIL');
    expect(File(p.join(repo.path, 'survived.txt')).existsSync(), isFalse);
  });

  test('a skipped destructive cache command is named exactly', () async {
    final events = <String>[];
    final result = await runJob('destructive', onEvent: events.add);

    expect(
      result.steps.single.output,
      contains('[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: flutter clean'),
    );
    expect(
      events,
      contains('[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: flutter clean'),
    );
  });

  test('a step runs in its own session', () async {
    final result = await runJob('leader');

    expect(
      result.steps.single.passed,
      isTrue,
      reason: 'the step shell must be the session leader the setsid spawn made',
    );
  }, testOn: 'linux');

  test(
    'a step that outlives its kill escalation settles at 124',
    () async {
      final result = await runJob('detached', idle: 30, hard: 1);
      final detached = File(p.join(repo.path, 'detached.pid'));
      addTearDown(() {
        if (!detached.existsSync()) return;
        Process.runSync('bash', <String>[
          '-c',
          'kill -KILL -- -${detached.readAsStringSync().trim()} 2>/dev/null || '
              'kill -KILL ${detached.readAsStringSync().trim()} 2>/dev/null || '
              'true',
        ]);
      });

      expect(result.steps.single.timedOut, isTrue);
      expect(result.steps.single.exitCode, 124);
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('a finished step leaves nothing in the cleanup registry', () async {
    await runJob('output');

    expect(CleanupRegistry.instance.hasCallbacks, isFalse);
  });

  test('the abort path escalates from TERM to KILL', () async {
    // This one runs the real CLI, so the fixture job has to name this host:
    // a job pinned to another OS is planned as off-platform and no step ever
    // starts (the in-process tests above force `hostOs: 'linux'` instead).
    final directory = Directory.systemTemp.createTempSync('zuraffa_ci_abort_');
    final tmp = Directory.systemTemp.createTempSync('zuraffa_ci_aborttmp_');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    void git(List<String> arguments) {
      final result = Process.runSync('git', <String>[
        '-C',
        directory.path,
        ...arguments,
      ]);
      if (result.exitCode != 0) {
        throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
      }
    }

    git(<String>['init', '-q']);
    git(<String>['config', 'user.email', 'test@example.com']);
    git(<String>['config', 'user.name', 'Test']);
    final workflows = Directory(p.join(directory.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    final pidFile = p.join(directory.path, 'step.pid');
    final hostRunner = Platform.isMacOS
        ? 'macos-latest'
        : Platform.isWindows
        ? 'windows-latest'
        : 'ubuntu-latest';
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: abort
on:
  pull_request:
jobs:
  slow:
    runs-on: $hostRunner
    steps:
      - name: ignore TERM and hold the step open
        run: |
          trap '' TERM
          echo \$\$ > $pidFile
          sleep 60
''');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'fixture']);

    final process = await Process.start(
      Platform.resolvedExecutable,
      <String>[
        'run',
        p.join(Directory.current.path, 'bin', 'local_ci.dart'),
        '--repo',
        directory.path,
        '--quiet',
        '--merge-with',
        'HEAD',
      ],
      environment: <String, String>{
        ...Platform.environment,
        'TMPDIR': tmp.path,
      },
    );
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());

    final file = File(pidFile);
    for (var attempt = 0; attempt < 300 && !file.existsSync(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(file.existsSync(), isTrue, reason: 'the step never started');
    final stepPid = int.parse(file.readAsStringSync().trim());
    addTearDown(() {
      Process.runSync('bash', <String>[
        '-c',
        'kill -KILL -- -$stepPid 2>/dev/null || kill -KILL $stepPid 2>/dev/null '
            '|| true',
      ]);
    });
    bool alive() =>
        Process.runSync('bash', <String>[
          '-c',
          'kill -0 $stepPid 2>/dev/null',
        ]).exitCode ==
        0;

    process.kill(ProcessSignal.sigint);
    expect(await process.exitCode, 130);

    for (var attempt = 0; attempt < 50 && alive(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(
      alive(),
      isFalse,
      reason: 'a TERM-ignoring step must still be SIGKILLed by the abort path',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('the watchdog windows', () {
    test('the idle window is disabled at zero and inclusive at its bound', () {
      expect(idleWindowExpired(const Duration(seconds: 5), 0), isFalse);
      expect(idleWindowExpired(const Duration(milliseconds: 999), 1), isFalse);
      expect(idleWindowExpired(const Duration(seconds: 1), 1), isTrue);
      expect(idleWindowExpired(const Duration(seconds: 2), 1), isTrue);
    });

    test('the hard ceiling is inclusive at its bound', () {
      expect(hardCeilingExpired(const Duration(milliseconds: 999), 1), isFalse);
      expect(hardCeilingExpired(const Duration(seconds: 1), 1), isTrue);
      expect(hardCeilingExpired(const Duration(seconds: 2), 1), isTrue);
    });
  });
}
