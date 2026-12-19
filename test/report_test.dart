import 'dart:convert';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

JobResult result({
  required String jobId,
  Map<String, String> matrix = const <String, String>{},
  int exitCode = 0,
  List<String> notes = const <String>[],
  List<String> gaps = const <String>[],
  double seconds = 1.5,
  bool continueOnError = false,
  bool offPlatform = false,
}) {
  return JobResult(
    workflowFile: 'ci.yaml',
    jobId: jobId,
    matrix: matrix,
    notes: notes,
    gaps: gaps,
    seconds: seconds,
    continueOnError: continueOnError,
    offPlatform: offPlatform,
    steps: <StepResult>[
      StepResult(name: 'step', seconds: seconds, exitCode: exitCode),
    ],
  );
}

void main() {
  group('formatSeconds', () {
    test('renders sub-minute durations with a decimal', () {
      expect(formatSeconds(9.5), '9.5s');
      expect(formatSeconds(0.4), '0.4s');
    });

    test('renders minutes with a padded remainder', () {
      expect(formatSeconds(65), '1m05s');
      expect(formatSeconds(600), '10m00s');
    });
  });

  group('renderResults', () {
    test('shows one row per job, the verdict and the total', () {
      final text = renderResults(<JobResult>[
        result(jobId: 'analyze', seconds: 30),
        result(
          jobId: 'test',
          matrix: <String, String>{'shard': '1'},
          seconds: 90,
        ),
      ]);

      expect(text, contains('analyze'));
      expect(text, contains('test [shard=1]'));
      expect(text, contains('PASS'));
      expect(text, contains('local CI total: 2m00s'));
    });

    test('names the engine that produced the verdict', () {
      final text = renderResults(<JobResult>[result(jobId: 'analyze')]);

      expect(
        text,
        contains('local CI: zuraffa_ci $packageVersion'),
        reason:
            'a verdict only means what the engine means: 0.3.0 has no '
            r'$GITHUB_PATH, so its failures are its own (zuraffa_ci#54)',
      );
    });

    test('marks a failing job FAIL and surfaces its notes', () {
      final text = renderResults(<JobResult>[
        result(
          jobId: 'test',
          exitCode: 1,
          notes: <String>['upload: cannot run locally'],
        ),
      ]);

      expect(text, contains('FAIL'));
      expect(text, contains('cannot run locally'));
    });

    test('a job that ran but skipped a step is PARTIAL, not PASS', () {
      final text = renderResults(<JobResult>[
        result(
          jobId: 'partial',
          notes: <String>['step: skipped (unsupported)'],
          gaps: <String>['step: skipped (unsupported)'],
        ),
      ]);

      expect(text, contains('PARTIAL'));
    });

    test('an informational note alone does not make a job PARTIAL', () {
      final text = renderResults(<JobResult>[
        result(jobId: 'shard', notes: <String>['upload: staged 3 file(s)']),
      ]);

      expect(text, contains('PASS'));
      expect(text, isNot(contains('PARTIAL')));
    });

    test('a job whose every step was skipped is SKIPPED, not PASS', () {
      // The shape that lied: `mutation_gate_shards` behind an `if:` that
      // evaluated to false reported PASS in 1.2s, so a skipped sweep read as a
      // green mutation gate.
      final text = renderResults(<JobResult>[
        JobResult(
          workflowFile: 'ci.yaml',
          jobId: 'mutation_gate_shards [shard=0]',
          matrix: const <String, String>{'shard': '0'},
          notes: const <String>[],
          seconds: 1.2,
          steps: <StepResult>[
            StepResult(
              name: 'Scoped mutation sweep',
              seconds: 0,
              exitCode: null,
              skippedReason: 'steps.mutation_scope.outputs.required == true',
            ),
          ],
        ),
      ]);

      expect(text, contains('SKIPPED'));
      expect(text, isNot(contains('PASS')));
    });

    test('renders the exact table: leading blank line, header, rule, rows', () {
      // Exact lines, not `contains`: every separator and blank line is part of
      // the contract this output has with a human reading a red run.
      final lines = renderResults(<JobResult>[
        result(jobId: 'analyze', seconds: 30),
      ]).split('\n');

      expect(lines[0], '');
      // The engine sits directly above the table: a verdict is only readable
      // next to the release that produced it (zuraffa_ci#54).
      expect(lines[1], 'local CI: zuraffa_ci $packageVersion');
      expect(lines[2], 'job      verdict  duration');
      expect(lines[3], '-------  -------  --------');
      expect(lines[4], 'analyze  PASS     30.0s');
      expect(lines[5], '');
      expect(lines[6], 'local CI total: 30.0s');
      expect(lines[7], '');
    });

    test('an empty run says so instead of printing an empty table', () {
      expect(renderResults(const <JobResult>[]), contains('no jobs ran'));
    });
  });

  group('renderJson', () {
    test('carries the verdict, the timings and the plan', () {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[result(jobId: 'analyze', seconds: 12)],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;

      expect(decoded['repo'], '/repo');
      expect(decoded['passed'], isTrue);
      expect(decoded['totalSeconds'], 12.0);
      expect(decoded['engine'], packageVersion);
      expect(
        (decoded['jobs'] as List<Object?>).single,
        containsPair('status', 'PASS'),
      );
    });

    test('a red job makes the run not passed', () {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[result(jobId: 'test', exitCode: 2)],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;

      expect(decoded['passed'], isFalse);
    });

    test('a continue-on-error failure does not make the run not passed', () {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[
                    result(
                      jobId: 'advisory',
                      exitCode: 2,
                      continueOnError: true,
                    ),
                  ],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;

      expect(
        decoded['passed'],
        isTrue,
        reason: 'the CLI exits 0 when only advisory jobs fail',
      );
    });

    test('a skipped step carries its reason, a run step carries no key', () {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[
                    result(jobId: 'mixed'),
                    JobResult(
                      workflowFile: 'ci.yaml',
                      jobId: 'skipped',
                      matrix: const <String, String>{},
                      notes: const <String>[],
                      seconds: 0,
                      steps: <StepResult>[
                        StepResult(
                          name: 'skipped step',
                          seconds: 0,
                          exitCode: null,
                          skippedReason: 'if: false',
                        ),
                      ],
                    ),
                  ],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;

      final jobs = decoded['jobs'] as List<Object?>;
      final ran = (jobs[0] as Map<String, Object?>)['steps'] as List<Object?>;
      expect(ran.single, isNot(contains('skipped')));
      final skipped =
          (jobs[1] as Map<String, Object?>)['steps'] as List<Object?>;
      expect(skipped.single, containsPair('skipped', 'if: false'));
    });

    test('an all-off-platform run is inconclusive, not a pass', () {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[
                    result(jobId: 'mac', offPlatform: true),
                    result(jobId: 'windows', offPlatform: true),
                  ],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;

      expect(
        decoded['passed'],
        isFalse,
        reason: 'a run that graded nothing is inconclusive, not a pass',
      );
    });

    Map<String, Object?> stepJson(StepResult step) {
      final decoded =
          jsonDecode(
                renderJson(
                  repoRoot: '/repo',
                  results: <JobResult>[
                    JobResult(
                      workflowFile: 'ci.yaml',
                      jobId: 'test',
                      matrix: const <String, String>{},
                      notes: const <String>[],
                      seconds: step.seconds,
                      steps: <StepResult>[step],
                    ),
                  ],
                  plans: <WorkflowPlan>[],
                ),
              )
              as Map<String, Object?>;
      final job =
          (decoded['jobs'] as List<Object?>).single as Map<String, Object?>;
      return (job['steps'] as List<Object?>).single as Map<String, Object?>;
    }

    test('a clean step carries its flags as false and no test files', () {
      final step = stepJson(
        StepResult(name: 'dart test', seconds: 4, exitCode: 0),
      );

      expect(step['timedOut'], isFalse);
      expect(step['hung'], isFalse);
      expect(step['timedOutTests'], 0);
      expect(step, isNot(contains('timedOutTestFiles')));
    });

    test('a step killed by the step timeout is flagged, not just failed', () {
      final step = stepJson(
        StepResult(
          name: 'dart test',
          seconds: 45,
          exitCode: 124,
          timedOut: true,
        ),
      );

      expect(step['timedOut'], isTrue);
      expect(step['hung'], isFalse);
    });

    test('a step killed by the idle watchdog is flagged hung', () {
      final step = stepJson(
        StepResult(name: 'dart test', seconds: 900, exitCode: 137, hung: true),
      );

      expect(step['hung'], isTrue);
      expect(step['timedOut'], isFalse);
    });

    test('the expanded reporter names every timed-out test file', () {
      final step = stepJson(
        StepResult(
          name: 'dart test',
          seconds: 60,
          exitCode: 1,
          output: <String>[
            // b before a: the result is sorted, not encounter order.
            '00:02 +0 -2: test/b_test.dart: also slow [E]',
            '  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds.',
            '00:01 +0 -1: test/a_test.dart: slow [E]',
            '  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds.',
            '00:03 +1 -2: test/c_test.dart: asserts [E]',
            '  Expected: <1>',
            '    Actual: <2>',
            '00:04 +1 -2: Some tests failed.',
          ],
        ),
      );

      expect(step['timedOutTests'], 2);
      expect(step['timedOutTestFiles'], <String>[
        'test/a_test.dart',
        'test/b_test.dart',
      ]);
    });

    test('the GitHub reporter group names its timed-out file once', () {
      final step = stepJson(
        StepResult(
          name: 'dart test',
          seconds: 90,
          exitCode: 1,
          output: <String>[
            '::group::❌ test/x_test.dart: slow (failed)',
            'TimeoutException after 0:01:30.000000: Test timed out after 1 minutes, 30 seconds.',
            'dart:isolate  _RawReceivePort._handleMessage',
            'test/x_test.dart 42:7  main.<anonymous closure>',
            '::endgroup::',
            '::group::❌ test/x_test.dart: asserts (failed)',
            'Expected: <1>',
            '  Actual: <2>',
            '::endgroup::',
          ],
        ),
      );

      expect(step['timedOutTests'], 1);
      expect(step['timedOutTestFiles'], <String>['test/x_test.dart']);
    });

    test('a passing test after a timeout does not name a timed-out file', () {
      final step = stepJson(
        StepResult(
          name: 'dart test',
          seconds: 60,
          exitCode: 1,
          output: <String>[
            '00:02 +0 -2: test/b_test.dart: also slow [E]',
            '  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds.',
            '00:03 +5 -2: test/other_test.dart: passes fine',
            '00:04 +5 -3: test/c_test.dart: asserts [E]',
            '  Expected: <1>',
            '00:05 +5 -3: Some tests failed.',
          ],
        ),
      );

      expect(step['timedOutTests'], 1);
      expect(step['timedOutTestFiles'], <String>['test/b_test.dart']);
    });

    test('a passing reporter group does not join a timeout block', () {
      final step = stepJson(
        StepResult(
          name: 'dart test',
          seconds: 90,
          exitCode: 1,
          output: <String>[
            '::group::❌ test/x_test.dart: slow (failed)',
            'TimeoutException after 0:01:30.000000: Test timed out after 1 minutes, 30 seconds.',
            'dart:isolate  _RawReceivePort._handleMessage',
            'test/x_test.dart 42:7  main.<anonymous closure>',
            '::group::✅ test/other_test.dart: passes fine',
            'ran test/other_test.dart without a timeout',
            '::endgroup::',
          ],
        ),
      );

      expect(step['timedOutTests'], 1);
      expect(step['timedOutTestFiles'], <String>['test/x_test.dart']);
    });
  });

  group('renderPlan / renderScopeNotice', () {
    test('the plan names each job with its cost hint', () {
      final workflow = CiWorkflow(
        file: 'ci.yaml',
        name: 'ci',
        triggers: const <String>['pull_request'],
        jobs: const <String, CiJob>{},
      );
      final plan = WorkflowPlan(
        workflow: workflow,
        jobs: <PlannedJob>[
          PlannedJob(
            workflowFile: 'ci.yaml',
            matrix: const <String, String>{},
            job: CiJob(
              id: 'mutation_gate_shards',
              name: 'sweep',
              needs: const <String>[],
              matrix: const <String, List<String>>{},
              steps: <CiStep>[CiStep(name: 'sweep', run: 'echo hi')],
            ),
          ),
        ],
        notes: const <String>['test: skipped (no runnable step)'],
      );

      final text = renderPlan(<WorkflowPlan>[plan]);
      expect(text, contains('ci.yaml (1 job run(s))'));
      expect(text, contains('~hours'));
      expect(text, contains('! test: skipped'));
    });

    test('the plan line keeps its exact bullet and tilde', () {
      final workflow = CiWorkflow(
        file: 'ci.yaml',
        name: 'ci',
        triggers: const <String>['pull_request'],
        jobs: const <String, CiJob>{},
      );
      final plan = WorkflowPlan(
        workflow: workflow,
        jobs: <PlannedJob>[
          PlannedJob(
            workflowFile: 'ci.yaml',
            matrix: const <String, String>{},
            job: CiJob(
              id: 'analyze',
              name: 'analyze',
              needs: const <String>[],
              matrix: const <String, List<String>>{},
              steps: <CiStep>[CiStep(name: 'run', run: 'echo hi')],
            ),
          ),
        ],
        notes: const <String>[],
      );

      expect(
        renderPlan(<WorkflowPlan>[plan]),
        'ci.yaml (1 job run(s))\n  - analyze  ~under a minute to a few minutes\n',
      );
    });

    test('a workflow left out of the plan is named', () {
      CiWorkflow wf(String file) => CiWorkflow(
        file: file,
        name: file,
        triggers: const <String>['pull_request'],
        jobs: const <String, CiJob>{},
      );

      final notice = renderScopeNotice(
        <CiWorkflow>[wf('ci.yaml'), wf('docs-build.yml')],
        <WorkflowPlan>[
          WorkflowPlan(
            workflow: wf('ci.yaml'),
            jobs: const <PlannedJob>[],
            notes: const <String>[],
          ),
        ],
      );

      expect(notice, contains('docs-build.yml'));
      expect(notice, isNot(contains('ci.yaml')));
    });

    test('no notice when every workflow ran', () {
      final wf = CiWorkflow(
        file: 'ci.yaml',
        name: 'ci',
        triggers: const <String>['pull_request'],
        jobs: const <String, CiJob>{},
      );
      expect(
        renderScopeNotice(
          <CiWorkflow>[wf],
          <WorkflowPlan>[
            WorkflowPlan(
              workflow: wf,
              jobs: const <PlannedJob>[],
              notes: const <String>[],
            ),
          ],
        ),
        isEmpty,
      );
    });
  });
}
