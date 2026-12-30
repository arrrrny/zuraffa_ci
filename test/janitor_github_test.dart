import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// A client whose headers answer at once but whose body never finishes: the
/// mid-body stall a timeout on `fromStream` alone has to bound.
class _StalledBodyClient extends http.BaseClient {
  _StalledBodyClient(this.body);

  final Stream<List<int>> body;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(body, 200);
}

/// A client that never answers, not even the headers.
class _HangingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Completer<http.StreamedResponse>().future;
}

/// A client that answers a complete body at once.
class _AnsweringClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        Stream<List<int>>.value(utf8.encode('{"login": "arrrrny"}')),
        200,
      );
}

/// A client that records the request it was handed and answers an empty body.
class _RecordingClient extends http.BaseClient {
  http.BaseRequest? request;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    this.request = request;
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      200,
    );
  }
}

/// A transport that replays a script of [GitHubReply]s and thrown failures,
/// so a retry policy is observable without a network or a real back-off.
class _ScriptedTransport implements GitHubTransport {
  _ScriptedTransport(this.script);

  final List<Object> script;
  final List<GitHubRequest> requests = <GitHubRequest>[];

  @override
  Future<GitHubReply> send(GitHubRequest request) async {
    requests.add(request);
    final next = script.removeAt(0);
    if (next is GitHubReply) return next;
    throw next;
  }
}

