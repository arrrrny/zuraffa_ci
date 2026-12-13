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

    test('an empty run says so instead of printing an empty table', () {
      expect(renderResults(const <JobResult>[]), contains('no jobs ran'));
    });
  });

  group('renderJson', () {
    test('carries the verdict, the timings and the plan', () {
      final decoded = jsonDecode(
        renderJson(
          repoRoot: '/repo',
          results: <JobResult>[result(jobId: 'analyze', seconds: 12)],
          plans: <WorkflowPlan>[],
        ),
      ) as Map<String, Object?>;

      expect(decoded['repo'], '/repo');
      expect(decoded['passed'], isTrue);
      expect(decoded['totalSeconds'], 12.0);
      expect(
        (decoded['jobs'] as List<Object?>).single,
        containsPair('status', 'PASS'),
      );
    });

    test('a red job makes the run not passed', () {
      final decoded = jsonDecode(
        renderJson(
          repoRoot: '/repo',
          results: <JobResult>[result(jobId: 'test', exitCode: 2)],
          plans: <WorkflowPlan>[],
        ),
      ) as Map<String, Object?>;

      expect(decoded['passed'], isFalse);
    });

    test('a continue-on-error failure does not make the run not passed', () {
      final decoded = jsonDecode(
        renderJson(
          repoRoot: '/repo',
          results: <JobResult>[
            result(jobId: 'advisory', exitCode: 2, continueOnError: true),
          ],
          plans: <WorkflowPlan>[],
        ),
      ) as Map<String, Object?>;

      expect(decoded['passed'], isTrue,
          reason: 'the CLI exits 0 when only advisory jobs fail');
    });

    test('an all-off-platform run is inconclusive, not a pass', () {
      final decoded = jsonDecode(
        renderJson(
          repoRoot: '/repo',
          results: <JobResult>[
            result(jobId: 'mac', offPlatform: true),
            result(jobId: 'windows', offPlatform: true),
          ],
          plans: <WorkflowPlan>[],
        ),
      ) as Map<String, Object?>;

      expect(decoded['passed'], isFalse,
          reason: 'the CLI exits 3 when every job is off-platform');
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
