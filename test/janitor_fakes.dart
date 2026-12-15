/// Fakes for the janitor's GitHub surface: a transport that never touches the
/// network, and a fixture server that answers the way the REST API does.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A transport a test drives. Every request it saw stays readable, which is how
/// the tests prove the client batched its reads and bounded its mutations.
class FakeGitHub implements GitHubTransport {
  FakeGitHub(this.handler);

  final FakeHandler handler;
  final List<GitHubRequest> requests = <GitHubRequest>[];

  /// The most requests that were ever in flight at once.
  int maxInFlight = 0;
  int _inFlight = 0;

  @override
  Future<GitHubReply> send(GitHubRequest request) async {
    requests.add(request);
    _inFlight += 1;
    if (_inFlight > maxInFlight) maxInFlight = _inFlight;
    try {
      return await handler(request);
    } finally {
      _inFlight -= 1;
    }
  }
}

typedef FakeHandler = FutureOr<GitHubReply> Function(GitHubRequest request);

/// A reply carrying a JSON body.
GitHubReply jsonReply(
  Object? payload, {
  int status = 200,
  Map<String, String> headers = const <String, String>{},
}) => GitHubReply(
  statusCode: status,
  headers: headers,
  body: payload == null ? '' : jsonEncode(payload),
);

/// Serves the recorded fixtures under `test/fixtures/janitor/`: the owner's repo
/// list, one page of workflow runs per repo, and the two mutations the janitor
/// performs. Pagination and the rate headers behave like the real API, so the
/// client's paging and its floor logic are exercised without a network call.
class FixtureApi {
  FixtureApi({
    this.remaining = 4999,
    this.pageSize = 100,
    this.overrides = const <String, GitHubReply>{},
  });

  /// `x-ratelimit-remaining`, decremented by each reply.
  int remaining;
  final int pageSize;

  /// Replies a test wants instead of the fixture's: keyed by `METHOD /path`.
  final Map<String, GitHubReply> overrides;

  /// Mutations the fixture actually performed, as `cancel owner/repo#id`.
  final List<String> mutations = <String>[];

  static const int resetEpoch = 1780000000;

  static final RegExp _runsPath = RegExp(
    r'^/repos/([^/]+)/([^/]+)/actions/runs$',
  );
  static final RegExp _cancelPath = RegExp(
    r'^/repos/([^/]+)/([^/]+)/actions/runs/(\d+)/cancel$',
  );
  static final RegExp _runPath = RegExp(
    r'^/repos/([^/]+)/([^/]+)/actions/runs/(\d+)$',
  );

  GitHubReply respond(GitHubRequest request) {
    final override = overrides['${request.method} ${request.path}'];
    if (override != null) return _rate(override);

    if (request.method == 'GET' && request.path == '/user') {
      return _rate(jsonReply(<String, Object?>{'login': 'arrrrny'}));
    }

    if (request.method == 'GET' &&
        (request.path == '/user/repos' || request.path.startsWith('/users/'))) {
      final page = _pageOf(request);
      final slice = _repos()
          .skip((page - 1) * _perPageOf(request))
          .take(_perPageOf(request))
          .toList();
      return _rate(jsonReply(slice));
    }

    final cancel = _cancelPath.firstMatch(request.path);
    if (request.method == 'POST' && cancel != null) {
      mutations.add(
        'cancel ${cancel.group(1)}/${cancel.group(2)}#${cancel.group(3)}',
      );
      return _rate(GitHubReply(statusCode: 202));
    }

    final delete = _runPath.firstMatch(request.path);
    if (request.method == 'DELETE' && delete != null) {
      mutations.add(
        'delete ${delete.group(1)}/${delete.group(2)}#${delete.group(3)}',
      );
      return _rate(GitHubReply(statusCode: 204));
    }

    final runs = _runsPath.firstMatch(request.path);
    if (request.method == 'GET' && runs != null) {
      final all = _runs(runs.group(2)!);
      final page = _pageOf(request);
      final slice = all
          .skip((page - 1) * _perPageOf(request))
          .take(_perPageOf(request))
          .toList();
      return _rate(
        jsonReply(<String, Object?>{
          'total_count': all.length,
          'workflow_runs': slice,
        }),
      );
    }

    return _rate(
      jsonReply(<String, Object?>{'message': 'Not Found'}, status: 404),
    );
  }

  int _perPageOf(GitHubRequest request) {
    final asked = int.tryParse(request.query['per_page'] ?? '') ?? pageSize;
    return asked < pageSize ? asked : pageSize;
  }

  int _pageOf(GitHubRequest request) =>
      int.tryParse(request.query['page'] ?? '') ?? 1;

  List<Map<String, Object?>> _repos() => _readList('repos.json');

  List<Map<String, Object?>> _runs(String repo) {
    final file = File('test/fixtures/janitor/runs_$repo.json');
    if (!file.existsSync()) return const <Map<String, Object?>>[];
    final body = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    return _asList(body['workflow_runs']);
  }

  List<Map<String, Object?>> _readList(String name) {
    final file = File('test/fixtures/janitor/$name');
    return _asList(jsonDecode(file.readAsStringSync()));
  }

  List<Map<String, Object?>> _asList(Object? value) {
    if (value is! List<Object?>) return const <Map<String, Object?>>[];
    return <Map<String, Object?>>[
      for (final item in value)
        if (item is Map<String, Object?>) item,
    ];
  }

  GitHubReply _rate(GitHubReply reply) {
    remaining -= 1;
    return GitHubReply(
      statusCode: reply.statusCode,
      body: reply.body,
      headers: <String, String>{
        ...reply.headers,
        'x-ratelimit-remaining': '$remaining',
        'x-ratelimit-reset': '$resetEpoch',
      },
    );
  }
}

/// The mixed fixture as the planner sees it: `repo -> runs`, newest first, read
/// from the same recorded bodies the fixture server answers with.
Map<String, List<WorkflowRun>> fixtureRuns() {
  final runs = <String, List<WorkflowRun>>{};
  for (final repo in <String>['zuraffa', 'zorphy']) {
    final body =
        jsonDecode(
              File('test/fixtures/janitor/runs_$repo.json').readAsStringSync(),
            )
            as Map<String, Object?>;
    final list = body['workflow_runs'];
    runs['arrrrny/$repo'] = <WorkflowRun>[
      if (list is List<Object?>)
        for (final item in list)
          if (item is Map<String, Object?>) ?WorkflowRun.parse(item),
    ];
  }
  return runs;
}