({GitHubClient client, _ScriptedTransport transport, List<Duration> sleeps})
_scripted(
  List<Object> script, {
  int maxAttempts = 4,
  Duration maxBackoff = const Duration(seconds: 60),
}) {
  final transport = _ScriptedTransport(script);
  final sleeps = <Duration>[];
  final client = GitHubClient(
    transport,
    maxAttempts: maxAttempts,
    maxBackoff: maxBackoff,
    now: () => DateTime.utc(2026, 12, 11, 12),
    sleep: (duration) async => sleeps.add(duration),
  );
  return (client: client, transport: transport, sleeps: sleeps);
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

    test(
      'open pull request numbers come from the state=open listing',
      () async {
        final built = build(
          api: FixtureApi(
            overrides: <String, GitHubReply>{
              'GET /repos/arrrrny/zuraffa/pulls': jsonReply(<Object?>[
                <String, Object?>{'number': 491},
                <String, Object?>{'number': 'nope'},
                <String, Object?>{'number': 470},
              ]),
            },
          ),
        );

        final numbers = await built.client.listOpenPullRequestNumbers(
          'arrrrny/zuraffa',
        );

        expect(numbers, <int>{491, 470});
        final reads = built.transport.requests
            .where((request) => request.path == '/repos/arrrrny/zuraffa/pulls')
            .toList();
        expect(reads, hasLength(1));
        expect(reads.single.query['state'], 'open');
        expect(reads.single.query['per_page'], '100');
      },
    );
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

  group('the rate floor re-checked on retries', () {
    test(
      'a transient reply that drops below the floor stops the retry',
      () async {
        // The floor is checked before attempt 1 only. A reply that observes the
        // budget at or below it mid-retry must stop the run instead of spending
        // a request the budget cannot afford; the retry would only hit the same
        // wall (or burn the reservation) after a pointless back-off.
        final built = build(
          rateFloor: 500,
          sequences: <String, List<GitHubReply>>{
            'GET /repos/arrrrny/zuraffa/actions/runs': <GitHubReply>[
              jsonReply(
                <String, Object?>{},
                status: 503,
                headers: const {'x-ratelimit-remaining': '100'},
              ),
              jsonReply(<String, Object?>{'workflow_runs': <Object?>[]}),
            ],
          },
        );

        await expectLater(
          built.client.listRuns('arrrrny/zuraffa'),
          throwsA(isA<RateFloorReached>()),
        );
        expect(
          built.client.requestCount,
          1,
          reason: 'the dropped budget must not spend a retry request',
        );
      },
    );

    test('a transport failure after the budget is spent stops before retrying', () async {
      // The budget was already at the floor when the transient attempt failed:
      // retrying it would spend a request the floor says not to spend. The
      // rate-limited attempt itself still retries (its own wait is the point),
      // but the retry that follows a transport failure must stop.
      var calls = 0;
      final transport = FakeGitHub((request) async {
        calls += 1;
        if (calls == 1) {
          return jsonReply(
            <String, Object?>{},
            status: 429,
            headers: const {
              'x-ratelimit-remaining': '0',
              'x-ratelimit-reset': '${FixtureApi.resetEpoch}',
            },
          );
        }
        if (calls == 2) throw TransportFailure(request, 'connection closed');
        return jsonReply(<String, Object?>{'workflow_runs': <Object?>[]});
      });
      final client = GitHubClient(
        transport,
        rateFloor: 500,
        maxAttempts: 4,
        maxBackoff: Duration.zero,
        now: () => DateTime.utc(2026, 12, 11, 12),
        sleep: (duration) async {},
      );

      await expectLater(
        client.listRuns('arrrrny/zuraffa'),
        throwsA(isA<RateFloorReached>()),
      );
      expect(
        calls,
        2,
        reason: 'the budget-exhausted transport failure must not be retried',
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

    test(
      'GH_TOKEN is honored when GITHUB_TOKEN is unset and loses to it',
      () async {
        // GH_TOKEN is the standard gh/fleet variable; a caller that set only it
        // must not fall through to (or fail for want of) a token.
        expect(
          await resolveGithubToken(
            environment: <String, String>{'GH_TOKEN': ' from-gh-token '},
            ghToken: () async => 'from-gh',
          ),
          'from-gh-token',
          reason: 'GH_TOKEN is honored when GITHUB_TOKEN is unset',
        );
        expect(
          await resolveGithubToken(
            environment: <String, String>{
              'GITHUB_TOKEN': 'from-github',
              'GH_TOKEN': 'from-gh-token',
            },
            ghToken: () async => 'from-gh',
          ),
          'from-github',
          reason: 'GITHUB_TOKEN still wins when both are set',
        );
        expect(
          await resolveGithubToken(
            environment: <String, String>{'GH_TOKEN': '   '},
            ghToken: () async => 'from-gh',
          ),
          'from-gh',
          reason: 'an empty GH_TOKEN falls through to gh',
        );
      },
    );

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

    test('a hung gh CLI is bounded by the token timeout', () async {
      // A fake `gh` first on PATH that blocks until this probe exits: a
      // lookup without a bound would hang the janitor here forever, and a
      // negative bound would return at once. The probe prints the elapsed
      // milliseconds, so both are told apart from the real 10 s wait, and
      // reports whether the timed-out child was still alive afterwards - a
      // bounded wait that leaks the process is not a reap.
      final fakeBin = Directory.systemTemp.createTempSync('zuraffa_ci_gh_');
      addTearDown(() => fakeBin.deleteSync(recursive: true));
      final pidFile = '${fakeBin.path}/gh.pid';
      final gh = File('${fakeBin.path}/gh')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          // A TERM-ignoring child is what proves the escalation: SIGTERM
          // alone would leave it alive, so only the SIGKILL after the abort
          // grace period can reap it.
          "trap '' TERM\n"
          'echo \$\$ > "\$GH_PID_FILE"\n'
          'while kill -0 "\$PPID" 2>/dev/null; do sleep 0.2; done\n',
        );
      Process.runSync('chmod', <String>['+x', gh.path]);

      final watch = Stopwatch()..start();
      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>['run', 'test/fixtures/gh_hang_probe.dart'],
        environment: <String, String>{
          ...Platform.environment,
          'PATH': '${fakeBin.path}:${Platform.environment['PATH'] ?? ''}',
          'GH_PID_FILE': pidFile,
        },
      );
      watch.stop();

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('token=null'));
      expect(
        result.stdout,
        contains('ghAlive=false'),
        reason: 'the timed-out gh child was not killed and reaped',
      );
      expect(
        watch.elapsed,
        greaterThan(const Duration(seconds: 9)),
        reason: 'the hung gh was not given its full bounded wait',
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 90)));
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('transport timeout', () {
    test('a stalled body read is a TransportFailure, not a hang', () async {
      final controller = StreamController<List<int>>();
      addTearDown(controller.close);
      controller.add(utf8.encode('{"login":'));

      final transport = HttpGitHubTransport(
        token: 't',
        client: _StalledBodyClient(controller.stream),
        timeout: const Duration(milliseconds: 100),
      );

      await expectLater(
        transport.send(GitHubRequest('GET', '/user')),
        throwsA(isA<TransportFailure>()),
      );
    });

    test('stalled headers are a TransportFailure too', () async {
      final transport = HttpGitHubTransport(
        token: 't',
        client: _HangingClient(),
        timeout: const Duration(milliseconds: 100),
      );

      await expectLater(
        transport.send(GitHubRequest('GET', '/user')),
        throwsA(isA<TransportFailure>()),
      );
    });

    test('a body that arrives inside the timeout is read whole', () async {
      final transport = HttpGitHubTransport(
        token: 't',
        client: _AnsweringClient(),
        timeout: const Duration(seconds: 5),
      );

      final reply = await transport.send(GitHubRequest('GET', '/user'));

      expect(reply.statusCode, 200);
      expect(reply.json, <String, Object?>{'login': 'arrrrny'});
    });

    test(
      'a timeout replaces an owned client so the retry still works',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var stalled = true;
        server.listen((request) async {
          if (stalled) {
            // Hold the first request open and never answer: its headers stall
            // until the transport timeout fires.
            return;
          }
          request.response.statusCode = 200;
          request.response.write('{"login": "arrrrny"}');
          await request.response.close();
        });
        final transport = HttpGitHubTransport(
          token: 't',
          timeout: const Duration(milliseconds: 300),
          base: 'http://127.0.0.1:${server.port}',
        );
        addTearDown(transport.close);

        await expectLater(
          transport.send(GitHubRequest('GET', '/user')),
          throwsA(isA<TransportFailure>()),
        );
        stalled = false;

        // The stalled connection went with the closed client; the transport
        // replaced the client it owns, so the janitor's retry answers instead
        // of failing forever with `Client is already closed`.
        final reply = await transport.send(GitHubRequest('GET', '/user'));
        expect(reply.statusCode, 200);
        expect(reply.json, <String, Object?>{'login': 'arrrrny'});
      },
    );

    test(
      'a timeout leaves an injected client untouched for its caller',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var stalled = true;
        server.listen((request) async {
          if (stalled) return;
          request.response.statusCode = 200;
          await request.response.close();
        });
        final injected = http.Client();
        addTearDown(injected.close);
        final transport = HttpGitHubTransport(
          token: 't',
          client: injected,
          timeout: const Duration(milliseconds: 300),
          base: 'http://127.0.0.1:${server.port}',
        );

        await expectLater(
          transport.send(GitHubRequest('GET', '/user')),
          throwsA(isA<TransportFailure>()),
        );
        stalled = false;

        // A client the caller injected belongs to the caller: the timeout must
        // not close or replace it — the caller's own next request still works.
        final probe = await injected.send(
          http.Request(
            'GET',
            Uri.parse('http://127.0.0.1:${server.port}/alive'),
          ),
        );
        expect(probe.statusCode, 200);
      },
    );
  });

  group('transient retries', () {
    const path = '/repos/arrrrny/zuraffa/actions/runs';

    test('each transient status is retried on GET', () async {
      for (final status in <int>[502, 503, 504]) {
        final built = _scripted(<Object>[
          GitHubReply(statusCode: status),
          GitHubReply(statusCode: 200),
        ]);

        final reply = await built.client.call(GitHubRequest('GET', path));

        expect(reply.statusCode, 200, reason: '$status');
        expect(built.transport.requests, hasLength(2), reason: '$status');
      }
    });

    test('a transient status is not retried on POST', () async {
      final built = _scripted(<Object>[
        GitHubReply(statusCode: 503),
        GitHubReply(statusCode: 201),
      ]);

      final reply = await built.client.call(GitHubRequest('POST', path));

      expect(reply.statusCode, 503);
      expect(built.transport.requests, hasLength(1));
      expect(built.sleeps, isEmpty);
    });

    test('a transient status is not retried on DELETE', () async {
      final built = _scripted(<Object>[
        GitHubReply(statusCode: 503),
        GitHubReply(statusCode: 204),
      ]);

      final reply = await built.client.call(GitHubRequest('DELETE', path));

      expect(reply.statusCode, 503);
      expect(built.transport.requests, hasLength(1));
    });

    test('a non-transient 5xx is returned at once', () async {
      final built = _scripted(<Object>[
        GitHubReply(statusCode: 500),
        GitHubReply(statusCode: 200),
      ]);

      final reply = await built.client.call(GitHubRequest('GET', path));

      expect(reply.statusCode, 500);
      expect(built.transport.requests, hasLength(1));
    });

    test('a TransportFailure is retried on GET', () async {
      final built = _scripted(<Object>[
        TransportFailure(
          GitHubRequest('GET', path),
          TimeoutException('stalled'),
        ),
        GitHubReply(statusCode: 200),
      ]);

      final reply = await built.client.call(GitHubRequest('GET', path));

      expect(reply.statusCode, 200);
      expect(built.transport.requests, hasLength(2));
      expect(built.sleeps, <Duration>[const Duration(seconds: 2)]);
    });

    test('a TransportFailure is rethrown at once on POST', () async {
      final failure = TransportFailure(
        GitHubRequest('POST', path),
        TimeoutException('stalled'),
      );
      final built = _scripted(<Object>[failure, GitHubReply(statusCode: 201)]);

      await expectLater(
        built.client.call(GitHubRequest('POST', path)),
        throwsA(same(failure)),
      );
      expect(built.transport.requests, hasLength(1));
    });

    test('transient retries are bounded by maxAttempts', () async {
      final built = _scripted(<Object>[
        for (var index = 0; index < 4; index += 1) GitHubReply(statusCode: 503),
      ], maxAttempts: 3);

      final reply = await built.client.call(GitHubRequest('GET', path));

      expect(reply.statusCode, 503);
      expect(built.transport.requests, hasLength(3));
      expect(built.sleeps, hasLength(2));
      expect(built.client.requestCount, 3);
    });

    test('repeated TransportFailures are bounded too', () async {
      final failures = <TransportFailure>[
        for (var index = 0; index < 4; index += 1)
          TransportFailure(
            GitHubRequest('GET', path),
            TimeoutException('stalled'),
          ),
      ];
      final built = _scripted(<Object>[...failures], maxAttempts: 3);

      await expectLater(
        built.client.call(GitHubRequest('GET', path)),
        throwsA(same(failures[2])),
      );
      expect(built.transport.requests, hasLength(3));
    });

    test('the transient backoff doubles and is capped by maxBackoff', () async {
      final built = _scripted(
        <Object>[
          for (var index = 0; index < 4; index += 1)
            GitHubReply(statusCode: 503),
          GitHubReply(statusCode: 200),
        ],
        maxAttempts: 5,
        maxBackoff: const Duration(seconds: 5),
      );

      final reply = await built.client.call(GitHubRequest('GET', path));

      expect(reply.statusCode, 200);
      expect(built.sleeps, <Duration>[
        const Duration(seconds: 2),
        const Duration(seconds: 4),
        const Duration(seconds: 5),
        const Duration(seconds: 5),
      ]);
    });

    test(
      'a non-positive maxAttempts still stops at the first attempt',
      () async {
        final failure = TransportFailure(
          GitHubRequest('GET', path),
          TimeoutException('stalled'),
        );
        final built = _scripted(<Object>[failure], maxAttempts: 0);

        await expectLater(
          built.client.call(GitHubRequest('GET', path)),
          throwsA(same(failure)),
        );
        expect(built.transport.requests, hasLength(1));
      },
    );

    test(
      'a non-positive maxAttempts returns a rate-limited reply at once',
      () async {
        final built = _scripted(<Object>[
          GitHubReply(
            statusCode: 429,
            headers: <String, String>{'retry-after': '1'},
          ),
        ], maxAttempts: 0);

        final reply = await built.client.call(GitHubRequest('GET', path));

        expect(reply.statusCode, 429);
        expect(built.sleeps, isEmpty);
        expect(built.transport.requests, hasLength(1));
      },
    );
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

    test('parse reads the event and the pull request numbers', () {
      final parsed = WorkflowRun.parse(<String, Object?>{
        'id': 7,
        'workflow_id': 3,
        'name': 'CI Gate',
        'head_branch': 'feat/x',
        'event': 'pull_request',
        'status': 'queued',
        'conclusion': null,
        'created_at': '2026-12-10T08:00:00Z',
        'pull_requests': <Object?>[
          <String, Object?>{'number': 42},
          'junk',
          <String, Object?>{'number': 'not-an-int'},
        ],
      });
      expect(parsed, isNotNull);
      expect(parsed!.event, 'pull_request');
      expect(parsed.pullRequestNumbers, <int>[42]);
    });

    test('parse defaults event and pull requests when absent or mistyped', () {
      final absent = WorkflowRun.parse(<String, Object?>{
        'id': 8,
        'name': 'CI',
        'head_branch': 'master',
        'status': 'queued',
        'created_at': '2026-12-10T08:00:00Z',
      });
      expect(absent!.event, isNull);
      expect(absent.pullRequestNumbers, isEmpty);

      final mistyped = WorkflowRun.parse(<String, Object?>{
        'id': 9,
        'name': 'CI',
        'head_branch': 'master',
        'event': 5,
        'status': 'queued',
        'created_at': '2026-12-10T08:00:00Z',
        'pull_requests': <String, Object?>{'number': 1},
      });
      expect(mistyped!.event, isNull);
      expect(mistyped.pullRequestNumbers, isEmpty);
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

  group('the wire pins', () {
    test(
      'the transport sends the token and the GitHub media headers',
      () async {
        final recording = _RecordingClient();
        final transport = HttpGitHubTransport(token: 'tok', client: recording);

        await transport.send(GitHubRequest('GET', '/user'));

        final headers = recording.request!.headers;
        expect(headers['Authorization'], 'Bearer tok');
        expect(headers['Accept'], 'application/vnd.github+json');
        expect(headers['X-GitHub-Api-Version'], '2022-11-28');
        expect(headers['User-Agent'], 'zuraffa_ci');
      },
    );

    test('the defaults bound the wait, the back-off and the floor', () {
      final transport = HttpGitHubTransport(
        token: 't',
        client: _AnsweringClient(),
      );
      addTearDown(transport.close);

      expect(transport.timeout, const Duration(seconds: 60));
      final client = GitHubClient(transport);
      expect(client.rateFloor, 500);
      expect(client.maxBackoff, const Duration(seconds: 60));
    });

    test('one rate header updates its half and keeps the other', () async {
      final remainingOnly = _scripted(<Object>[
        GitHubReply(
          statusCode: 200,
          headers: <String, String>{'x-ratelimit-remaining': '42'},
        ),
      ]);
      remainingOnly.client.rate = RateSnapshot(
        remaining: 1000,
        resetAt: DateTime.utc(2030),
      );
      await remainingOnly.client.call(GitHubRequest('GET', '/x'));
      expect(remainingOnly.client.rate.remaining, 42);
      expect(remainingOnly.client.rate.resetAt, DateTime.utc(2030));

      final resetOnly = _scripted(<Object>[
        GitHubReply(
          statusCode: 200,
          headers: <String, String>{'x-ratelimit-reset': '1780000030'},
        ),
      ]);
      resetOnly.client.rate = const RateSnapshot(remaining: 1000);
      await resetOnly.client.call(GitHubRequest('GET', '/x'));
      expect(resetOnly.client.rate.remaining, 1000);
      expect(
        resetOnly.client.rate.resetAt,
        DateTime.fromMillisecondsSinceEpoch(1780000030 * 1000, isUtc: true),
      );
    });

    test('a 403 body naming a rate limit is a rate limit', () {
      for (final body in <String>[
        'rate limit exceeded',
        'secondary rate-limit',
        'abuse detection',
      ]) {
        expect(
          GitHubReply(statusCode: 403, body: body).rateLimited,
          isTrue,
          reason: body,
        );
      }
    });

    test('the rate-floor message names the budget and the reset', () {
      expect(
        RateFloorReached(12, null, 500).toString(),
        'rate floor reached: 12 request(s) left, floor 500',
      );
      expect(
        RateFloorReached(12, DateTime.utc(2026, 12, 11, 12), 500).toString(),
        'rate floor reached: 12 request(s) left, floor 500, '
        'resets 2026-12-11T12:00:00.000Z',
      );
    });

    test('a long error body is cut at 200 characters', () {
      final message = GitHubFailure(
        GitHubRequest('GET', '/x'),
        GitHubReply(statusCode: 500, body: List.filled(300, 'y').join()),
      ).message;

      expect(message, 'HTTP 500: ${List.filled(200, 'y').join()}…');
    });

    test('a retry-after wins over the reset header it arrived with', () async {
      final built = _scripted(<Object>[
        GitHubReply(
          statusCode: 429,
          headers: <String, String>{
            'retry-after': '7',
            'x-ratelimit-reset': '1780000030',
          },
        ),
        GitHubReply(statusCode: 200),
      ]);

      await built.client.call(GitHubRequest('GET', '/x'));

      expect(built.sleeps, <Duration>[const Duration(seconds: 7)]);
    });

    test('a page that overholds total_count stops the walk', () async {
      // The server's total_count can lag the page it just answered; the walk
      // must stop as soon as the held items reach it, not only on equality.
      final fixture = jsonDecode(
        File('test/fixtures/janitor/runs_zuraffa.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final page = (fixture['workflow_runs'] as List<Object?>).take(4).toList();
      final built = build(
        api: FixtureApi(
          overrides: <String, GitHubReply>{
            'GET /repos/arrrrny/zuraffa/actions/runs': jsonReply(
              <String, Object?>{'total_count': 1, 'workflow_runs': page},
            ),
          },
        ),
      );

      final runs = await built.client.listRuns('arrrrny/zuraffa');

      expect(runs, hasLength(4));
      expect(built.transport.requests, hasLength(1));
    });

    test('the gh fallback asks for the token and reads its exit', () async {
      // The fake gh only answers `auth token` on stdout with exit 0: an empty
      // argv or a non-zero exit must not read as a token.
      final fakeBin = Directory.systemTemp.createTempSync('zuraffa_ci_gh_ok_');
      addTearDown(() => fakeBin.deleteSync(recursive: true));
      final gh = File('${fakeBin.path}/gh')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'if [ "\$1" = auth ] && [ "\$2" = token ]; then\n'
          '  echo fake-token\n'
          '  exit 0\n'
          'fi\n'
          'echo "unexpected args: \$*" >&2\n'
          'exit 1\n',
        );
      Process.runSync('chmod', <String>['+x', gh.path]);

      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>['run', 'test/fixtures/gh_hang_probe.dart'],
        environment: <String, String>{
          ...Platform.environment,
          'PATH': '${fakeBin.path}:${Platform.environment['PATH'] ?? ''}',
        },
      );

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('token=fake-token'));
    });
  });

  group('truncated pagination', () {
    test('an empty page before reaching total_count throws', () async {
      // GitHub caps filtered run queries and can answer an empty page early
      // while total_count is still higher: the walk must fail closed instead
      // of presenting a partial history as complete.
      final fixture = jsonDecode(
        File('test/fixtures/janitor/runs_zuraffa.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final run =
          (fixture['workflow_runs'] as List<Object?>).first
              as Map<String, Object?>;
      final built = _scripted(<Object>[
        jsonReply(<String, Object?>{
          'total_count': 250,
          'workflow_runs': <Map<String, Object?>>[run],
        }),
        jsonReply(<String, Object?>{
          'total_count': 250,
          'workflow_runs': <Object?>[],
        }),
      ]);

      await expectLater(
        built.client.listRuns('arrrrny/zuraffa'),
        throwsA(
          isA<GitHubFailure>().having(
            (failure) => failure.message,
            'message',
            contains('truncated pagination'),
          ),
        ),
      );
    });

    test('exhausting maxPages before total_count throws', () async {
      // maxPages: 1 stops the walk after one full page while total_count is
      // still 250: the truncation must be reported, naming maxPages.
      final fixture = jsonDecode(
        File('test/fixtures/janitor/runs_zuraffa.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final run =
          (fixture['workflow_runs'] as List<Object?>).first
              as Map<String, Object?>;
      final built = _scripted(<Object>[
        jsonReply(<String, Object?>{
          'total_count': 250,
          'workflow_runs': List.filled(100, run),
        }),
      ]);

      await expectLater(
        built.client.listRuns('arrrrny/zuraffa', maxPages: 1),
        throwsA(
          isA<GitHubFailure>().having(
            (failure) => failure.message,
            'message',
            contains('maxPages=1'),
          ),
        ),
      );
    });

    test('an exact total_count still returns normally', () async {
      final fixture = jsonDecode(
        File('test/fixtures/janitor/runs_zuraffa.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final runs = (fixture['workflow_runs'] as List<Object?>).take(2).toList();
      final built = _scripted(<Object>[
        jsonReply(<String, Object?>{'total_count': 2, 'workflow_runs': runs}),
      ]);

      final result = await built.client.listRuns('arrrrny/zuraffa');

      expect(result, hasLength(2));
    });

    test('an empty repo (total_count 0) returns an empty list', () async {
      final built = _scripted(<Object>[
        jsonReply(<String, Object?>{
          'total_count': 0,
          'workflow_runs': <Object?>[],
        }),
      ]);

      expect(await built.client.listRuns('arrrrny/zuraffa'), isEmpty);
    });
  });
}
