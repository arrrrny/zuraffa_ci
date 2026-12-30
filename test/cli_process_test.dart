import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/paths.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The flat command's streams, captured from a real process.
///
/// Help and error text is written straight to the process stdout/stderr, which
/// an in-process test cannot see, so every assertion here runs the CLI for
/// real and reads what it printed.
Future<ProcessResult> cli(
  List<String> arguments, {
  Map<String, String>? environment,
}) => Process.run(Platform.resolvedExecutable, <String>[
  'run',
  'bin/local_ci.dart',
  ...arguments,
], environment: environment);

Future<String> packageRoot() async {
  final resolved = await Isolate.resolvePackageUri(
    Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
  );
  return Directory(resolved!.toFilePath()).parent.parent.path;
}

String hostRunner() => Platform.isMacOS
    ? 'macos-latest'
    : Platform.isWindows
    ? 'windows-latest'
    : 'ubuntu-latest';

/// A throwaway git repo carrying one committed workflow.
Directory gitRepo({String? workflow, bool commit = true}) {
  final repo = Directory.systemTemp.createTempSync('zuraffa_ci_proc_');
  void git(List<String> arguments) {
    final result = Process.runSync('git', <String>[
      '-C',
      repo.path,
      ...arguments,
    ]);
    if (result.exitCode != 0) {
      throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
    }
  }

  git(<String>['init', '-q']);
  git(<String>['config', 'user.email', 'agent@example.com']);
  git(<String>['config', 'user.name', 'agent']);
  final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
    ..createSync(recursive: true);
  File(p.join(workflows.path, 'pr.yaml'))
      .writeAsStringSync(workflow ?? simpleWorkflow());
  File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('one\n');
  if (commit) {
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'base']);
  }
  return repo;
}

String simpleWorkflow() =>
    '''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: echo hello
''';

