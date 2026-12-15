import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'janitor_fakes.dart';

/// A client wired to the fixture server, with a fake clock and a sleep that
/// records instead of waiting — a back-off test must not take the back-off.
class _ThrowingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw http.ClientException('connection closed');
  }
}

({GitHubClient client, FakeGitHub transport, List<Duration> sleeps}) build({
  FixtureApi? api,
  int rateFloor = 500,
  int maxAttempts = 4,
  Duration maxBackoff = const Duration(seconds: 60),
  Map<String, List<GitHubReply>>? sequences,
}) {
  final fixture = api ?? FixtureApi();
  final queued = <String, List<GitHubReply>>{
    for (final entry in (sequences ?? <String, List<GitHubReply>>{}).entries)
      entry.key: List<GitHubReply>.of(entry.value),
  };
  final sleeps = <Duration>[];
  final transport = FakeGitHub((request) {
    final key = '${request.method} ${request.path}';
    final pending = queued[key];
    if (pending != null && pending.isNotEmpty) return pending.removeAt(0);
    return fixture.respond(request);
  });
  final client = GitHubClient(
    transport,
    rateFloor: rateFloor,
    maxAttempts: maxAttempts,
    maxBackoff: maxBackoff,
    now: () => DateTime.utc(2026, 12, 11, 12),
    sleep: (duration) async => sleeps.add(duration),
  );
  return (client: client, transport: transport, sleeps: sleeps);
}

