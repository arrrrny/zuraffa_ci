import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory repo;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_plan_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'pr_ci.yaml'))
        .writeAsStringSync(File('test/fixtures/pr_ci.yaml').readAsStringSync());
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() => repo.deleteSync(recursive: true));

  test('the mutation sweep is left out by default and named in the notes', () {
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);
    final ids = plan.jobs.map((job) => job.job.id).toList();

    expect(ids, isNot(contains('mutation_gate_shards')));
    expect(
      plan.notes.join('\n'),
      contains('mutation_gate_shards: skipped (mutation sweep'),
    );
  });

  test('--include-mutation adds every shard of the sweep', () {
    final plan = PlanBuilder(includeMutationSweeps: true)
        .buildForWorkflow(workflow);
    final shards = plan.jobs.where(
      (job) => job.job.id == 'mutation_gate_shards',
    );

    expect(shards, hasLength(2));
    expect(
      shards.map((job) => job.label),
      containsAll(<String>[
        'mutation_gate_shards [shard=0]',
        'mutation_gate_shards [shard=1]',
      ]),
    );
  });

  test('a matrix job expands to one plan entry per combination', () {
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);
    final matrixEntries = plan.jobs.where((job) => job.job.id == 'matrix_job');

    expect(matrixEntries, hasLength(2));
    expect(
      matrixEntries.map((job) => job.label),
      containsAll(<String>['matrix_job [sdk=3.5]', 'matrix_job [sdk=3.6]']),
    );
  });

  test('a needs target is ordered before its dependent', () {
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);
    final guardIndex = plan.jobs.indexWhere((job) => job.job.id == 'guard');
    final matrixIndex = plan.jobs.indexWhere(
      (job) => job.job.id == 'matrix_job',
    );

    expect(guardIndex, isNonNegative);
    expect(guardIndex, lessThan(matrixIndex));
  });

  test('--job restricts the plan to the named ids', () {
    final plan = PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: <String>{'guard'},
    ).buildForWorkflow(workflow);

    expect(plan.jobs.map((job) => job.job.id), <String>['guard']);
  });

  test('a job whose needs is not selected is annotated, not rushed', () {
    final plan = PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: <String>{'matrix_job'},
    ).buildForWorkflow(workflow);

    expect(
      plan.notes.join('\n'),
      contains('its `needs: guard` job is not in this run'),
    );
  });

  test('a job that grades a sweep is skipped while the sweeps are off', () {
    // The real shape: `mutation_gate` reads the report `mutation_gate_shards`
    // writes. Planning the grader alone would fail on a missing report that
    // this run never refused to produce.
    final grader = CiJob(
      id: 'mutation_gate',
      name: 'gate',
      needs: <String>['mutation_gate_shards'],
      matrix: <String, List<String>>{},
      steps: <CiStep>[CiStep(name: 'grade', run: 'echo grading')],
    );
    final withGrader = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{...workflow.jobs, 'mutation_gate': grader},
    );

    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(withGrader);

    expect(
      plan.jobs.map((job) => job.job.id),
      isNot(contains('mutation_gate')),
    );
    expect(
      plan.notes.join('\n'),
      contains(
        'mutation_gate: skipped (it grades a mutation sweep that is off)',
      ),
    );
  });

  test('the mutation preset keeps the sweeps and drops everything else', () {
    final plan = PlanBuilder(
      includeMutationSweeps: true,
      mutationOnly: true,
    ).buildForWorkflow(workflow);

    expect(plan.jobs.map((job) => job.job.id).toSet(), <String>{
      'mutation_gate_shards',
    }, reason: 'the fixture\'s only mutation job is the sweep');
    expect(plan.notes.join('\n'), contains('not a mutation job'));
  });

  test('cost hints separate the hours-long sweeps from the fast gates', () {
    final plan = PlanBuilder(includeMutationSweeps: true)
        .buildForWorkflow(workflow);
    final sweep = plan.jobs.firstWhere(
      (job) => job.job.id == 'mutation_gate_shards',
    );
    final guard = plan.jobs.firstWhere((job) => job.job.id == 'guard');

    expect(sweep.costHint, 'hours');
    expect(guard.costHint, isNot('hours'));
  });

  test('a job targeting another OS is marked off-platform', () {
    final offPlatform = CiJob(
      id: 'mac',
      name: 'mac',
      needs: const <String>[],
      runsOn: const <String>['macos-14'],
      matrix: const <String, List<String>>{},
      steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
    );
    final workflow = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'mac': offPlatform},
    );

    final plan = PlanBuilder(
      includeMutationSweeps: false,
      hostOs: 'linux',
    ).buildForWorkflow(workflow);

    expect(plan.jobs.single.offPlatform, isTrue);
  });

  test('a job whose runs-on matches the host stays on-platform', () {
    final onPlatform = CiJob(
      id: 'linux',
      name: 'linux',
      needs: const <String>[],
      runsOn: const <String>['ubuntu-latest'],
      matrix: const <String, List<String>>{},
      steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
    );
    final workflow = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'linux': onPlatform},
    );

    final plan = PlanBuilder(
      includeMutationSweeps: false,
      hostOs: 'linux',
    ).buildForWorkflow(workflow);

    expect(plan.jobs.single.offPlatform, isFalse);
  });

  test(
    '--run-off-platform runs a foreign job and names the OS it targeted',
    () {
      // The fleet's pure-Dart packages gate on `ubuntu-latest`, so on a macOS
      // host every job was INCONCLUSIVE-OFF-PLATFORM and a local run graded
      // nothing. Opting in must execute the job and keep the target OS on the
      // plan entry, which is what the report uses to label the verdict.
      final linux = CiJob(
        id: 'linux',
        name: 'linux',
        needs: const <String>[],
        runsOn: const <String>['ubuntu-latest'],
        matrix: const <String, List<String>>{},
        steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
      );
      final workflow = CiWorkflow(
        file: 'ci.yaml',
        name: 'ci',
        triggers: const <String>['pull_request'],
        jobs: <String, CiJob>{'linux': linux},
      );

      final plan = PlanBuilder(
        includeMutationSweeps: false,
        hostOs: 'macos',
        runOffPlatform: true,
      ).buildForWorkflow(workflow);

      expect(plan.jobs.single.offPlatform, isFalse);
      expect(plan.jobs.single.foreignOs, 'linux');
    },
  );

  test('--run-off-platform leaves an on-platform job without a foreign OS', () {
    final linux = CiJob(
      id: 'linux',
      name: 'linux',
      needs: const <String>[],
      runsOn: const <String>['ubuntu-latest'],
      matrix: const <String, List<String>>{},
      steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
    );
    final workflow = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'linux': linux},
    );

    final plan = PlanBuilder(
      includeMutationSweeps: false,
      hostOs: 'linux',
      runOffPlatform: true,
    ).buildForWorkflow(workflow);

    expect(plan.jobs.single.offPlatform, isFalse);
    expect(
      plan.jobs.single.foreignOs,
      isNull,
      reason: 'runs-on matches this host, so nothing is being overridden',
    );
  });

  test('runs-on can name the OS through a matrix value', () {
    final matrixed = CiJob(
      id: 'build',
      name: 'build',
      needs: const <String>[],
      runsOn: const <String>[r'${{ matrix.os }}'],
      matrix: const <String, List<String>>{
        'os': <String>['ubuntu-latest', 'macos-14'],
      },
      steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
    );
    final workflow = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{'build': matrixed},
    );

    final plan = PlanBuilder(
      includeMutationSweeps: false,
      hostOs: 'linux',
    ).buildForWorkflow(workflow);

    expect(plan.jobs.map((job) => job.offPlatform), <bool>[false, true]);
  });

  test('build() drops workflows that end up with no job', () {
    final onlySweep = CiWorkflow(
      file: 'sweep.yaml',
      name: 'sweep',
      triggers: const <String>['pull_request'],
      jobs: workflow.jobs.values
          .where((job) => job.isMutationSweep)
          .fold<Map<String, CiJob>>(
            <String, CiJob>{},
            (map, job) => map..[job.id] = job,
          ),
    );

    expect(
      PlanBuilder(includeMutationSweeps: false).build(<CiWorkflow>[onlySweep]),
      isEmpty,
    );
  });

  CiJob plainJob(String id, {List<String> needs = const <String>[]}) => CiJob(
    id: id,
    name: id,
    needs: needs,
    matrix: const <String, List<String>>{},
    steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
  );

  PlannedJob planned(String id) => PlannedJob(
    workflowFile: 'ci.yaml',
    job: plainJob(id),
    matrix: const <String, String>{},
  );

  test('every cost-hint branch is reached by its own keyword', () {
    expect(planned('mutation_scope').costHint, 'tens of minutes');
    expect(planned('coverage_report').costHint, 'tens of minutes');
    expect(planned('scaffold_app').costHint, 'minutes (spawns compilers)');
    expect(planned('compiles_demo').costHint, 'minutes (spawns compilers)');
    expect(planned('smoke_check').costHint, 'minutes (spawns compilers)');
    expect(planned('unit_tests').costHint, 'under a minute to a few minutes');
  });

  test('a needs cycle terminates and plans every job exactly once', () {
    final cyclic = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{
        'a': plainJob('a', needs: <String>['b']),
        'b': plainJob('b', needs: <String>['a']),
      },
    );

    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(cyclic);

    expect(plan.jobs.map((job) => job.job.id).toList()..sort(), <String>[
      'a',
      'b',
    ]);
  });

  test('a need is visited before the job that needs it', () {
    final ordered = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{
        'app': plainJob('app', needs: <String>['lib']),
        'lib': plainJob('lib'),
      },
    );

    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(ordered);

    expect(plan.jobs.map((job) => job.job.id).toList(), <String>['lib', 'app']);
  });

  test('a job with no runnable step is skipped with a note', () {
    final empty = CiWorkflow(
      file: 'ci.yaml',
      name: 'ci',
      triggers: const <String>['pull_request'],
      jobs: <String, CiJob>{
        'noop': CiJob(
          id: 'noop',
          name: 'noop',
          needs: const <String>[],
          matrix: const <String, List<String>>{},
          steps: <CiStep>[CiStep(name: 'uses', uses: 'actions/checkout@v4')],
        ),
      },
    );

    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(empty);

    expect(plan.jobs, isEmpty);
    expect(plan.notes, <String>['noop: skipped (no runnable step)']);
  });

  test('the sweep-skip note names the exact flag', () {
    final plan = PlanBuilder(includeMutationSweeps: false)
        .buildForWorkflow(workflow);

    expect(
      plan.notes,
      contains(
        'mutation_gate_shards: skipped (mutation sweep — pass '
        '--include-mutation to run it)',
      ),
    );
  });

  group('mutation scope (#168)', () {
    CiJob mutationJob(
      String id,
      List<String> commands, {
      Map<String, List<String>> matrix = const <String, List<String>>{},
    }) => CiJob(
      id: id,
      name: id,
      needs: const <String>[],
      matrix: matrix,
      steps: <CiStep>[
        for (final command in commands) CiStep(name: command, run: command),
      ],
    );

    test('a shard fan-out is full scope', () {
      expect(
        mutationScopeOf(
          mutationJob(
            'mutation',
            <String>[
              'dart run zuraffa_mutation_gate:zmutation_gate --run '
                  'mutation-scope.xml --shard 0/32',
            ],
            matrix: const <String, List<String>>{
              'shard': <String>['0', '1'],
            },
          ),
        ),
        MutationScope.full,
      );
    });

    test('a changed-only sweep is changed scope', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'dart run zuraffa_mutation_gate:zmutation_gate --auto-scope '
                '--changed-only',
          ]),
        ),
        MutationScope.changed,
      );
    });

    test('a changed slice stays changed when it is sharded', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --changed-since origin/master --shard 0/4',
          ]),
        ),
        MutationScope.changed,
      );
    });

    test('an aggregate grader is not a sweep', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation-gate', <String>[
            'dart run zuraffa_mutation_gate:zmutation_gate '
                '--aggregate-shards mutation-out --shards 32',
          ]),
        ),
        MutationScope.none,
      );
    });

    test('a mutation-shaped job with an unreadable command is full scope', () {
      expect(
        mutationScopeOf(
          mutationJob(
            'mutation_gate_shards',
            <String>['echo sweeping'],
            matrix: const <String, List<String>>{
              'shard': <String>['0', '1'],
            },
          ),
        ),
        MutationScope.full,
        reason: 'an unknown sweep is never assumed to be a changed slice',
      );
    });

    test('a plain job is no mutation', () {
      expect(
        mutationScopeOf(mutationJob('test', <String>['dart test -j 2'])),
        MutationScope.none,
      );
    });

    test('a full sweep on the same line outweighs a changed slice', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --changed-only && zmutation_gate --run scope.xml',
          ]),
        ),
        MutationScope.full,
      );
    });

    test('a changed-slice mention in a comment is not a command', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --run scope.xml; # TODO: switch to --changed-only',
          ]),
        ),
        MutationScope.full,
      );
    });

    test('an emitted changed config is a changed slice', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --emit-changed-config mutation-out/changed.xml',
          ]),
        ),
        MutationScope.changed,
      );
    });

    test('the mutation_test aliases are mutation commands', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>['mutation_test --changed-only']),
        ),
        MutationScope.changed,
      );
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zuraffa_mutation_test --run mutation-scope.xml',
          ]),
        ),
        MutationScope.full,
      );
    });

    test('a compile of a mutation binary is not a mutation sweep (#232)', () {
      expect(
        mutationScopeOf(
          mutationJob('build', <String>[
            'dart compile exe bin/mutation_test.dart',
            'dart compile exe bin/zuraffa_mutation_test.dart',
          ]),
        ),
        MutationScope.none,
        reason: 'dart compile builds the binary; it runs no mutation (#232)',
      );
    });

    test(
      'a mutation-named job that only compiles a binary is not a sweep (#232)',
      () {
        expect(
          mutationScopeOf(
            mutationJob('mutation', <String>[
              'dart compile exe bin/mutation_test.dart',
            ]),
          ),
          MutationScope.none,
          reason: 'compiling is not sweeping (#232)',
        );
      },
    );

    test('a compile beside a real sweep still runs full (#232)', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'dart compile exe bin/mutation_test.dart',
            'zuraffa_mutation_test --run mutation-scope.xml',
          ]),
        ),
        MutationScope.full,
        reason: 'the sweep step still classifies the job (#232)',
      );
    });

    test('a compile of a non-mutation binary is not skipped (#232)', () {
      expect(
        mutationScopeOf(
          mutationJob('build', <String>[
            'dart compile exe bin/app.dart',
            'dart test -j 2',
          ]),
        ),
        MutationScope.none,
        reason: 'a plain compile and test are not mutation work (#232)',
      );
    });

    test('a compile with a global flag before the subcommand is not a sweep (#241)', () {
      expect(
        mutationScopeOf(
          mutationJob('build', <String>[
            'dart --enable-vm-service compile exe bin/mutation_test.dart',
          ]),
        ),
        MutationScope.none,
        reason: 'dart global flags precede compile; the step still builds, never runs a mutation (#241)',
      );
    });

    test('the repro build job compiles mutation binaries but sweeps nothing (#232)', () {
      File(p.join(repo.path, '.github', 'workflows', 'dart.yml'))
          .writeAsStringSync('''
name: dart
on:
  push:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Compile binary
        run: |
          dart compile exe bin/mutation_test.dart
          dart compile exe bin/zuraffa_mutation_test.dart
''');
      final workflow = WorkflowLoader(repo.path)
          .loadAll()
          .firstWhere((w) => w.file.endsWith('dart.yml'));
      final plan = PlanBuilder(includeMutationSweeps: false)
          .buildForWorkflow(workflow);
      final build = plan.jobs.single;
      expect(build.job.id, 'build');
      expect(
        mutationScopeOf(build.job),
        MutationScope.none,
        reason: 'the dart.yml build job compiles; it runs no sweep (#232)',
      );
    });

    test('the certification decision is not a sweep', () {
      expect(
        mutationScopeOf(
          mutationJob('certify', <String>[
            'zmutation_gate certify --head HEAD',
          ]),
        ),
        MutationScope.none,
      );
    });

    test('a step with no command is skipped', () {
      final job = CiJob(
        id: 'mutation',
        name: 'mutation',
        needs: const <String>[],
        matrix: const <String, List<String>>{},
        steps: <CiStep>[
          CiStep(name: 'checkout', uses: 'actions/checkout@v4'),
          CiStep(name: 'sweep', run: 'zmutation_gate --changed-only'),
        ],
      );

      expect(mutationScopeOf(job), MutationScope.changed);
    });

    test('a sweep of an emitted changed config is changed scope', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation-diff', <String>[
            'dart run zuraffa_mutation_gate:zmutation_gate "\${args[@]}" \\\n'
                '  --emit-changed-config changed-scope.xml \\\n'
                '  --base "\$BASE" --head HEAD',
            'dart run mutation_test -f all -o mutation-out changed-scope.xml',
            'dart run zuraffa_mutation_gate:zmutation_gate \\\n'
                '  --config changed-scope.xml \\\n'
                '  --report mutation-out/mutation-test.xunit.xml \\\n'
                '  --require-report \\\n'
                '  --min-kill-rate "\$MIN_KILL_RATE"',
            'dart run zuraffa_mutation_gate:zmutation_gate tree-guard --restore',
          ]),
        ),
        MutationScope.changed,
        reason: 'the sweep consumes the changed scope emitted earlier',
      );
      expect(
        mutationScopeOf(
          mutationJob('mutation-diff', <String>[
            'zmutation_gate --emit-changed-config=changed-scope.xml',
            'mutation_test --config=changed-scope.xml',
          ]),
        ),
        MutationScope.changed,
        reason: 'the = form names the same emitted scope',
      );
    });

    test('a tree-guard restore is not a sweep', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'dart run zuraffa_mutation_gate:zmutation_gate tree-guard --restore',
          ]),
        ),
        MutationScope.none,
        reason: 'it restores the tree the sweep mutated; it mutates nothing',
      );
    });

    test('a shard sweep of a shard config is still full scope', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation-shards', <String>[
            'dart run zuraffa_mutation_gate:zmutation_gate \\\n'
                '  --config "shard-\$SHARD.xml" --list-scope',
            'dart run mutation_test -f all -o shard-out "shard-\$SHARD.xml"',
          ]),
        ),
        MutationScope.full,
        reason: 'a shard config was never emitted as a changed scope',
      );
    });

    test('a continuation inside a comment does not swallow the next line', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --emit-changed-config changed-scope.xml',
            '# explain \\\nzmutation_gate --run mutation-scope.xml',
          ]),
        ),
        MutationScope.full,
        reason: 'bash ends a comment at the newline; the sweep still runs',
      );
    });

    test('a continuation split inside a flag still reads as one command', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --changed-\\\nonly',
          ]),
        ),
        MutationScope.changed,
      );
    });

    test('a trailing continuation still classifies its command', () {
      expect(
        mutationScopeOf(
          mutationJob('gate', <String>['zmutation_gate --run scope.xml \\']),
        ),
        MutationScope.full,
      );
    });

    test('a quoted emitted path is matched whole, not by its first word', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --emit-changed-config "changed scope.xml"',
            'zmutation_gate --run all.xml --label=changed',
          ]),
        ),
        MutationScope.full,
        reason: 'a label equal to the first word is not the emitted path',
      );
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'zmutation_gate --emit-changed-config "changed scope.xml"',
            'zmutation_gate --report "changed report" --run all.xml',
          ]),
        ),
        MutationScope.full,
        reason: 'the report shares only a word with the emitted path',
      );
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            "zmutation_gate --emit-changed-config 'changed scope.xml'",
            'mutation_test --config "changed scope.xml"',
          ]),
        ),
        MutationScope.changed,
        reason: 'the quoted path is consumed whole',
      );
    });

    test(
      'an echo that merely names a mutation package is not a sweep (#339)',
      () {
        expect(
          mutationScopeOf(
            mutationJob('verify', <String>[
              'echo "coverage: zuraffa_mutation_gate \$COVERED / \$TOTAL executable '
                  'lines (\$PCT%) < floor \$FLOOR%"',
            ]),
          ),
          MutationScope.none,
          reason: 'an echo argument is text, not an invocation (#339)',
        );
      },
    );

    test(
      'a printf that merely names a mutation package is not a sweep (#339)',
      () {
        expect(
          mutationScopeOf(
            mutationJob('verify', <String>[
              "printf 'coverage: zuraffa_mutation_gate %s/%s lines\\n' "
                  '\$COVERED \$TOTAL',
            ]),
          ),
          MutationScope.none,
          reason: 'a printf argument is text, not an invocation (#339)',
        );
      },
    );

    test('a real sweep beside an echo mentioning the package still runs full (#339)', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'echo "coverage: zuraffa_mutation_gate \$COVERED / \$TOTAL"',
            'dart run zuraffa_mutation_gate:zmutation_gate --run '
                'mutation-scope.xml --shard 0/4',
          ]),
        ),
        MutationScope.full,
        reason: 'the real sweep still classifies full beside the echo (#339)',
      );
    });

    test('a changed-only sweep beside an echo stays changed (#339)', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'echo "coverage: zuraffa_mutation_gate \$COVERED / \$TOTAL"',
            'zmutation_gate --changed-only',
          ]),
        ),
        MutationScope.changed,
        reason:
            'the changed slice still classifies changed beside the echo (#339)',
      );
    });

    test(
      'a dart run of a script path naming the package is not a sweep (#339)',
      () {
        expect(
          mutationScopeOf(
            mutationJob('verify', <String>[
              'dart run bin/zuraffa_mutation_gate_example.dart',
            ]),
          ),
          MutationScope.none,
          reason: 'a script path is not a mutation invocation (#339)',
        );
      },
    );

    test(
      'a dart run script path beside a real sweep still runs full (#339)',
      () {
        expect(
          mutationScopeOf(
            mutationJob('mutation', <String>[
              'dart run bin/zuraffa_mutation_gate_example.dart',
              'dart run zuraffa_mutation_gate:zmutation_gate --run '
                  'mutation-scope.xml --shard 0/4',
            ]),
          ),
          MutationScope.full,
          reason: 'the real sweep still classifies full beside the script path (#339)',
        );
      },
    );

    test('a script-path invocation of the real gate ratchet still classifies full (#385)', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'dart run bin/zmutation_gate.dart ratchet --budget 100 '
                '--max-files 10',
          ]),
        ),
        MutationScope.full,
        reason: 'the real gate CLI swept by script path is a sweep (#385)',
      );
    });

    test('a script-path tree-guard restore is not a sweep (#385)', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            'dart run bin/zmutation_gate.dart tree-guard --restore',
          ]),
        ),
        MutationScope.none,
        reason:
            'it restores the tree the sweep mutated; it mutates nothing (#385)',
      );
    });

    test('a script-path certify is not a sweep (#385)', () {
      expect(
        mutationScopeOf(
          mutationJob('certify', <String>[
            'dart run bin/zmutation_gate.dart certify --head HEAD',
          ]),
        ),
        MutationScope.none,
        reason: 'the certification decision reads evidence; it mutates nothing (#385)',
      );
    });

    test('a `: ` shell no-op stub before a sweep still classifies full', () {
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            ': zmutation_gate --run mutation-scope.xml',
          ]),
        ),
        MutationScope.full,
        reason: 'the no-op names the command it stubs',
      );
      expect(
        mutationScopeOf(
          mutationJob('mutation', <String>[
            ': dart run zuraffa_mutation_gate:zmutation_gate --run '
                'mutation-scope.xml',
          ]),
        ),
        MutationScope.full,
        reason: 'a stubbed `dart run` invocation is still a sweep',
      );
    });

    test('a lone `:` no-op invokes no mutation command', () {
      expect(
        mutationScopeOf(mutationJob('mutation', <String>[':'])),
        MutationScope.none,
      );
    });
  });
}
