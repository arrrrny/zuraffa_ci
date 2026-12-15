import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

const String _workflow = r'''
name: watchdog fixture
on:
  pull_request:
jobs:
  idle_hang:
    runs-on: ubuntu-latest
    steps:
      - name: hang with children
        run: |
          sleep 60 &
          echo $! > child.pid
          ( sleep 60 & echo $! > grandchild.pid; wait ) &
          wait
  chatty:
    runs-on: ubuntu-latest
    steps:
      - name: keep talking
        run: for i in 1 2 3 4 5 6; do echo tick; sleep 0.3; done
  silent:
    runs-on: ubuntu-latest
    steps:
      - name: stay silent past the hard ceiling
        run: sleep 60
  bad_bytes:
    runs-on: ubuntu-latest
    steps:
      - name: emit invalid utf8
        run: printf '\xff\xfe\n'
''';

bool _alive(int pid) =>
    Process.runSync('bash', <String>['-c', 'kill -0 $pid 2>/dev/null'])
        .exitCode ==
    0;

Future<void> _expectDead(String pidFile) async {
  final file = File(pidFile);
  expect(file.existsSync(), isTrue, reason: '$pidFile was never written');
  final pid = int.parse(file.readAsStringSync().trim());
  for (var attempt = 0; attempt < 50; attempt++) {
    if (!_alive(pid)) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('process $pid from $pidFile survived the process-group kill');
}

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_wd_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_wdt_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  LocalCiRunner runner({int? idle, int? hard}) => LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
        idleTimeoutSeconds: idle,
        stepTimeoutSeconds: hard,
      );

  String hostRunner() => Platform.isMacOS
      ? 'macos-latest'
      : Platform.isWindows
          ? 'windows-latest'
          : 'ubuntu-latest';

  WorkflowPlan planFor(String job) => PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: <String>{job},
        hostOs: 'linux',
      ).buildForWorkflow(workflow);

  test('an idle step is killed with its child and grandchild', () async {
    final results =
        await runner(idle: 1, hard: 30).runPlan(planFor('idle_hang'));
    final result = results.single;

    expect(result.hung, isTrue);
    expect(result.status, 'INCONCLUSIVE-HUNG');
    await _expectDead(p.join(repo.path, 'child.pid'));
    await _expectDead(p.join(repo.path, 'grandchild.pid'));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('output resets the idle timer', () async {
    final results = await runner(idle: 1, hard: 30).runPlan(planFor('chatty'));

    expect(results.single.hung, isFalse, reason: 'bytes kept it alive');
    expect(results.single.status, 'PASS');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('non-UTF-8 output is decoded leniently instead of throwing', () async {
    final results =
        await runner(idle: 5, hard: 10).runPlan(planFor('bad_bytes'));

    expect(results.single.status, 'PASS');
    expect(
      results.single.steps.single.output.join('\n'),
      contains('\uFFFD'),
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  group('process-group safety', () {
    test('a candidate group equal to the runner own group is refused', () {
      expect(LocalCiRunner.safeSignalGroup(123, 123), isNull);
      expect(LocalCiRunner.safeSignalGroup(123, 456), 123);
      expect(LocalCiRunner.safeSignalGroup(0, 456), isNull);
      expect(LocalCiRunner.safeSignalGroup(-5, 456), isNull);
      expect(
        LocalCiRunner.safeSignalGroup(123, null),
        isNull,
        reason: 'an unverifiable group is never signalled',
      );
    });

    test('the process group of a pid is read from ps', () {
      final group = LocalCiRunner.processGroupId(pid);

      expect(group, isNotNull);
      expect(group, greaterThan(0));
    });
  });

  test('the hard ceiling still fails the job, as before', () async {
    final results = await runner(idle: 30, hard: 1).runPlan(planFor('silent'));

    expect(results.single.status, 'FAIL');
    expect(results.single.steps.single.timedOut, isTrue);
    expect(results.single.hung, isFalse);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('the CLI exits 4 when a step is killed by the idle watchdog', () async {
    final directory = Directory.systemTemp.createTempSync('zuraffa_ci_hang_');
    addTearDown(() => directory.deleteSync(recursive: true));
    Process.runSync('git', <String>['-C', directory.path, 'init']);
    final workflows = Directory(p.join(directory.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: hang
on:
  pull_request:
jobs:
  hang:
    runs-on: ${hostRunner()}
    steps:
      - run: sleep 60
''');

    expect(
      await runLocalCi(<String>[
        '--repo',
        directory.path,
        '--quiet',
        '--idle-timeout',
        '1s',
        '--step-timeout',
        '30s',
      ]),
      4,
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('an idle timeout of 0 disables the idle watchdog', () async {
    // `LOCAL_CI_STEP_IDLE_MINUTES=0` is documented as "0 disables": the step
    // must then run until the hard ceiling, not be killed as instantly idle.
    final results = await runner(idle: 0, hard: 1).runPlan(planFor('silent'));

    expect(results.single.status, 'FAIL');
    expect(results.single.steps.single.timedOut, isTrue);
    expect(results.single.hung, isFalse);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a negative LOCAL_CI_STEP_IDLE_MINUTES is a usage error', () async {
    final directory = Directory.systemTemp.createTempSync('zuraffa_ci_idle_');
    addTearDown(() => directory.deleteSync(recursive: true));
    Process.runSync('git', <String>['-C', directory.path, 'init']);
    final workflows = Directory(p.join(directory.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: quick
on:
  pull_request:
jobs:
  quick:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
''');

    final result = await Process.run(
      Platform.resolvedExecutable,
      <String>[
        'run',
        p.join(Directory.current.path, 'bin', 'local_ci.dart'),
        '--repo',
        directory.path,
        '--quiet',
      ],
      environment: <String, String>{
        ...Platform.environment,
        'LOCAL_CI_STEP_IDLE_MINUTES': '-1',
      },
    );

    expect(result.exitCode, 2);
    expect(result.stderr.toString(),
        contains('LOCAL_CI_STEP_IDLE_MINUTES needs a non-negative integer'));
  }, timeout: const Timeout(Duration(seconds: 60)));

  group('disk floor', () {
    Directory cliRepo() {
      final directory = Directory.systemTemp.createTempSync('zuraffa_ci_disk_');
      Process.runSync('git', <String>['-C', directory.path, 'init']);
      final workflows =
          Directory(p.join(directory.path, '.github', 'workflows'))
            ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: disk
on:
  pull_request:
jobs:
  quick:
    runs-on: ${hostRunner()}
    steps:
      - run: echo ok
''');
      return directory;
    }

    test('a floor above the free space aborts with exit 4', () async {
      final directory = cliRepo();
      addTearDown(() => directory.deleteSync(recursive: true));

      expect(
        await runLocalCi(<String>[
          '--repo',
          directory.path,
          '--quiet',
          '--min-free-mb',
          '1000000000',
        ]),
        4,
      );
    });

    test('a floor of 0 disables the guard', () async {
      final directory = cliRepo();
      addTearDown(() => directory.deleteSync(recursive: true));

      expect(
        await runLocalCi(<String>[
          '--repo',
          directory.path,
          '--quiet',
          '--min-free-mb',
          '0',
        ]),
        0,
      );
    });

    test('freeDiskMb reads this volume', () {
      final free = freeDiskMb(Directory.systemTemp.path);

      expect(free, isNotNull);
      expect(free, greaterThan(0));
    });
  });
}