void main() {
  group('transport errors', () {
    test(
      'a dropped connection is a TransportFailure, not a raw exception',
      () async {
        final transport = HttpGitHubTransport(
          token: 't',
          client: _ThrowingClient(),
        );
        await expectLater(
          transport.send(GitHubRequest('GET', '/user')),
          throwsA(isA<TransportFailure>()),
        );
      },
    );
  });

  group('reads are batched', () {
    test('a page is per_page=100 runs, never one request per run', () async {
      // The scratch version asked for a branch's newest run once per active run
      // and spent the whole 5,000-request budget. One paginated listing has to
      // answer both passes.
      final api = FixtureApi(pageSize: 4);
      final built = build(api: api);

      final runs = await built.client.listRuns('arrrrny/zuraffa');

      expect(runs, hasLength(9));
      final reads = built.transport.requests
          .where(
            (request) => request.path == '/repos/arrrrny/zuraffa/actions/runs',
          )
          .toList();
      expect(
        reads,
        hasLength(3),
        reason: '9 runs over a 4-run page is 3 pages',
      );
      expect(
        reads.map((request) => request.query['per_page']).toSet(),
        <String>{'100'},
      );
      expect(reads.map((request) => request.query['page']), <String>[
        '1',
        '2',
        '3',
      ]);
    });

    test('the listing stops when the reply is shorter than a page', () async {
      final api = FixtureApi(pageSize: 4);
      final built = build(api: api);
      await built.client.listRuns('arrrrny/zuraffy-nothing');
      expect(
        built.transport.requests.where(
          (request) => request.path.startsWith('/repos/'),
        ),
        hasLength(1),
        reason: 'an empty page ends the walk instead of asking for page 2',
      );
    });

    test('the owner\'s repo list keeps only repos that owner owns', () async {
      final built = build();
      expect(await built.client.listOwnerRepos('arrrrny'), <String>[
        'arrrrny/zorphy',
        'arrrrny/zuraffa',
      ]);
    });

    test('the authenticated user is read, not assumed', () async {
      final built = build();
      expect(await built.client.authenticatedLogin(), 'arrrrny');
    });
  });

  group('the rate budget', () {
    test('every reply updates the remaining budget and its reset', () async {
      final built = build();
      await built.client.listRuns('arrrrny/zuraffa');
      expect(built.client.rate.remaining, 4998);
      expect(
        built.client.rate.resetAt,
        DateTime.fromMillisecondsSinceEpoch(1780000000 * 1000, isUtc: true),
      );
    });

    test('the floor stops the run before the next request is sent', () async {
      // The whole 5,000-request budget is spent in one scrub if nothing stops
      // it, and the 403/429s that follow block unrelated work for an hour.
      final built = build(api: FixtureApi(remaining: 400), rateFloor: 500);
      await built.client.listRuns('arrrrny/zuraffa');
      expect(built.transport.requests, hasLength(1));

      await expectLater(
        built.client.listRuns('arrrrny/zorphy'),
        throwsA(isA<RateFloorReached>()),
      );
      expect(
        built.transport.requests,
        hasLength(1),
        reason: 'a floor stop must spend no request at all',
      );
    });
  });

  group('back-off', () {
    const deletePath = '/repos/arrrrny/zuraffa/actions/runs/450';

    test('a 429 waits the retry-after it was given, then succeeds', () async {
      final built = build(
        sequences: <String, List<GitHubReply>>{
          'DELETE $deletePath': <GitHubReply>[
            GitHubReply(
              statusCode: 429,
              headers: <String, String>{'retry-after': '7'},
            ),
            GitHubReply(statusCode: 204),
          ],
        },
      );

      final reply = await built.client.call(
        GitHubRequest('DELETE', deletePath),
      );

      expect(reply.ok, isTrue);
      expect(built.sleeps, <Duration>[const Duration(seconds: 7)]);
      expect(built.transport.requests, hasLength(2));
    });

    test(
      'a 403 with no budget left is a rate limit, not a permission error',
      () async {
        // GitHub answers a primary-limit rejection with 403, which is why the
        // scratch run's 8 "HTTP 403"s were not a permissions problem at all.
        final built = build(
          sequences: <String, List<GitHubReply>>{
            'DELETE $deletePath': <GitHubReply>[
              GitHubReply(
                statusCode: 403,
                headers: <String, String>{
                  'x-ratelimit-remaining': '0',
                  'x-ratelimit-reset': '1780000030',
                },
              ),
              GitHubReply(statusCode: 204),
            ],
          },
        );

        final reply = await built.client.call(
          GitHubRequest('DELETE', deletePath),
        );

        expect(reply.ok, isTrue);
        expect(built.sleeps, hasLength(1));
      },
    );

    test('a 403 that names a permission is returned, not retried', () async {
      final built = build(
        sequences: <String, List<GitHubReply>>{
          'DELETE $deletePath': <GitHubReply>[
            GitHubReply(
              statusCode: 403,
              body: '{"message":"Must have admin rights to Repository."}',
            ),
          ],
        },
      );

      final reply = await built.client.call(
        GitHubRequest('DELETE', deletePath),
      );

      expect(reply.ok, isFalse);
      expect(
        built.transport.requests,
        hasLength(1),
        reason: 'a permission failure never becomes a retry storm',
      );
    });

    test(
      'the wait is capped, so a long retry-after cannot park the run',
      () async {
        final built = build(
          maxBackoff: const Duration(seconds: 60),
          sequences: <String, List<GitHubReply>>{
            'DELETE $deletePath': <GitHubReply>[
              GitHubReply(
                statusCode: 429,
                headers: <String, String>{'retry-after': '600'},
              ),
              GitHubReply(statusCode: 204),
            ],
          },
        );

        await built.client.call(GitHubRequest('DELETE', deletePath));

        expect(built.sleeps, <Duration>[const Duration(seconds: 60)]);
      },
    );

    test('attempts are bounded and the last reply is returned', () async {
      final built = build(
        maxAttempts: 3,
        sequences: <String, List<GitHubReply>>{
          'DELETE $deletePath': <GitHubReply>[
            for (var i = 0; i < 3; i++)
              GitHubReply(
                statusCode: 429,
                headers: <String, String>{'retry-after': '1'},
              ),
          ],
        },
      );

      final reply = await built.client.call(
        GitHubRequest('DELETE', deletePath),
      );

      expect(reply.statusCode, 429);
      expect(built.transport.requests, hasLength(3));
      expect(built.sleeps, hasLength(2));
    });
  });

  group('the token', () {
    test('a token is resolved from GITHUB_TOKEN before gh', () async {
      final token = await resolveGithubToken(
        environment: <String, String>{'GITHUB_TOKEN': ' from-env '},
        ghToken: () async => 'from-gh',
      );
      expect(token, 'from-env');
    });

    test('gh supplies the token when the environment has none', () async {
      expect(
        await resolveGithubToken(
          environment: const <String, String>{},
          ghToken: () async => 'from-gh\n',
        ),
        'from-gh',
      );
    });

    test('neither source is null, not an empty string', () async {
      expect(
        await resolveGithubToken(
          environment: const <String, String>{},
          ghToken: () async => '   ',
        ),
        isNull,
      );
      expect(
        await resolveGithubToken(
          environment: const <String, String>{},
          ghToken: () async => null,
        ),
        isNull,
      );
    });
  });

  group('WorkflowRun', () {
    WorkflowRun run(String status) => WorkflowRun(
      id: 1,
      workflowId: 1,
      name: 'CI',
      headBranch: 'main',
      status: status,
      conclusion: null,
      createdAt: DateTime.utc(2026, 9, 15, 8),
    );

    test('active is exactly the three holding statuses', () {
      for (final status in <String>['queued', 'in_progress', 'waiting']) {
        expect(run(status).active, isTrue, reason: status);
      }
      for (final status in <String>['completed', 'unknown', '']) {
        expect(run(status).active, isFalse, reason: status);
      }
    });

    test('completed means exactly completed', () {
      expect(run('completed').completed, isTrue);
      expect(run('in_progress').completed, isFalse);
    });
  });

  test('isoSeconds is second-stable UTC with a Z', () {
    expect(
      isoSeconds(DateTime.utc(2026, 9, 15, 8, 0, 0, 123)),
      '2026-09-15T08:00:00Z',
    );
    expect(
      isoSeconds(DateTime.parse('2026-09-15T10:00:00+02:00')),
      '2026-09-15T08:00:00Z',
    );
  });
}
