import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  group('WorkflowRun', () {
    final created = DateTime.utc(2026, 9, 15, 8, 0, 0);

    WorkflowRun run({
      String status = 'completed',
      String? conclusion = 'success',
      String? headBranch = 'main',
      List<int> pullRequestNumbers = const <int>[],
      int? workflowId = 11,
    }) => WorkflowRun(
      id: 1,
      workflowId: workflowId,
      name: 'CI Gate',
      headBranch: headBranch,
      status: status,
      conclusion: conclusion,
      createdAt: created,
      pullRequestNumbers: pullRequestNumbers,
    );

    test('queued, in_progress and waiting runs hold a runner slot', () {
      for (final status in <String>['queued', 'in_progress', 'waiting']) {
        expect(
          run(status: status).active,
          isTrue,
          reason: '$status is an active run',
        );
      }
    });

    test('completed, cancelled, failure and unknown runs are not active', () {
      for (final status in <String>[
        'completed',
        'cancelled',
        'failure',
        'unknown',
        '',
      ]) {
        expect(
          run(status: status).active,
          isFalse,
          reason: '$status is not an active run',
        );
      }
    });

    test('only `completed` is completed', () {
      expect(run(status: 'completed').completed, isTrue);
      expect(run(status: 'in_progress').completed, isFalse);
      expect(run(status: 'completed ').completed, isFalse);
    });

    test('a tag build has no head branch', () {
      expect(run(headBranch: null).headBranch, isNull);
    });
  });

  group('WorkflowRun.parse', () {
    Map<String, Object?> json({
      Object? id = 7,
      Object? createdAt = '2026-09-15T08:00:00Z',
      Object? workflowId = 11,
      Object? name = 'CI Gate',
      Object? headBranch = 'main',
      Object? status = 'completed',
      Object? conclusion = 'success',
      Object? event = 'push',
      Object? pullRequests,
    }) => <String, Object?>{
      'id': id,
      'created_at': createdAt,
      'workflow_id': workflowId,
      'name': name,
      'head_branch': headBranch,
      'status': status,
      'conclusion': conclusion,
      'event': event,
      'pull_requests': pullRequests,
    };

    test('a full record round-trips every field', () {
      final parsed = WorkflowRun.parse(
        json(
          pullRequests: <Object?>[
            <String, Object?>{'number': 42},
            <String, Object?>{'number': 43},
          ],
        ),
      )!;

      expect(parsed.id, 7);
      expect(parsed.workflowId, 11);
      expect(parsed.name, 'CI Gate');
      expect(parsed.headBranch, 'main');
      expect(parsed.status, 'completed');
      expect(parsed.conclusion, 'success');
      expect(parsed.createdAt, DateTime.utc(2026, 9, 15, 8));
      expect(parsed.createdAt.isUtc, isTrue);
      expect(parsed.event, 'push');
      expect(parsed.pullRequestNumbers, <int>[42, 43]);
    });

    test('a missing id drops the record', () {
      expect(WorkflowRun.parse(json(id: null)), isNull);
      expect(WorkflowRun.parse(json(id: 'seven')), isNull);
      expect(WorkflowRun.parse(json(id: 7.0)), isNull);
    });

    test('a missing or malformed created_at drops the record', () {
      expect(WorkflowRun.parse(json(createdAt: null)), isNull);
      expect(WorkflowRun.parse(json(createdAt: 123)), isNull);
      expect(WorkflowRun.parse(json(createdAt: 'yesterday')), isNull);
      expect(WorkflowRun.parse(json(createdAt: '')), isNull);
    });

    test('a record without optional fields takes the defaults', () {
      final parsed = WorkflowRun.parse(<String, Object?>{
        'id': 7,
        'created_at': '2026-09-15T08:00:00Z',
      })!;

      expect(parsed.workflowId, isNull);
      expect(parsed.name, '(unnamed workflow)');
      expect(parsed.headBranch, isNull);
      expect(parsed.status, 'unknown');
      expect(parsed.conclusion, isNull);
      expect(parsed.event, isNull);
      expect(parsed.pullRequestNumbers, <int>[]);
    });

    test('a mistyped optional field takes the default, never a crash', () {
      final parsed = WorkflowRun.parse(
        json(
          workflowId: 'eleven',
          name: 5,
          headBranch: 9,
          status: 3,
          conclusion: false,
          event: <Object?>[],
        ),
      )!;

      expect(parsed.workflowId, isNull);
      expect(parsed.name, '(unnamed workflow)');
      expect(parsed.headBranch, isNull);
      expect(parsed.status, 'unknown');
      expect(parsed.conclusion, isNull);
      expect(parsed.event, isNull);
    });

    test('an empty name and an empty branch read as absent', () {
      final parsed = WorkflowRun.parse(json(name: '', headBranch: ''))!;

      expect(parsed.name, '(unnamed workflow)');
      expect(parsed.headBranch, isNull);
    });

    test('an offset timestamp is normalised to UTC', () {
      final parsed = WorkflowRun.parse(
        json(createdAt: '2026-09-15T10:00:00+02:00'),
      )!;

      expect(parsed.createdAt, DateTime.utc(2026, 9, 15, 8));
    });

    test('pull request numbers keep only well-formed entries, in order', () {
      final parsed = WorkflowRun.parse(
        json(
          pullRequests: <Object?>[
            <String, Object?>{'number': 3},
            'not a map',
            <String, Object?>{'number': 'four'},
            <String, Object?>{},
            null,
            <String, Object?>{'number': 5},
          ],
        ),
      )!;

      expect(parsed.pullRequestNumbers, <int>[3, 5]);
    });

    test('a pull_requests node that is not a list reads as none', () {
      final parsed = WorkflowRun.parse(json(pullRequests: 'none'))!;

      expect(parsed.pullRequestNumbers, <int>[]);
    });

    test('a workflow_id of 0 is kept: it is an int', () {
      final parsed = WorkflowRun.parse(json(workflowId: 0))!;

      expect(parsed.workflowId, 0);
    });
  });

  group('isoSeconds', () {
    test('drops the sub-second part and pins the Z', () {
      expect(
        isoSeconds(DateTime.utc(2026, 9, 15, 8, 0, 0, 123, 456)),
        '2026-09-15T08:00:00Z',
      );
    });

    test('converts a local or offset time to UTC', () {
      expect(
        isoSeconds(DateTime.parse('2026-09-15T10:00:00+02:00')),
        '2026-09-15T08:00:00Z',
      );
    });

    test('carries a date boundary across midnight', () {
      expect(
        isoSeconds(DateTime.parse('2026-09-15T23:30:00-01:00')),
        '2026-09-16T00:30:00Z',
      );
    });
  });
}
