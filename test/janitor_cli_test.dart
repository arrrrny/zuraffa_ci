import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'help_texts.dart';

import 'janitor_fakes.dart';

Map<String, Object?> prRunJson({
  required int id,
  String status = 'in_progress',
  String branch = 'feat/x',
  List<int> pullRequests = const <int>[],
  String createdAt = '2026-12-10T08:00:00Z',
}) => <String, Object?>{
  'id': id,
  'workflow_id': 1,
  'name': 'CI Gate',
  'head_branch': branch,
  'event': 'pull_request',
  'status': status,
  'conclusion': null,
  'created_at': createdAt,
  'pull_requests': <Object?>[
    for (final number in pullRequests) <String, Object?>{'number': number},
  ],
};

GitHubReply runsPage(List<Map<String, Object?>> runs) => jsonReply(
  <String, Object?>{'total_count': runs.length, 'workflow_runs': runs},
);

/// Drives `runJanitor` with a fixture server, a recorded sleep and two sinks,
/// so every behaviour below is asserted without a single network call.
class Harness {
  Harness({
    FixtureApi? api,
    this.token = 'test-token',
    Map<String, List<GitHubReply>>? sequences,
    Set<String> transportFailures = const <String>{},
    bool slowMutations = false,
    DateTime? clock,
  }) : api = api ?? FixtureApi(),
       clock = clock ?? DateTime.utc(2026, 12, 11, 12) {
    final queued = <String, List<GitHubReply>>{
      for (final entry in (sequences ?? <String, List<GitHubReply>>{}).entries)
        entry.key: List<GitHubReply>.of(entry.value),
    };
    transport = FakeGitHub((request) async {
      if (transportFailures.contains('${request.method} ${request.path}')) {
        throw TransportFailure(request, 'connection closed');
      }
      if (slowMutations && request.method != 'GET') {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      final key = '${request.method} ${request.path}';
      final pending = queued[key];
      if (pending != null && pending.isNotEmpty) return pending.removeAt(0);
      return this.api.respond(request);
    });
  }

  final FixtureApi api;
  final String? token;
  final DateTime clock;
  late final FakeGitHub transport;
  final List<String> report = <String>[];
  final List<String> emitted = <String>[];
  final List<Duration> sleeps = <Duration>[];

  Future<int> run(List<String> arguments) => JanitorCommand(
    transport: transport,
    resolveToken: () async => token,
    now: () => clock,
    sleep: (duration) async => sleeps.add(duration),
    report: report.add,
    emit: emitted.add,
  ).run(arguments);

  Map<String, Object?> get json {
    expect(emitted, hasLength(1), reason: 'one JSON document on stdout');
    final decoded = jsonDecode(emitted.single);
    expect(decoded, isA<Map<String, Object?>>());
    return decoded as Map<String, Object?>;
  }

  String get reportText => report.join('\n');
}

void main() {
  group('progress', () {
    test('reports the plan phase through the shared reporter', () async {
      final harness = Harness();

      final code = await harness.run(<String>[
        '--dry-run',
        '--progress',
        'plain',
      ]);

      expect(code, 0);
      final progress = harness.report
          .where((line) => line.startsWith('[janitor]'))
          .toList();
      expect(progress, isNotEmpty);
      expect(
        progress.any((line) => line.contains('plan')),
        isTrue,
        reason: progress.join('\n'),
      );
      expect(progress.last, startsWith('[janitor] summary:'));
    });
  });

  test('--help exits 0', () async {
    expect(await Harness().run(<String>['--help']), 0);
  });

  test('--help prints the usage on stdout', () async {
    // The help branch writes straight to stdout, which the harness cannot
    // capture; the in-process test above only sees the exit code.
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'bin/zci.dart',
      'janitor',
      '--help',
    ]);
    expect(result.exitCode, 0);
    expect(result.stdout, contains(janitorHelp));
  });

  test('an unknown flag is a usage error', () async {
    final harness = Harness();
    expect(await harness.run(<String>['--not-a-flag']), 2);
    // One pin covers every line of the usage text: a mutant that alters any
    // character of it (or drops the report call that prints it) fails here.
    expect(harness.reportText, contains(janitorHelp));
  });

  test('a missing token names both sources and exits 2', () async {
    final harness = Harness(token: null);
    expect(await harness.run(<String>['--dry-run']), 2);
    expect(harness.reportText, contains('GITHUB_TOKEN'));
    expect(harness.reportText, contains('gh auth token'));
    expect(
      harness.transport.requests,
      isEmpty,
      reason: 'no token means no request at all',
    );
  });

  test('a negative number is a usage error', () async {
    final older = Harness();
    expect(await older.run(<String>['--older-than', '-1']), 2);
    expect(
      older.reportText,
      contains('--older-than needs a number of days, such as 30 or 30d'),
    );
    final concurrency = Harness();
    expect(await concurrency.run(<String>['--concurrency', '0']), 2);
    expect(
      concurrency.reportText,
      contains('--concurrency needs a number, 1 or more'),
    );
  });

  test('a non-numeric cap is a usage error', () async {
    final harness = Harness();
    expect(await harness.run(<String>['--cap', 'x']), 2);
    expect(harness.reportText, contains('--cap needs a number, 0 or more'));
  });

  test('a non-numeric rate floor is a usage error', () async {
    final harness = Harness();
    expect(await harness.run(<String>['--rate-floor', 'x']), 2);
    expect(
      harness.reportText,
      contains('--rate-floor needs a number, 0 or more'),
    );
  });

  test('a bad --max-age-hours is a usage error', () async {
    final bad = Harness();
    expect(await bad.run(<String>['--max-age-hours', 'x']), 2);
    expect(
      bad.reportText,
      contains('--max-age-hours needs a number, 0 or more'),
    );
    final negative = Harness();
    expect(await negative.run(<String>['--max-age-hours', '-1']), 2);
    expect(
      negative.reportText,
      contains('--max-age-hours needs a number, 0 or more'),
    );
  });

  test('a number too large for --older-than is a usage error', () async {
    // int.parse throws on a value past 64 bits; every numeric option is a
    // usage error (2), never an uncaught FormatException.
    final harness = Harness();
    expect(
      await harness.run(<String>['--older-than', '99999999999999999999999']),
      2,
    );
    expect(
      harness.reportText,
      contains('--older-than needs a number of days, such as 30 or 30d'),
    );
  });

  group('planning', () {
    test('--dry-run prints the plan and mutates nothing', () async {
      final harness = Harness();
      expect(await harness.run(<String>['--dry-run']), 0);
      expect(harness.api.mutations, isEmpty);
      expect(harness.reportText, contains('plan: 2 cancel, 5 delete, 10 keep'));
      expect(harness.reportText, contains('arrrrny/zuraffa'));
      expect(harness.reportText, contains('arrrrny/zorphy'));
    });

    test('without --yes the plan is printed and the exit is 2', () async {
      // The plan is the evidence; a run that mutates on a bare invocation is a
      // script nobody can review before it acts.
      final harness = Harness();
      expect(await harness.run(<String>['--older-than', '30']), 2);
      expect(harness.api.mutations, isEmpty);
      expect(harness.reportText, contains('--yes'));
    });

    test(
      '--json without --yes or --dry-run exits 2 and still emits a document',
      () async {
        // A caller parsing stdout must see a document on every --json path, the
        // missing---yes exit 2 included; empty stdout reads as "clean" to it.
        final harness = Harness();
        expect(await harness.run(<String>['--json']), 2);
        expect(harness.api.mutations, isEmpty);
        final document = harness.json;
        expect(document['cancelled'], 0);
        expect(document['kept'], 10);
        expect((document['repos'] as List<Object?>), hasLength(2));
      },
    );

    test('-v prints one line per planned run, keeps included', () async {
      final harness = Harness();
      await harness.run(<String>['--dry-run', '-v']);
      expect(
        harness.reportText,
        contains(
          'cancel arrrrny/zuraffa#490 (CI Gate, feat/x, superseded by 491)',
        ),
      );
      expect(
        harness.reportText,
        contains('delete arrrrny/zuraffa#450 (CI Gate, 2026-09-15T08:00:00Z)'),
      );
      expect(harness.reportText, contains('keep arrrrny/zuraffa#470'));
    });

    test(
      '--json prints the documented document and nothing else on stdout',
      () async {
        final harness = Harness();
        expect(await harness.run(<String>['--dry-run', '--json']), 0);
        final document = harness.json;
        expect(
          document.keys,
          containsAll(<String>[
            'cancelled',
            'deleted',
            'kept',
            'failed',
            'repos',
            'rateLimit',
          ]),
        );
        expect(document['cancelled'], 0);
        expect(document['skipped'], 0);
        expect(document['kept'], 10);
        expect((document['repos'] as List<Object?>), hasLength(2));
        final rate = document['rateLimit'] as Map<String, Object?>;
        expect(rate['remaining'], isA<int>());
        expect(rate['resetAt'], isA<String>());
      },
    );

    test(
      '--repos restricts the set and spends no request on the repo list',
      () async {
        final harness = Harness();
        expect(
          await harness.run(<String>['--dry-run', '--repos', 'zorphy']),
          0,
        );
        expect(
          harness.transport.requests.where(
            (request) =>
                request.path == '/user/repos' ||
                request.path.startsWith('/users/'),
          ),
          isEmpty,
        );
        expect(
          harness.transport.requests.where(
            (request) => request.path.contains('/repos/arrrrny/zuraffa/'),
          ),
          isEmpty,
        );
        expect(
          harness.transport.requests.where(
            (request) => request.path.endsWith('/pulls'),
          ),
          isEmpty,
          reason: 'no active run carries a pull request number',
        );
        expect(harness.reportText, contains('plan: 1 cancel, 2 delete'));
      },
    );

    test('an active run whose pull request is closed is cancelled', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                prRunJson(id: 700, pullRequests: [42]),
              ],
            ),
            'GET /repos/arrrrny/zorphy/pulls': jsonReply(<Object?>[]),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--dry-run',
          '-v',
        ]),
        0,
      );
      expect(
        harness.reportText,
        contains(
          'cancel arrrrny/zorphy#700 '
          '(CI Gate, feat/x, PR #42 closed or merged)',
        ),
      );
      expect(harness.reportText, contains('plan: 1 cancel, 0 delete, 0 keep'));
    });

    test('an active run whose pull request is still open is kept', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                prRunJson(id: 700, pullRequests: [42]),
              ],
            ),
            'GET /repos/arrrrny/zorphy/pulls': jsonReply(<Object?>[
              <String, Object?>{'number': 42},
            ]),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--dry-run',
        ]),
        0,
      );
      expect(harness.reportText, contains('plan: 0 cancel, 0 delete, 1 keep'));
    });

    test('--max-age-hours cancels an active run past its age', () async {
      final harness = Harness();
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--max-age-hours',
          '24',
          '--dry-run',
          '-v',
        ]),
        0,
      );
      expect(
        harness.reportText,
        contains(
          'cancel arrrrny/zorphy#599 '
          '(Release, v3.8.0, active longer than 24h)',
        ),
      );
      expect(harness.reportText, contains('plan: 2 cancel, 2 delete, 4 keep'));
    });

    test(
      '--max-age-hours cancels a non-protected active run past its age',
      () async {
        final harness = Harness(
          api: FixtureApi(
            overrides: <String, GitHubReply>{
              'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
                <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 800,
                    'workflow_id': 1,
                    'name': 'CI Gate',
                    'head_branch': 'feat/x',
                    'event': 'push',
                    'status': 'in_progress',
                    'conclusion': null,
                    'created_at': '2026-12-10T06:00:00Z',
                  },
                ],
              ),
            },
          ),
        );
        expect(
          await harness.run(<String>[
            '--owner',
            'arrrrny',
            '--repos',
            'zorphy',
            '--max-age-hours',
            '24',
            '--dry-run',
            '-v',
          ]),
          0,
        );
        expect(
          harness.reportText,
          contains(
            'cancel arrrrny/zorphy#800 '
            '(CI Gate, feat/x, active longer than 24h)',
          ),
        );
        expect(
          harness.reportText,
          contains('plan: 1 cancel, 0 delete, 0 keep'),
        );
      },
    );

    test('--max-age-hours cancels a newest release run past its age '
        '(age cap overrides never-cancel, #298)', () async {
      // The merged base's planner documents: a release stuck past the
      // active-age cap is stale, so the age cap cancels the NEWEST
      // release/publish/deploy run where the never-cancel policy would
      // otherwise keep it. A superseded release stays kept (see the
      // superseded/newest test below). This updates the previous attempt's
      // 'keep' expectation to the base's deliberate rule.
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                <String, Object?>{
                  'id': 801,
                  'workflow_id': 2,
                  'name': 'Release',
                  'head_branch': 'v9.9.9',
                  'event': 'push',
                  'status': 'in_progress',
                  'conclusion': null,
                  'created_at': '2026-12-10T05:00:00Z',
                },
              ],
            ),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--max-age-hours',
          '24',
          '--dry-run',
          '-v',
        ]),
        0,
      );
      expect(
        harness.reportText,
        contains(
          'cancel arrrrny/zorphy#801 '
          '(Release, v9.9.9, active longer than 24h)',
        ),
      );
      expect(harness.reportText, contains('plan: 1 cancel, 0 delete, 0 keep'));
    });

    test('a superseded release past its age is kept, a newest one is cancelled', () async {
      // Pins the age-cap-overrides-never-cancel rule to the NEWEST run: an
      // older Release on the same branch, superseded and past the cap, must
      // stay kept by the never-cancel policy. Dropping the newest-only
      // condition would cancel it, so this test kills that mutant.
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                <String, Object?>{
                  'id': 702,
                  'workflow_id': 2,
                  'name': 'Release',
                  'head_branch': 'v3.8.0',
                  'event': 'push',
                  'status': 'in_progress',
                  'conclusion': null,
                  'created_at': '2026-12-10T06:00:00Z',
                  'pull_requests': <Object?>[],
                },
                <String, Object?>{
                  'id': 701,
                  'workflow_id': 2,
                  'name': 'Release',
                  'head_branch': 'v3.8.0',
                  'event': 'push',
                  'status': 'in_progress',
                  'conclusion': null,
                  'created_at': '2026-12-10T05:00:00Z',
                  'pull_requests': <Object?>[],
                },
              ],
            ),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--max-age-hours',
          '24',
          '--dry-run',
          '-v',
        ]),
        0,
      );
      expect(
        harness.reportText,
        contains(
          'cancel arrrrny/zorphy#702 (Release, v3.8.0, active longer than 24h)',
        ),
      );
      expect(
        harness.reportText,
        contains(
          'keep arrrrny/zorphy#701 (release/publish/deploy workflow — never auto-cancelled)',
        ),
      );
      expect(harness.reportText, contains('plan: 1 cancel, 0 delete, 1 keep'));
    });

    test('--max-age-hours 0 disables the age rule', () async {
      final harness = Harness();
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--max-age-hours',
          '0',
          '--dry-run',
        ]),
        0,
      );
      expect(harness.reportText, contains('plan: 1 cancel, 2 delete, 5 keep'));
    });

    test('the plan header names the active-run age cap', () async {
      final harness = Harness();
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--max-age-hours',
          '24',
          '--dry-run',
        ]),
        0,
      );
      expect(
        harness.report.firstWhere((line) => line.startsWith('janitor: owner')),
        'janitor: owner arrrrny, 1 repo(s), older than 30d, '
        'active older than 24h, cap 1000, rate floor 500',
      );
    });

    test('a failed pull-request read is a read failure, not a plan', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                prRunJson(id: 700, pullRequests: [42]),
              ],
            ),
            'GET /repos/arrrrny/zorphy/pulls': jsonReply(<String, Object?>{
              'message': 'pulls exploded',
            }, status: 500),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--dry-run',
          '--json',
        ]),
        1,
      );
      expect(harness.reportText, contains('read failed'));
      expect(harness.reportText, contains('arrrrny/zorphy: HTTP 500'));
      expect(harness.reportText, contains('pulls exploded'));
      expect(harness.json['cancelled'], 0);
    });

    test('a dropped pull-request read exits 1', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                prRunJson(id: 700, pullRequests: [42]),
              ],
            ),
          },
        ),
        transportFailures: <String>{'GET /repos/arrrrny/zorphy/pulls'},
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--dry-run',
        ]),
        1,
      );
      expect(harness.reportText, contains('read failed'));
      expect(harness.reportText, contains('connection closed'));
    });

    test('a rate floor reached during the pull-request read exits 3', () async {
      final harness = Harness(
        api: FixtureApi(
          remaining: 501,
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zorphy/actions/runs': runsPage(
              <Map<String, Object?>>[
                prRunJson(id: 700, pullRequests: [42]),
              ],
            ),
            'GET /repos/arrrrny/zorphy/pulls': jsonReply(<Object?>[]),
          },
        ),
      );
      expect(
        await harness.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'zorphy',
          '--dry-run',
          '--json',
        ]),
        3,
      );
      expect(harness.json['stoppedByRateFloor'], isTrue);
      expect(harness.reportText, contains('rate floor'));
    });

    test(
      '--owner naming the authenticated user reads the authenticated listing',
      () async {
        // /users/{owner}/repos is the public listing: private repos disappear.
        // Naming your own login explicitly must not switch to it.
        final harness = Harness();
        await harness.run(<String>['--dry-run', '--owner', 'arrrrny']);
        expect(
          harness.transport.requests.where(
            (request) => request.path == '/user',
          ),
          hasLength(1),
        );
        expect(
          harness.transport.requests.where(
            (request) => request.path == '/user/repos',
          ),
          isNotEmpty,
        );
        expect(
          harness.transport.requests.where(
            (request) => request.path.startsWith('/users/'),
          ),
          isEmpty,
        );
        expect(harness.reportText, contains('arrrrny/zuraffa'));
      },
    );

    test('--owner naming someone else reads the public listing', () async {
      final harness = Harness();
      await harness.run(<String>['--dry-run', '--owner', 'octocat']);
      expect(
        harness.transport.requests.where(
          (request) => request.path == '/users/octocat/repos',
        ),
        isNotEmpty,
      );
      expect(
        harness.transport.requests.where(
          (request) => request.path == '/user/repos',
        ),
        isEmpty,
      );
    });

    test('--owner with --repos spends no request on either listing', () async {
      final harness = Harness();
      await harness.run(<String>[
        '--dry-run',
        '--owner',
        'arrrrny',
        '--repos',
        'zorphy',
      ]);
      expect(
        harness.transport.requests.where(
          (request) =>
              request.path == '/user' ||
              request.path == '/user/repos' ||
              request.path.startsWith('/users/'),
        ),
        isEmpty,
      );
    });
  });

  group('execution', () {
    test('--yes performs the plan and writes one audit line per mutation', () async {
      final harness = Harness();
      expect(await harness.run(<String>['--yes', '--concurrency', '1']), 0);

      expect(harness.api.mutations, hasLength(7));
      expect(
        harness.report,
        containsAll(<String>[
          'cancel arrrrny/zuraffa#490 (CI Gate, feat/x, superseded by 491)',
          'cancel arrrrny/zorphy#493 (CI Gate, chore/docs, superseded by 494)',
          'delete arrrrny/zuraffa#450 (CI Gate, 2026-09-15T08:00:00Z)',
          'delete arrrrny/zuraffa#499 (CI Gate, 2026-09-01T09:00:00Z)',
          'delete arrrrny/zuraffa#460 (CI Gate, 2026-07-01T08:00:00Z)',
          'delete arrrrny/zorphy#590 (CI Gate, 2026-10-01T06:00:00Z)',
          'delete arrrrny/zorphy#570 (CI Gate, 2026-08-01T09:00:00Z)',
        ]),
      );
    });

    test('--yes --json reports the counts it performed', () async {
      final harness = Harness();
      expect(await harness.run(<String>['--yes', '--json']), 0);
      final document = harness.json;
      expect(document['cancelled'], 2);
      expect(document['deleted'], 5);
      expect(document['skipped'], 0);
      expect(document['kept'], 10);
      expect(document['failed'], 0);
      expect(document['dryRun'], isFalse);
    });

    test(
      'a cancel refused as not queued (409) is skipped, not failed',
      () async {
        final harness = Harness(
          sequences: <String, List<GitHubReply>>{
            'POST /repos/arrrrny/zuraffa/actions/runs/490/cancel':
                <GitHubReply>[
                  GitHubReply(
                    statusCode: 409,
                    body:
                        '{"message":"Cannot cancel a workflow run that has not '
                        'been queued yet"}',
                  ),
                ],
          },
        );
        expect(
          await harness.run(<String>['--yes', '--json', '--concurrency', '1']),
          0,
        );
        final document = harness.json;
        expect(document['cancelled'], 1);
        expect(document['deleted'], 5);
        expect(document['skipped'], 1);
        expect(document['failed'], 0);
        expect(
          harness.reportText,
          contains('cancel arrrrny/zuraffa#490 skipped: HTTP 409'),
        );
        expect(
          harness.reportText,
          contains(
            'janitor: 1 cancelled, 5 deleted, 1 skipped, 10 kept, 0 failed',
          ),
        );
      },
    );

    test('a mutation that fails is counted, named and exits 1', () async {
      final harness = Harness(
        sequences: <String, List<GitHubReply>>{
          'DELETE /repos/arrrrny/zuraffa/actions/runs/450': <GitHubReply>[
            GitHubReply(
              statusCode: 403,
              body: '{"message":"Must have admin rights to Repository."}',
            ),
          ],
        },
      );
      expect(await harness.run(<String>['--yes', '--json']), 1);
      final document = harness.json;
      expect(document['failed'], 1);
      expect(document['deleted'], 4);
      expect(harness.reportText, contains('arrrrny/zuraffa#450'));
    });

    test('the cap bounds the mutations per invocation', () async {
      final harness = Harness();
      expect(await harness.run(<String>['--yes', '--cap', '2']), 0);
      expect(harness.api.mutations, <String>[
        'cancel arrrrny/zorphy#493',
        'cancel arrrrny/zuraffa#490',
      ]);
    });

    test('concurrency bounds how many mutations are in flight', () async {
      final serial = Harness(slowMutations: true);
      expect(await serial.run(<String>['--yes', '--concurrency', '1']), 0);
      expect(serial.transport.maxInFlight, 1);

      final parallel = Harness(slowMutations: true);
      expect(await parallel.run(<String>['--yes', '--concurrency', '4']), 0);
      expect(parallel.transport.maxInFlight, greaterThan(1));
      expect(parallel.transport.maxInFlight, lessThanOrEqualTo(4));
      expect(parallel.api.mutations, hasLength(7));
    });

    test('in_progress runs are cancelled with a POST, not a DELETE', () async {
      final harness = Harness();
      await harness.run(<String>['--yes', '--concurrency', '1']);
      final methods = <String, Set<String>>{};
      for (final request in harness.transport.requests) {
        if (request.method == 'GET') continue;
        methods.putIfAbsent(request.method, () => <String>{}).add(request.path);
      }
      expect(methods['POST'], hasLength(2));
      expect(methods['DELETE'], hasLength(5));
    });
  });

  group('the rate floor', () {
    test('a floor already reached stops the reads and exits 3', () async {
      final harness = Harness(api: FixtureApi(remaining: 400));
      expect(await harness.run(<String>['--yes', '--json']), 3);
      expect(harness.api.mutations, isEmpty);
      final document = harness.json;
      expect(document['stoppedByRateFloor'], isTrue);
      expect(document['cancelled'], 0);
      expect(harness.reportText, contains('rate floor'));
      expect(harness.reportText, contains('nothing was cancelled or deleted'));
    });

    test('a floor reached between repos stops the remaining reads', () async {
      // Login and the repo listing leave 501; the first run read answers 500,
      // exactly the floor, so the second repo must not be read.
      final harness = Harness(api: FixtureApi(remaining: 503));
      expect(await harness.run(<String>['--dry-run', '--concurrency', '1']), 3);
      final runReads = harness.transport.requests
          .where((request) => request.path.endsWith('/actions/runs'))
          .length;
      expect(
        runReads,
        1,
        reason:
            'the second repo is not read after the floor stopped the '
            'first',
      );
      expect(harness.reportText, contains('janitor: rate floor'));
    });

    test(
      'a floor reached mid-run stops cleanly and says what it did not do',
      () async {
        // Four reads (the user, the repo list, one page per repo) leave 401 of
        // the 405 the fixture started with; the first mutation spends the last
        // one above the 400 floor, and the run stops instead of burning on.
        final harness = Harness(api: FixtureApi(remaining: 405));
        expect(
          await harness.run(<String>[
            '--yes',
            '--concurrency',
            '1',
            '--rate-floor',
            '400',
            '--json',
          ]),
          3,
        );
        final document = harness.json;
        expect(document['stoppedByRateFloor'], isTrue);
        expect(document['notRun'], greaterThan(0));
        expect(document['cancelled'], 1);
        expect(document['deleted'], 0);
        expect(harness.api.mutations, <String>['cancel arrrrny/zorphy#493']);
      },
    );

    test('the floor outranks a failure in the exit code', () async {
      // Exit 3 means "this did not finish, run it again later"; a single failed
      // delete that the floor then cut short is still an unfinished run.
      final harness = Harness(
        api: FixtureApi(remaining: 405),
        sequences: <String, List<GitHubReply>>{
          'POST /repos/arrrrny/zorphy/actions/runs/493/cancel': <GitHubReply>[
            GitHubReply(
              statusCode: 403,
              body: '{"message":"Must have admin rights to Repository."}',
            ),
          ],
        },
      );
      expect(
        await harness.run(<String>[
          '--yes',
          '--concurrency',
          '1',
          '--rate-floor',
          '400',
          '--json',
        ]),
        3,
      );
      expect(harness.json['failed'], 1);
      expect(harness.json['stoppedByRateFloor'], isTrue);
    });
  });

  group('transport failures', () {
    test('a failed login is reported and exits 1', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /user': jsonReply(<String, Object?>{
              'message': 'boom',
            }, status: 500),
          },
        ),
      );
      expect(await harness.run(<String>['--dry-run']), 1);
      expect(harness.reportText, contains('boom'));
    });

    test('a dropped repo listing is reported and exits 1', () async {
      final harness = Harness(transportFailures: <String>{'GET /user/repos'});
      expect(await harness.run(<String>['--dry-run']), 1);
      expect(harness.reportText, contains('connection closed'));
    });

    test('a failed run listing is a read failure, not a plan', () async {
      final harness = Harness(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zuraffa/actions/runs': jsonReply(
              <String, Object?>{'message': 'runs exploded'},
              status: 500,
            ),
          },
        ),
      );
      expect(await harness.run(<String>['--dry-run']), 1);
      expect(harness.reportText, contains('read failed'));
      expect(harness.reportText, contains('arrrrny/zuraffa'));
      // The exact sentence: the rate-floor branch also says "nothing was
      // cancelled or deleted", inside a longer line.
      expect(
        harness.reportText,
        contains('janitor: nothing was cancelled or deleted'),
      );
    });

    test('a dropped read exits 1 and still emits a JSON document', () async {
      final harness = Harness(
        transportFailures: <String>{'GET /repos/arrrrny/zuraffa/actions/runs'},
      );
      expect(await harness.run(<String>['--dry-run', '--json']), 1);
      expect(harness.reportText, contains('read failed'));
      // Empty stdout is easy to misread as "clean": the branch emits the same
      // empty document the rate-floor branch does.
      final document = harness.json;
      expect(document['cancelled'], 0);
      expect(document['deleted'], 0);
    });

    test('a dropped mutation is counted as a failure, not a crash', () async {
      final harness = Harness(
        transportFailures: <String>{
          'DELETE /repos/arrrrny/zuraffa/actions/runs/450',
        },
      );
      expect(
        await harness.run(<String>['--yes', '--json', '--concurrency', '1']),
        1,
      );
      final document = harness.json;
      expect(document['failed'], 1);
      expect(document['deleted'], 4);
    });
  });

  group('executeJanitorPlan', () {
    JanitorAction action(JanitorActionKind kind, int id) => JanitorAction(
      kind: kind,
      repo: 'o/r',
      runId: id,
      branch: 'b',
      workflow: 'CI',
      createdAt: DateTime.utc(2026, 9, 15),
    );

    JanitorPlan planOf(List<JanitorAction> actions) => JanitorPlan(
      repos: <JanitorRepoPlan>[
        JanitorRepoPlan(
          repo: 'o/r',
          totalRuns: actions.length,
          cancels: actions
              .where((a) => a.kind == JanitorActionKind.cancel)
              .toList(),
          deletes: actions
              .where((a) => a.kind == JanitorActionKind.delete)
              .toList(),
          kept: const <String>[],
          keptCount: 0,
          notes: const <String>[],
        ),
      ],
      cap: 1000,
      capReached: false,
      dropped: 0,
      olderThan: Duration.zero,
      now: DateTime.utc(2026, 12, 11),
    );

    GitHubClient client(FakeHandler handler) =>
        GitHubClient(FakeGitHub(handler), rateFloor: 0);

    test('counters accumulate per outcome and per repo', () async {
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[
          action(JanitorActionKind.cancel, 1),
          action(JanitorActionKind.cancel, 2),
          action(JanitorActionKind.delete, 3),
          action(JanitorActionKind.delete, 4),
        ]),
        client((_) async => GitHubReply(statusCode: 200)),
        concurrency: 1,
      );

      expect(outcome.cancelled, 2);
      expect(outcome.deleted, 2);
      expect(outcome.mutated, 4);
      expect(outcome.forRepo('o/r').cancelled, 2);
      expect(outcome.forRepo('o/r').deleted, 2);
    });

    test('a refused mutation is counted and recorded', () async {
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[
          action(JanitorActionKind.cancel, 1),
          action(JanitorActionKind.cancel, 2),
        ]),
        client((_) async => GitHubReply(statusCode: 403, body: 'forbidden')),
        concurrency: 1,
      );

      expect(outcome.failed, 2);
      expect(outcome.forRepo('o/r').failed, 2);
      expect(outcome.failures, hasLength(2));
    });

    test(
      'a dead connection is a recorded failure, not a lost action',
      () async {
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, 1),
            action(JanitorActionKind.cancel, 2),
          ]),
          client((request) async => throw TransportFailure(request, 'reset')),
          concurrency: 1,
        );

        expect(outcome.failed, 2);
        expect(outcome.forRepo('o/r').failed, 2);
        expect(outcome.failures, hasLength(2));
        expect(outcome.failures.first.message, contains('transport failed'));
      },
    );

    test(
      'a cancel refused as gone or not queued is skipped, not failed',
      () async {
        for (final status in <int>[404, 409]) {
          final lines = <String>[];
          final outcome = await executeJanitorPlan(
            planOf(<JanitorAction>[action(JanitorActionKind.cancel, 1)]),
            client((_) async => GitHubReply(statusCode: status)),
            concurrency: 1,
            audit: lines.add,
          );
          expect(outcome.skipped, 1, reason: 'HTTP $status');
          expect(outcome.failed, 0, reason: 'HTTP $status');
          expect(outcome.cancelled, 0, reason: 'HTTP $status');
          expect(outcome.forRepo('o/r').skipped, 1, reason: 'HTTP $status');
          expect(outcome.forRepo('o/r').failed, 0, reason: 'HTTP $status');
          expect(lines, <String>[
            'cancel o/r#1 skipped: HTTP $status',
          ], reason: 'HTTP $status');
        }
      },
    );

    test(
      'a delete 404 is skipped while a delete 409 stays a failure',
      () async {
        final gone = await executeJanitorPlan(
          planOf(<JanitorAction>[action(JanitorActionKind.delete, 3)]),
          client((_) async => GitHubReply(statusCode: 404)),
          concurrency: 1,
        );
        expect(gone.skipped, 1);
        expect(gone.failed, 0);
        expect(gone.forRepo('o/r').skipped, 1);

        final conflict = await executeJanitorPlan(
          planOf(<JanitorAction>[action(JanitorActionKind.delete, 3)]),
          client((_) async => GitHubReply(statusCode: 409)),
          concurrency: 1,
        );
        expect(conflict.skipped, 0);
        expect(conflict.failed, 1);
        expect(conflict.failures.single.statusCode, 409);
      },
    );

    test(
      'a skipped action is not counted as not run when the floor stops it',
      () async {
        final requests = <GitHubRequest>[];
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, 1),
            action(JanitorActionKind.cancel, 2),
            action(JanitorActionKind.cancel, 3),
          ]),
          GitHubClient(
            FakeGitHub((request) async {
              requests.add(request);
              return switch (requests.length) {
                1 => GitHubReply(statusCode: 409),
                2 => GitHubReply(statusCode: 202),
                _ => throw RateFloorReached(null, null, 500),
              };
            }),
            rateFloor: 0,
            maxAttempts: 1,
          ),
          concurrency: 1,
        );
        expect(outcome.skipped, 1);
        expect(outcome.cancelled, 1);
        expect(outcome.stoppedByRateFloor, isTrue);
        expect(outcome.notRun, 1);
      },
    );

    test('the rate floor stops the run and counts what was not run', () async {
      final requests = <GitHubRequest>[];
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[
          action(JanitorActionKind.cancel, 1),
          action(JanitorActionKind.cancel, 2),
          action(JanitorActionKind.delete, 3),
          action(JanitorActionKind.delete, 4),
          action(JanitorActionKind.delete, 5),
        ]),
        GitHubClient(
          FakeGitHub((request) async {
            requests.add(request);
            return switch (requests.length) {
              1 || 2 || 3 => GitHubReply(statusCode: 200),
              4 => throw TransportFailure(request, 'reset'),
              _ => throw RateFloorReached(null, null, 500),
            };
          }),
          rateFloor: 0,
          maxAttempts: 1,
        ),
        concurrency: 1,
      );

      expect(outcome.cancelled, 2);
      expect(outcome.deleted, 1);
      expect(outcome.failed, 1);
      expect(outcome.stoppedByRateFloor, isTrue);
      expect(outcome.notRun, 1);
    });

    test(
      'a failure message is the first line, truncated to 200 chars',
      () async {
        final body = '${'x' * 300}\nsecond line';
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[action(JanitorActionKind.cancel, 1)]),
          client((_) async => GitHubReply(statusCode: 500, body: body)),
          concurrency: 1,
        );

        final message = outcome.failures.single.message;
        expect(message, endsWith('…'));
        expect(message.length, 201);
      },
    );
  });

  group('the default transport', () {
    test('one timed-out read does not poison later reads', () async {
      // Bug 1: JanitorCommand shared one HttpGitHubTransport across the read
      // phase, so one stalled repo's timeout closed that client and every
      // later read failed with it. The default path must give each read its
      // own client, so the stall is isolated. Deterministic at concurrency 1
      // with the stalled repo first: on the shared transport the later repos
      // hit the closed client and all four report read failures; with a
      // per-request transport only the stalled repo does.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) {
        if (request.uri.path == '/repos/arrrrny/stallme/actions/runs') {
          return; // hang: the client times out and closes its own transport
        }
        final response = request.response
          ..statusCode = 200
          ..headers.set('content-type', 'application/json');
        response.write('{"workflow_runs": []}');
        unawaited(response.close());
      });
      final reports = <String>[];
      final command = JanitorCommand(
        apiBase: 'http://127.0.0.1:${server.port}',
        requestTimeout: const Duration(milliseconds: 300),
        resolveToken: () async => 'test-token',
        now: () => DateTime.utc(2026, 12, 11, 12),
        sleep: (duration) async {},
        report: reports.add,
        emit: (_) {},
      );
      int code;
      try {
        code = await command.run(<String>[
          '--owner',
          'arrrrny',
          '--repos',
          'stallme,ok1,ok2,ok3',
          '--concurrency',
          '1',
        ]);
      } catch (error) {
        fail('the shared transport was poisoned by the stalled read: $error');
      }
      expect(
        code,
        1,
        reason: 'one read failed, so the run did not complete cleanly',
      );
      final readFailures = reports
          .where((line) => line.startsWith('janitor: read failed'))
          .toList();
      expect(
        readFailures,
        hasLength(1),
        reason:
            'only the stalled repo fails to read; on the shared transport '
            'the closed client would fail every later read too: '
            '${reports.join('\n')}',
      );
      expect(readFailures.single, contains('stallme'));
    });
  });
}