void main() {
  test('an unknown flag names the flag and prints the usage', () async {
    final result = await cli(<String>['--not-a-flag']);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('Could not find an option named "--not-a-flag"'),
    );
    expect(
      result.stderr,
      contains('--repo'),
      reason: 'the parser usage follows the message',
    );
  });

  test(
    'a malformed LOCAL_CI_SECRETS is a usage error that names the fix',
    () async {
      final repo = gitRepo();
      addTearDown(() => repo.delete(recursive: true));
      final ProcessResult result = await cli(
        <String>['--repo', repo.path, '--plan'],
        environment: <String, String>{
          ...Platform.environment,
          'LOCAL_CI_SECRETS': '{bad',
        },
      );
      expect(
        result.exitCode,
        2,
        reason:
            'a malformed LOCAL_CI_SECRETS must exit 2, got: '
            '${result.stdout}\n${result.stderr}',
      );
      expect(result.stderr, contains('LOCAL_CI_SECRETS'));
      expect(result.stderr, contains('--> fix:'));
    },
  );

  test('--json without --quiet keeps stdout a single JSON document', () async {
    // zuraffa_ci#272: without --quiet the runner narration used to be written
    // to stdout before the JSON document, so jsonDecode(stdout) threw. The
    // regression asserts the stdout purity the issue requires.
    final repo = gitRepo();
    addTearDown(() => repo.delete(recursive: true));
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      <String>[
        'run',
        p.join(await packageRoot(), 'bin', 'local_ci.dart'),
        '--repo',
        repo.path,
        '--json',
      ],
      workingDirectory: repo.path,
    );
    final String stdout = result.stdout as String;
    expect(
      result.exitCode,
      0,
      reason: 'the fixture workflow must pass: $stdout\n${result.stderr}',
    );
    final Object? decoded = jsonDecode(stdout);
    expect(
      decoded,
      isA<Map<Object?, Object?>>(),
      reason: 'stdout must be exactly one JSON document, got: $stdout',
    );
    final doc = decoded as Map<Object?, Object?>;
    expect(doc['passed'], isTrue);
    expect(doc['engine'], isNotNull);
  });

  test('a directory that is not a repository is named', () async {
    final plain = Directory.systemTemp.createTempSync('zuraffa_ci_proc_plain_');
    addTearDown(() => plain.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', plain.path]);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('local_ci: not a git repository:'));
  });

  test('no workflow for the event names the searched directory', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    Directory(p.join(repo.path, '.github', 'workflows'))
        .deleteSync(recursive: true);
    final result = await cli(<String>['--repo', repo.path]);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains(
        'local_ci: no pull_request workflow found under '
        '${p.join(repo.resolveSymbolicLinksSync(), '.github/workflows')}',
      ),
    );
  });

  test('a job filter that matches nothing says the plan is empty', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    for (final extra in <List<String>>[
      <String>[],
      <String>['--run-off-platform'],
    ]) {
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--dry-run',
        '--job',
        'nope',
        ...extra,
      ]);
      expect(result.exitCode, 2, reason: 'extra: $extra');
      expect(result.stderr, contains('local_ci: the plan is empty'));
      expect(
        result.stderr,
        isNot(contains('no job targets')),
        reason: 'no job was planned, so no OS fallback happened ($extra)',
      );
    }
  });

  test('an all-foreign plan announces that it runs off-platform', () async {
    final foreign = Platform.isMacOS ? 'ubuntu-latest' : 'macos-latest';
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  elsewhere:
    runs-on: $foreign
    steps:
      - run: echo elsewhere
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--quiet']);
    expect(result.exitCode, 0);
    expect(
      result.stderr,
      contains(
        '[local_ci] no job targets ${Platform.operatingSystem}: running the '
        'plan off-platform instead of reporting INCONCLUSIVE-OFF-PLATFORM',
      ),
    );
  });

  test('--test-concurrency must be a positive integer', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    for (final value in <String>['0', 'abc']) {
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--test-concurrency',
        value,
      ]);
      expect(result.exitCode, 2, reason: 'value $value');
      expect(
        result.stderr,
        contains('local_ci: --test-concurrency needs a positive integer'),
      );
    }
  });

  test('--timeout must be a positive duration', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    for (final value in <String>['0', 'abc']) {
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--timeout',
        value,
      ]);
      expect(result.exitCode, 2, reason: 'value $value');
      expect(
        result.stderr,
        contains(
          'local_ci: --timeout/--step-timeout needs a positive duration',
        ),
      );
    }
  });

  test('--idle-timeout must be a positive duration', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    for (final value in <String>['0', 'abc']) {
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--idle-timeout',
        value,
      ]);
      expect(result.exitCode, 2, reason: 'value $value');
      expect(
        result.stderr,
        contains('local_ci: --idle-timeout needs a positive duration'),
      );
    }
  });

  test('--test-timeout must be a positive duration', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    for (final value in <String>['0', 'abc']) {
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--test-timeout',
        value,
      ]);
      expect(result.exitCode, 2, reason: 'value $value');
      expect(
        result.stderr,
        contains('local_ci: --test-timeout needs a positive duration'),
      );
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('the test-timeout env rewrites a bare dart test', () async {
    if (Platform.isWindows) return;
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: dart test
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    // A fake `dart` first on PATH records the arguments the step received:
    // the rewrite is only observable from the process it spawned.
    final fakeBin = Directory(p.join(repo.path, 'fakebin'))..createSync();
    final recorded = File(p.join(repo.path, 'dart-args.txt'));
    final shim = File(p.join(fakeBin.path, 'dart'))
      ..writeAsStringSync(
        '#!/bin/sh\nprintf "%s\\n" "\$@" > "${recorded.path}"\n',
      );
    Process.runSync('chmod', <String>['+x', shim.path]);

    final result = await cli(
      <String>['--repo', repo.path, '--quiet'],
      environment: <String, String>{
        ...Platform.environment,
        'PATH': '${fakeBin.path}:${Platform.environment['PATH']}',
        'LOCAL_CI_TEST_TIMEOUT': '90s',
      },
    );

    expect(result.exitCode, 0, reason: '${result.stderr}${result.stdout}');
    expect(
      recorded.readAsLinesSync(),
      containsAllInOrder(<String>['test', '--timeout', '90s']),
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a negative idle minutes env is a usage error', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(
      <String>['--repo', repo.path],
      environment: <String, String>{'LOCAL_CI_STEP_IDLE_MINUTES': '-1'},
    );
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains(
        'local_ci: LOCAL_CI_STEP_IDLE_MINUTES needs a non-negative integer',
      ),
    );
  });

  test('a non-numeric idle minutes env is a usage error', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(
      <String>['--repo', repo.path],
      environment: <String, String>{
        ...Platform.environment,
        'LOCAL_CI_STEP_IDLE_MINUTES': 'abc',
      },
    );
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains(
        'local_ci: LOCAL_CI_STEP_IDLE_MINUTES needs a non-negative integer',
      ),
    );
  });

  test('the idle minutes env is bounded by what a Duration can hold', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    // `Duration` stores microseconds in a signed 64-bit int: one minute past
    // this bound wraps the conversion, so it is refused instead.
    const maxMinutes = 0x7FFFFFFFFFFFFFFF ~/ Duration.microsecondsPerMinute;
    for (final value in <String>['5', '$maxMinutes']) {
      final result = await cli(
        <String>['--repo', repo.path, '--dry-run'],
        environment: <String, String>{'LOCAL_CI_STEP_IDLE_MINUTES': value},
      );
      expect(result.exitCode, 0, reason: 'value $value: ${result.stderr}');
    }
    final tooLarge = await cli(
      <String>['--repo', repo.path, '--dry-run'],
      environment: <String, String>{
        'LOCAL_CI_STEP_IDLE_MINUTES': '${maxMinutes + 1}',
      },
    );
    expect(tooLarge.exitCode, 2);
    expect(
      tooLarge.stderr,
      contains('local_ci: LOCAL_CI_STEP_IDLE_MINUTES is too large'),
    );
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('an empty idle minutes env keeps the default idle timeout', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    // `''` is a set-but-blank value: it must keep the runner's 15m default
    // instead of being a usage error. A guard that only tested `raw != null`
    // would parse the empty string and exit 2 here.
    final result = await cli(
      <String>['--repo', repo.path, '--dry-run'],
      environment: <String, String>{'LOCAL_CI_STEP_IDLE_MINUTES': ''},
    );
    expect(result.exitCode, 0, reason: 'exit 0: ${result.stderr}');
  });

  test(
    'a zero idle minutes env disables the watchdog without a usage error',
    () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      // The negative boundary: `0` is valid and disables the watchdog, so it
      // must stay distinguishable from the blank case above through the env
      // path.
      final result = await cli(
        <String>['--repo', repo.path, '--dry-run'],
        environment: <String, String>{'LOCAL_CI_STEP_IDLE_MINUTES': '0'},
      );
      expect(result.exitCode, 0, reason: 'exit 0: ${result.stderr}');
    },
  );

  test('--min-free-mb must be a non-negative integer', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--min-free-mb',
      '-1',
    ]);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('local_ci: --min-free-mb needs a non-negative integer'),
    );
  });

  test('a disk floor the volume cannot meet is exit 4 and named', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--min-free-mb',
      '999999999',
    ]);
    expect(result.exitCode, 4);
    expect(result.stderr, contains('[zuraffa_ci] DISK-FULL:'));
    expect(
      result.stderr,
      contains('floor (--min-free-mb / LOCAL_CI_MIN_FREE_MB)'),
    );
  });

  test('--parallel must be a positive integer', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--parallel', '0']);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('local_ci: --parallel/--jobs needs a positive integer'),
    );
  });

  test('--parallel on an uncommitted tree is named', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('dirty\n');
    final result = await cli(<String>['--repo', repo.path, '--parallel', '2']);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('local_ci: --parallel needs a committed tree'),
    );
    expect(result.stderr, contains('--merge-with'));
  });

  test('--optimal names the memory it budgeted with', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--optimal',
      '--dry-run',
    ]);
    expect(result.exitCode, 0);
    final line = (result.stderr as String)
        .split('\n')
        .firstWhere((line) => line.contains('--optimal chose'));
    final bytes = totalMemoryBytes();
    expect(bytes, isNotNull, reason: line);
    final match = RegExp(r'(-?\d+)GB RAM').firstMatch(line);
    expect(match, isNotNull, reason: line);
    expect(
      int.parse(match!.group(1)!),
      closeTo(bytes! / (1024 * 1024 * 1024), 1),
      reason: 'the printed ceiling is the machine memory, in GB',
    );
  });

  test('--merge-with announces the merged worktree', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final base =
        (Process.runSync('git', <String>[
                  '-C',
                  repo.path,
                  'rev-parse',
                  '--abbrev-ref',
                  'HEAD',
                ]).stdout
                as String)
            .trim();
    void git(List<String> arguments) =>
        Process.runSync('git', <String>['-C', repo.path, ...arguments]);
    git(<String>['checkout', '-qb', 'feature']);
    File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'feature']);
    git(<String>['checkout', '-q', base]);

    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--merge-with',
      'feature',
      '--dry-run',
    ]);
    expect(result.exitCode, 0);
    expect(
      result.stdout,
      contains('merged feature into a throwaway worktree:'),
    );
  });

  test('--merge-with uploads an artifact from the job temp dir', () async {
    // The issue's repro: with --merge-with the workspace is runnerTemp/merge
    // while ${{ runner.temp }} is runnerTemp/jobs/<job> -- a sibling, so the
    // artifact guard used to refuse the upload and the run exited 2.
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  prepare:
    runs-on: ${hostRunner()}
    steps:
      - run: echo prepared > "\$RUNNER_TEMP/prepared-workspace.tar.gz"
      - uses: actions/upload-artifact@v4
        with:
          name: prepared-workspace
          path: \${{ runner.temp }}/prepared-workspace.tar.gz
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    final base =
        (Process.runSync('git', <String>[
                  '-C',
                  repo.path,
                  'rev-parse',
                  '--abbrev-ref',
                  'HEAD',
                ]).stdout
                as String)
            .trim();
    void git(List<String> arguments) =>
        Process.runSync('git', <String>['-C', repo.path, ...arguments]);
    git(<String>['checkout', '-qb', 'feature']);
    File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('two\n');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'feature']);
    git(<String>['checkout', '-q', base]);

    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--merge-with',
      'feature',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('staged 1 file(s) as "prepared-workspace"'));
  });

  test('a merge conflict is named', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final base =
        (Process.runSync('git', <String>[
                  '-C',
                  repo.path,
                  'rev-parse',
                  '--abbrev-ref',
                  'HEAD',
                ]).stdout
                as String)
            .trim();
    void git(List<String> arguments) =>
        Process.runSync('git', <String>['-C', repo.path, ...arguments]);
    git(<String>['checkout', '-qb', 'theirs']);
    File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('theirs\n');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'theirs']);
    git(<String>['checkout', '-q', base]);
    File(p.join(repo.path, 'tracked.txt')).writeAsStringSync('ours\n');
    git(<String>['add', '-A']);
    git(<String>['commit', '-qm', 'ours']);

    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--merge-with',
      'theirs',
      '--dry-run',
    ]);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('merging theirs produced conflicts'));
  });

  test('a worktree that cannot be created is named', () async {
    // An unborn HEAD has no commit to check a worktree out at.
    final repo = gitRepo(commit: false);
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--merge-with',
      'HEAD',
    ]);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('local_ci: could not create the merge worktree'),
    );
  });

  test('--json prints one JSON document on stdout', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--quiet',
      '--json',
    ]);
    expect(result.exitCode, 0);
    expect(jsonDecode(result.stdout as String), isA<Map<String, Object?>>());
  });

  test('--json without --quiet stays one JSON document on stdout', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--json']);
    expect(result.exitCode, 0);
    // zuraffa_ci#272: bare --json must not leak runner narration, per-event
    // output or the engine header onto stdout, or stdout would hold more than
    // the one JSON document and jsonDecode would throw.
    final decoded = jsonDecode(result.stdout as String);
    expect(decoded, isA<Map<String, Object?>>());
  });

  test('the human report goes to stdout without --json', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path]);
    expect(result.exitCode, 0);
    expect(result.stdout, contains('verdict'));
  });

  test('a workflow cycle is a configuration error, named', () async {
    final repo = gitRepo(
      workflow: r'''
on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/b.yaml
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    File(p.join(repo.path, '.github', 'workflows', 'b.yaml'))
        .writeAsStringSync(r'''
on: [workflow_call]
jobs:
  back:
    uses: ./.github/workflows/pr.yaml
''');
    final result = await cli(<String>['--repo', repo.path]);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('local_ci: reusable workflow cycle'));
  });

  test('the plan names workflows with no local job', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    File(p.join(repo.path, '.github', 'workflows', 'other.yaml'))
        .writeAsStringSync('''
on: [pull_request]
jobs:
  other:
    runs-on: ${hostRunner()}
    steps:
      - run: echo other
''');
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--plan',
      '--job',
      'guard',
    ]);
    expect(result.exitCode, 0);
    expect(result.stdout, contains('workflows with no local job: other.yaml'));
  });

  test(
    'a pull_request workflow set is not replaced by parked workflows',
    () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      File(p.join(repo.path, '.github', 'workflows', 'parked.yaml'))
          .writeAsStringSync('''
name: parked
on:
  workflow_dispatch:
jobs:
  gate:
    runs-on: ${hostRunner()}
    steps:
      - run: echo parked
''');
      final result = await cli(<String>['--repo', repo.path, '--list']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('pr.yaml'));
      expect(result.stdout, isNot(contains('parked.yaml')));
    },
  );

  test('an empty --base ref is named', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(
      <String>['--repo', repo.path, '--base', ''],
      environment: <String, String>{'LOCAL_CI_MIN_FREE_MB': '0'},
    );
    expect(result.exitCode, 2);
    expect(result.stderr, contains('local_ci: --base needs a non-empty ref'));
  });

  test('--list names each job and flags the mutation sweeps', () async {
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: echo hello
  mutation_gate_shards:
    runs-on: ${hostRunner()}
    steps:
      - run: echo sweep
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--list']);
    expect(result.exitCode, 0);
    expect(result.stdout, contains('  guard\n'));
    expect(
      result.stdout,
      contains('  mutation_gate_shards (mutation sweep)\n'),
    );
  });

  test('--dry-run prints the plan it would run', () async {
    final repo = gitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--dry-run']);
    expect(result.exitCode, 0);
    expect(result.stdout, contains('pr.yaml (1 job run(s))'));
    expect(result.stdout, contains('  - guard'));
  });

  group('workflow progress', () {
    /// Durations differ between two runs of the same workflow; every other
    /// byte of the report must not.
    String scrub(String text) =>
        text.replaceAll(RegExp(r'\d+(?:\.\d+)?(?:ms|s)\b'), '<t>');

    test('--progress and --progress-file are accepted by the gate', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--dry-run',
        '--progress',
        'json',
        '--progress-file',
        p.join(repo.path, 'status.json'),
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    });

    test('an unknown --progress value is a usage error', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--progress',
        'loud',
        '--dry-run',
      ]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('--progress'));
    });

    test('--progress json streams JSON events and snapshots the run', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final snapshot = p.join(repo.path, 'status.json');
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--progress',
        'json',
        '--progress-file',
        snapshot,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');

      final lines = (result.stderr as String)
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      expect(lines, isNotEmpty);
      final events = <Map<String, Object?>>[
        for (final line in lines) jsonDecode(line) as Map<String, Object?>,
      ];
      expect(events.map((event) => event['operation']).toSet(), <String>{
        'local_ci',
      });
      expect(events.any((event) => event['phase'] == 'plan'), isTrue);
      expect(
        events.any(
          (event) =>
              event['event'] == 'progress' &&
              '${event['detail'] ?? ''}'.contains('step'),
        ),
        isTrue,
        reason: 'the active step reaches the stream',
      );

      final last =
          jsonDecode(File(snapshot).readAsStringSync()) as Map<String, Object?>;
      expect(last['event'], 'end');
      expect(last['outcome'], 'pass');
      expect(last['exitCode'], 0);
    });

    test('--progress none leaves stderr empty and stdout unchanged', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final snapshot = p.join(repo.path, 'status.json');
      final none = await cli(<String>[
        '--repo',
        repo.path,
        '--progress',
        'none',
      ]);
      final plain = await cli(<String>[
        '--repo',
        repo.path,
        '--progress',
        'plain',
        '--progress-file',
        snapshot,
      ]);

      expect(none.exitCode, 0);
      expect(none.stderr, isEmpty);
      expect(plain.stderr, isNotEmpty);
      expect(
        scrub(none.stdout as String),
        scrub(plain.stdout as String),
        reason: 'progress never touches stdout',
      );
      expect(File(snapshot).existsSync(), isTrue);
    }, timeout: const Timeout(Duration(seconds: 120)));

    test('a failed run snapshots a failing terminal event', () async {
      final repo = gitRepo(
        workflow:
            '''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: exit 1
''',
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      final snapshot = p.join(repo.path, 'status.json');
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--progress',
        'json',
        '--progress-file',
        snapshot,
      ]);

      expect(result.exitCode, 1);
      final last =
          jsonDecode(File(snapshot).readAsStringSync()) as Map<String, Object?>;
      expect(last['event'], 'end');
      expect(last['outcome'], 'fail');
      expect(last['exitCode'], 1);
    });

    test('--json on stdout stays one document', () async {
      final repo = gitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--json',
        '--progress',
        'json',
      ]);

      expect(result.exitCode, 0);
      expect(jsonDecode(result.stdout as String), isA<Map<String, Object?>>());
    });

    test('coverage resolves the outer off-platform environment', () async {
      final repo = Directory.systemTemp.createTempSync(
        'zuraffa_ci_coverage_env_',
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      Directory(p.join(repo.path, 'lib')).createSync();
      Directory(p.join(repo.path, 'test')).createSync();
      File(p.join(repo.path, 'lib', 'demo.dart'))
          .writeAsStringSync('int answer() {\n  return 42;\n}\n');
      File(p.join(repo.path, 'pubspec.yaml'))
          .writeAsStringSync('name: coverage_env\nversion: 1.0.0\n');
      File(p.join(repo.path, 'coverage-floor.txt'))
          .writeAsStringSync('100.0\n');
      File(p.join(repo.path, 'lcov.info'))
          .writeAsStringSync('SF:lib/demo.dart\nDA:2,0\nend_of_record\n');

      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          'run',
          p.join(await packageRoot(), 'bin', 'local_ci.dart'),
          'coverage',
          '--floor-file',
          'coverage-floor.txt',
          '--lcov-input',
          'lcov.info',
          '--progress',
          'none',
        ],
        workingDirectory: repo.path,
        environment: <String, String>{
          ...Platform.environment,
          'ZCI_OFF_PLATFORM': 'linux',
        },
      );

      expect(result.exitCode, 1, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stderr, contains('zci-off-platform-inconclusive'));
      expect(result.stderr, contains('calibrated for linux'));
    });

    test('app-gate forwards the outer off-platform environment', () async {
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_app_env_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Directory(p.join(repo.path, 'lib')).createSync();
      Directory(p.join(repo.path, 'test')).createSync();
      File(p.join(repo.path, 'lib', 'demo.dart'))
          .writeAsStringSync('int answer() {\n  return 42;\n}\n');
      File(p.join(repo.path, 'pubspec.yaml'))
          .writeAsStringSync('name: app_env\nversion: 1.0.0\n');
      File(p.join(repo.path, 'test', 'demo_test.dart'))
          .writeAsStringSync('void main() {}\n');
      File(p.join(repo.path, '.dart_tool', 'package_config.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('''
{
  "configVersion": 2,
  "packages": [
    {
      "name": "app_env",
      "rootUri": "../",
      "packageUri": "lib/",
      "languageVersion": "3.8"
    },
    {
      "name": "unrelated_dependency",
      "rootUri": "file:///tmp/unrelated_dependency",
      "packageUri": "lib/"
    }
  ]
}
''');
      final fakeBin = Directory(p.join(repo.path, 'fakebin'))..createSync();
      final shim = File(p.join(fakeBin.path, 'dart'))
        ..writeAsStringSync(r'''#!/bin/sh
if [ "$1" = "test" ]; then
  for argument in "$@"; do
    case "$argument" in
      --coverage=*) coverage=${argument#--coverage=} ;;
      /*_test.dart) printf '{}\n' > "$argument.vm.json" ;;
    esac
  done
  mkdir -p "$coverage/test"
  printf '{}\n' > "$coverage/test/demo_test.dart.vm.json"
  exit 0
fi
if [ "$1 $2" = "run coverage:format_coverage" ]; then
  packages=
  for argument in "$@"; do
    case "$argument" in
      --out=*) out=${argument#--out=} ;;
      --packages=*) packages=${argument#--packages=} ;;
    esac
  done
  if [ -z "$packages" ] || ! grep -q '"name":"app_env"' "$packages" || grep -q 'unrelated_dependency' "$packages"; then
    echo 'formatter did not receive the measured-package-only config' >&2
    exit 2
  fi
  printf 'SF:lib/demo.dart\nDA:2,0\nend_of_record\n' > "$out"
  exit 0
fi
exit 0
''');
      Process.runSync('chmod', <String>['+x', shim.path]);

      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          'run',
          p.join(await packageRoot(), 'bin', 'local_ci.dart'),
          'app-gate',
          '--skip',
          'format',
          '--skip',
          'analyze',
          '--skip',
          'manifest',
          '--skip',
          'audit',
          '--skip',
          'tdd',
          '--skip',
          'xray-020',
          '--skip',
          'xray-e2e',
          '--skip',
          'mutation',
          '--progress',
          'none',
        ],
        workingDirectory: repo.path,
        environment: <String, String>{
          ...Platform.environment,
          'PATH': '${fakeBin.path}:${Platform.environment['PATH'] ?? ''}',
          'ZCI_OFF_PLATFORM': 'linux',
        },
      );

      expect(result.exitCode, 1, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stderr, contains('zci-off-platform-inconclusive'));
      expect(result.stderr, contains('calibrated for linux'));
    });
  });

  test('a step finds the pub cache bin on a minimal PATH', () async {
    // `dart pub global activate` installs into the pub cache bin, and a lane
    // shell sources no rc to add it: the runner must put it on the step PATH
    // itself (zuraffa_ci#170).
    final expected = pubCacheBin(Platform.environment);
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  guard:
    runs-on: ${hostRunner()}
    steps:
      - run: |
          case ":\$PATH:" in
            *":$expected:"*) echo found ;;
            *) echo "missing $expected from \$PATH"; exit 1 ;;
          esac
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));

    final result = await cli(
      <String>['--repo', repo.path],
      environment: <String, String>{'PATH': '/usr/bin:/bin'},
    );

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  // The exit-code precedence (zuraffa_ci#336): a real blocking failure must
  // outrank a hung job — a red run is never reported as the inconclusive 4.
  // The hung job is advisory (continue-on-error) so the plan reaches the
  // blocking job and both verdicts are in the results — the bug's shape.
  test(
    'a blocking failure outranks a hung job: exit 1, not the inconclusive 4',
    () async {
      final repo = gitRepo(
        workflow:
            '''
on: [pull_request]
jobs:
  hang:
    runs-on: ${hostRunner()}
    continue-on-error: true
    steps:
      - run: sleep 30
  fail:
    runs-on: ${hostRunner()}
    steps:
      - run: exit 1
''',
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--idle-timeout',
        '5',
      ]);
      expect(
        result.exitCode,
        1,
        reason:
            'a blocking failure must outrank the hang (got ${result.exitCode})',
      );
    },
  );

  test('a hung job alone is exit 4 and inconclusive', () async {
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  hang:
    runs-on: ${hostRunner()}
    steps:
      - run: sleep 30
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>[
      '--repo',
      repo.path,
      '--quiet',
      '--idle-timeout',
      '5',
    ]);
    expect(result.exitCode, 4);
  });

  test('a blocking job alone is exit 1', () async {
    final repo = gitRepo(
      workflow:
          '''
on: [pull_request]
jobs:
  fail:
    runs-on: ${hostRunner()}
    steps:
      - run: exit 1
''',
    );
    addTearDown(() => repo.deleteSync(recursive: true));
    final result = await cli(<String>['--repo', repo.path, '--quiet']);
    expect(result.exitCode, 1);
  });

  test(
    'a calibration-only failure stays exit 3 (the reorder leaves it alone)',
    () async {
      final foreign = Platform.isMacOS ? 'ubuntu-latest' : 'macos-latest';
      final repo = gitRepo(
        workflow:
            '''
on: [pull_request]
jobs:
  calib:
    runs-on: $foreign
    steps:
      - run: |
          echo zci-off-platform-inconclusive
          exit 1
''',
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      final result = await cli(<String>[
        '--repo',
        repo.path,
        '--quiet',
        '--run-off-platform',
      ]);
      expect(
        result.exitCode,
        3,
        reason:
            'calibration-only must stay inconclusive (got ${result.exitCode})',
      );
    },
  );
}
