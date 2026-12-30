/// The GitHub REST surface the janitor needs, behind a transport an offline
/// test can replace.
///
/// Two rules shape this file, both measured on the fleet rather than assumed:
///
/// * a read is a page of 100, never a request per run — the scratch version
///   asked for a branch's tip once per active run and spent the whole
///   5,000-request budget;
/// * the budget is watched, not discovered by a 403. Every reply carries
///   `x-ratelimit-remaining`, the client stops at `rateFloor` (default 500)
///   before the next request, and it backs off on `retry-after` with a cap
///   rather than retrying into a secondary limit.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show IOException, Platform, Process, ProcessException, ProcessSignal;

import 'package:http/http.dart' as http;

import '../runner/step_process.dart' show abortGracePeriod;

import 'runs.dart';

/// One request: an HTTP method, an API path, and its query parameters.
class GitHubRequest {
  GitHubRequest(
    this.method,
    this.path, {
    Map<String, String> query = const <String, String>{},
  }) : query = Map<String, String>.unmodifiable(query);

  final String method;
  final String path;
  final Map<String, String> query;

  Uri toUri({String base = 'https://api.github.com'}) {
    final uri = Uri.parse('$base$path');
    return query.isEmpty ? uri : uri.replace(queryParameters: query);
  }

  @override
  String toString() => '$method $path';
}

/// One reply: a status, the headers the rate limiter reads, and the body.
class GitHubReply {
  GitHubReply({
    required this.statusCode,
    Map<String, String> headers = const <String, String>{},
    this.body = '',
  }) : headers = <String, String>{
         for (final entry in headers.entries)
           entry.key.toLowerCase(): entry.value,
       };

  final int statusCode;

  /// Lower-cased header names, so a lookup cannot miss on case.
  final Map<String, String> headers;
  final String body;

  bool get ok => statusCode >= 200 && statusCode < 300;

  Object? get json {
    if (body.isEmpty) return null;
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }

  int? get rateLimitRemaining => _intOf(headers['x-ratelimit-remaining']);

  DateTime? get rateLimitResetAt {
    final epoch = _intOf(headers['x-ratelimit-reset']);
    if (epoch == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(epoch * 1000, isUtc: true);
  }

  /// `retry-after`, in seconds. GitHub also sends an HTTP date here; that form
  /// is left alone rather than parsed against a clock the caller may have
  /// faked, so the reset header below answers instead.
  Duration? get retryAfter {
    final seconds = _intOf(headers['retry-after']);
    if (seconds == null || seconds < 0) return null;
    return Duration(seconds: seconds);
  }

  /// A rate rejection arrives as 429, or as 403 with a rate-limit signal in its
  /// headers or body. The distinction matters: the fleet's scratch run reported
  /// 8 "HTTP 403"s that were the primary limit, not a permission problem, and
  /// only one of those two is worth waiting out.
  bool get rateLimited {
    if (statusCode == 429) return true;
    if (statusCode != 403) return false;
    if (rateLimitRemaining == 0) return true;
    if (headers.containsKey('retry-after')) return true;
    return _mentionsRateLimit(body);
  }

  static bool _mentionsRateLimit(String body) {
    final lower = body.toLowerCase();
    return lower.contains('rate limit') ||
        lower.contains('rate-limit') ||
        lower.contains('abuse');
  }

  static int? _intOf(String? raw) =>
      raw == null ? null : int.tryParse(raw.trim());
}

/// Performs one HTTP exchange. The only thing a test has to replace.
abstract class GitHubTransport {
  Future<GitHubReply> send(GitHubRequest request);
}

/// Talks to `api.github.com` over HTTPS with a token.
///
/// The `http.Client` is injectable for the same reason [GitHubTransport] is: a
/// test can answer with recorded JSON, and nothing about a run needs the
/// network. A client passed in belongs to the caller; one created here is
/// closed by [close].
class HttpGitHubTransport implements GitHubTransport {
  HttpGitHubTransport({
    required this.token,
    http.Client? client,
    this.timeout = const Duration(seconds: 60),
    this.base = 'https://api.github.com',
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  /// The client this transport talks through. One passed in belongs to the
  /// caller and is never closed here; one created here is closed by [close]
  /// and, after a stalled-request timeout, replaced so a retry gets a fresh
  /// connection pool instead of a permanently closed client.
  http.Client get client => _client;
  http.Client _client;
  final bool _ownsClient;
  final String token;
  final Duration timeout;
  final String base;

  /// Closes the client, but only when this instance created it.
  void close() {
    if (_ownsClient) _client.close();
  }

  @override
  Future<GitHubReply> send(GitHubRequest request) async {
    final message = http.Request(request.method, request.toUri(base: base))
      ..headers.addAll(<String, String>{
        'Authorization': 'Bearer $token',
        'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'zuraffa_ci',
      });
    // A dropped connection, a timeout or a TLS failure is not an HTTP answer:
    // it is wrapped so every caller handles it as a transport error instead of
    // dying on a stack trace with no summary.
    try {
      final streamed = await _client.send(message).timeout(timeout);
      // `send` bounds the headers only: the body arrives as a stream after
      // them, and a connection that stalls mid-body would hang fromStream
      // forever, so the same bound wraps the whole body read.
      final response = await http.Response.fromStream(streamed)
          .timeout(timeout);
      return GitHubReply(
        statusCode: response.statusCode,
        headers: response.headers,
        body: response.body,
      );
    } on http.ClientException catch (error) {
      throw TransportFailure(request, error);
    } on TimeoutException catch (error) {
      // The timeout bounds the wait, not the socket: `Response.fromStream`
      // keeps its subscription on a stalled body, and a headers timeout
      // leaves the request in flight. A client this transport created is
      // closed to release the stalled connection (an injected one belongs to
      // the caller and is left alone) and immediately replaced, so the
      // janitor's next retry gets a working client instead of failing fast
      // forever with `Client is already closed`.
      if (_ownsClient) {
        _client.close();
        _client = http.Client();
      }
      throw TransportFailure(request, error);
    } on IOException catch (error) {
      throw TransportFailure(request, error);
    }
  }
}

/// What the last reply said about the budget.
class RateSnapshot {
  const RateSnapshot({this.remaining, this.resetAt});

  final int? remaining;
  final DateTime? resetAt;

  @override
  String toString() =>
      '${remaining ?? 'unknown'} remaining${resetAt == null ? '' : ', resets ${resetAt!.toUtc().toIso8601String()}'}';
}

/// Thrown instead of spending a request the budget cannot afford.
class RateFloorReached implements Exception {
  RateFloorReached(this.remaining, this.resetAt, this.floor);

  final int? remaining;
  final DateTime? resetAt;
  final int floor;

  @override
  String toString() =>
      'rate floor reached: $remaining request(s) left, floor '
      '$floor${resetAt == null ? '' : ', resets ${resetAt!.toUtc().toIso8601String()}'}';
}

/// A request that never reached GitHub: a dropped connection, a timeout, a TLS
/// failure. Distinct from [GitHubFailure], which is an answer.
class TransportFailure implements Exception {
  TransportFailure(this.request, this.cause);

  final GitHubRequest request;
  final Object cause;

  String get message => 'transport failed: $cause';

  @override
  String toString() => '$request failed — $message';
}

/// A request that came back non-2xx and is not worth retrying.
class GitHubFailure implements Exception {
  GitHubFailure(this.request, this.reply);

  final GitHubRequest request;
  final GitHubReply reply;

  String get message {
    final body = reply.body.trim();
    if (body.isEmpty) return 'HTTP ${reply.statusCode}';
    final firstLine = body.split('\n').first.trim();
    return 'HTTP ${reply.statusCode}: '
        '${firstLine.length > 200 ? '${firstLine.substring(0, 200)}…' : firstLine}';
  }

  @override
  String toString() => '$request failed — $message';
}

/// The client: paging, the budget, and the back-off.
class GitHubClient {
  GitHubClient(
    this.transport, {
    this.rateFloor = 500,
    this.maxAttempts = 4,
    this.maxBackoff = const Duration(seconds: 60),
    DateTime Function()? now,
    Future<void> Function(Duration duration)? sleep,
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _sleep = sleep ?? _defaultSleep;

  final GitHubTransport transport;

  /// Stop before the next request once the budget is at or below this. The
  /// fleet shares one budget with the release train: eating the last 500
  /// requests blocks unrelated work for an hour.
  final int rateFloor;

  /// How many times one request may be attempted while it is rate limited.
  final int maxAttempts;

  /// The longest a single back-off may wait, whatever `retry-after` said.
  final Duration maxBackoff;

  final DateTime Function() _now;
  final Future<void> Function(Duration duration) _sleep;

  RateSnapshot rate = const RateSnapshot();

  /// Every request sent, retries included — the measure of what an invocation
  /// cost.
  int requestCount = 0;

  static Future<void> _defaultSleep(Duration duration) =>
      Future<void>.delayed(duration);

  /// Sends [request], stopping at the floor and backing off when rate limited.
  ///
  /// A transient failure of an idempotent read is retried the same way: a
  /// `502`/`503`/`504` reply, or a [TransportFailure], earns another attempt on
  /// `GET`. A mutation (`POST`, `DELETE`) is never retried on a transient
  /// failure: the request may have been applied while its answer was lost, and
  /// a second send would apply it twice.
  Future<GitHubReply> call(GitHubRequest request) async {
    final remaining = rate.remaining;
    if (remaining != null && remaining <= rateFloor) {
      throw RateFloorReached(remaining, rate.resetAt, rateFloor);
    }
    final idempotent = request.method == 'GET';
    for (var attempt = 1; ; attempt += 1) {
      requestCount += 1;
      final GitHubReply reply;
      try {
        reply = await transport.send(request);
      } on TransportFailure {
        if (!idempotent || attempt >= maxAttempts) rethrow;
        // Re-check the budget before retrying: a reply dropped it to or below
        // the floor, and retrying would spend a request it cannot afford. The
        // rate-limited path below is the one exception — it waits out the
        // reset and must still be allowed its retry.
        final left = rate.remaining;
        if (left != null && left <= rateFloor) {
          throw RateFloorReached(left, rate.resetAt, rateFloor);
        }
        await _sleep(_backoff(attempt));
        continue;
      }
      _observe(reply);
      if (reply.ok) return reply;
      if (reply.rateLimited) {
        if (attempt >= maxAttempts) return reply;
        await _sleep(_waitFor(reply, attempt));
        continue;
      }
      if (_transient(reply) && idempotent && attempt < maxAttempts) {
        // Same re-check: the transient reply just observed a budget at the
        // floor, so the retry would be wasted.
        final left = rate.remaining;
        if (left != null && left <= rateFloor) {
          throw RateFloorReached(left, rate.resetAt, rateFloor);
        }
        await _sleep(_backoff(attempt));
        continue;
      }
      return reply;
    }
  }

  /// The authenticated user's login.
  Future<String> authenticatedLogin() async {
    final request = GitHubRequest('GET', '/user');
    final reply = await call(request);
    if (!reply.ok) throw GitHubFailure(request, reply);
    final body = reply.json;
    final login = body is Map<String, Object?> ? body['login'] : null;
    if (login is! String || login.isEmpty) throw GitHubFailure(request, reply);
    return login;
  }

  /// The repos [owner] owns, as `owner/name`. A repo owned by anyone else is
  /// dropped: a fork in the listing is not this owner's queue to clean.
  Future<List<String>> listOwnerRepos(
    String owner, {
    bool authenticated = false,
  }) async {
    // `/user/repos?affiliation=owner` needs no permission beyond the token's
    // own owner; `/users/{owner}/repos` is the public listing.
    final request = authenticated
        ? GitHubRequest(
            'GET',
            '/user/repos',
            query: const <String, String>{'affiliation': 'owner'},
          )
        : GitHubRequest(
            'GET',
            '/users/$owner/repos',
            query: const <String, String>{'type': 'owner'},
          );
    final items = await _pages(request);
    final repos = <String>[];
    for (final item in items) {
      final name = item['name'];
      final ownerField = item['owner'];
      final login = ownerField is Map<String, Object?>
          ? ownerField['login']
          : null;
      if (name is! String || name.isEmpty) continue;
      if (login is String && login != owner) continue;
      repos.add('$owner/$name');
    }
    repos.sort();
    return repos;
  }

  /// The numbers of the open pull requests in [repo].
  Future<Set<int>> listOpenPullRequestNumbers(String repo) async {
    final items = await _pages(
      GitHubRequest(
        'GET',
        '/repos/$repo/pulls',
        query: const <String, String>{'state': 'open'},
      ),
    );
    return <int>{
      for (final item in items)
        if (item['number'] is int) item['number'] as int,
    };
  }

  /// Every run in [repo], newest first, in pages of 100.
  Future<List<WorkflowRun>> listRuns(String repo, {int maxPages = 500}) async {
    final items = await _pages(
      GitHubRequest('GET', '/repos/$repo/actions/runs'),
      itemsKey: 'workflow_runs',
      maxPages: maxPages,
    );
    return <WorkflowRun>[for (final item in items) ?WorkflowRun.parse(item)];
  }

  /// Walks a paginated endpoint. [itemsKey] is the array field inside the body;
  /// null means the body IS the array (how `/user/repos` answers).
  Future<List<Map<String, Object?>>> _pages(
    GitHubRequest base, {
    String? itemsKey,
    int perPage = 100,
    int maxPages = 500,
  }) async {
    final items = <Map<String, Object?>>[];
    int? lastTotal;
    GitHubReply? lastReply;
    for (var page = 1; page <= maxPages; page += 1) {
      final reply = await call(
        GitHubRequest(
          base.method,
          base.path,
          query: <String, String>{
            ...base.query,
            'per_page': '$perPage',
            'page': '$page',
          },
        ),
      );
      lastReply = reply;
      if (!reply.ok) throw GitHubFailure(base, reply);
      final body = reply.json;
      final Object? listed = itemsKey == null
          ? body
          : (body is Map<String, Object?> ? body[itemsKey] : null);
      if (listed is! List<Object?>) {
        throw GitHubFailure(
          base,
          GitHubReply(
            statusCode: reply.statusCode,
            headers: reply.headers,
            body: 'the reply carried no ${itemsKey ?? 'array'}',
          ),
        );
      }
      final batch = <Map<String, Object?>>[
        for (final item in listed)
          if (item is Map<String, Object?>) item,
      ];
      items.addAll(batch);
      final total = body is Map<String, Object?> ? body['total_count'] : null;
      if (total is int) lastTotal = total;
      if (batch.isEmpty) {
        // Fail closed: an empty page before reaching total_count means the
        // listing is truncated, not complete.
        if (lastTotal != null && items.length < lastTotal) {
          throw GitHubFailure(
            base,
            GitHubReply(
              statusCode: reply.statusCode,
              headers: reply.headers,
              body:
                  'truncated pagination: received ${items.length} of $lastTotal items',
            ),
          );
        }
        break;
      }
      if (total is int) {
        if (items.length >= total) break;
      } else if (batch.length < perPage) {
        break;
      }
    }
    if (lastTotal != null && items.length < lastTotal) {
      // maxPages was exhausted before the walk reached total_count.
      final last = lastReply!;
      throw GitHubFailure(
        base,
        GitHubReply(
          statusCode: last.statusCode,
          headers: last.headers,
          body:
              'truncated pagination: received ${items.length} of $lastTotal items (maxPages=$maxPages)',
        ),
      );
    }
    return items;
  }

  void _observe(GitHubReply reply) {
    final remaining = reply.rateLimitRemaining;
    final resetAt = reply.rateLimitResetAt;
    if (remaining == null && resetAt == null) return;
    rate = RateSnapshot(
      remaining: remaining ?? rate.remaining,
      resetAt: resetAt ?? rate.resetAt,
    );
  }

  /// A server-side hiccup: the request itself was well formed, so trying it
  /// again can succeed.
  static bool _transient(GitHubReply reply) =>
      reply.statusCode == 502 ||
      reply.statusCode == 503 ||
      reply.statusCode == 504;

  /// Exponential wait for attempt [attempt], capped like a rate-limit wait so
  /// a long outage cannot park the run.
  Duration _backoff(int attempt) {
    final wait = Duration(seconds: 1 << attempt);
    return wait > maxBackoff ? maxBackoff : wait;
  }

  Duration _waitFor(GitHubReply reply, int attempt) {
    var wait = reply.retryAfter;
    if (wait == null) {
      final reset = reply.rateLimitResetAt ?? rate.resetAt;
      if (reset != null) {
        final delta = reset.difference(_now());
        wait = delta.isNegative ? Duration.zero : delta;
      }
    }
    wait ??= Duration(seconds: 1 << attempt);
    return wait > maxBackoff ? maxBackoff : wait;
  }
}

/// `GITHUB_TOKEN`, else `GH_TOKEN`, else whatever `gh auth token` prints,
/// else null.
///
/// All three sources are named in the usage error, because a caller that has
/// one and not the other needs to know which one this run looked for.
Future<String?> resolveGithubToken({
  Map<String, String>? environment,
  Future<String?> Function()? ghToken,
}) async {
  final env = (environment ?? Platform.environment);
  final fromEnv = env['GITHUB_TOKEN'] ?? env['GH_TOKEN'];
  if (fromEnv != null && fromEnv.trim().isNotEmpty) return fromEnv.trim();
  final fromGh = await (ghToken ?? _ghAuthToken)();
  if (fromGh == null) return null;
  final trimmed = fromGh.trim();
  return trimmed.isEmpty ? null : trimmed;
}

Future<String?> _ghAuthToken() async {
  final Process process;
  try {
    process = await Process.start('gh', <String>['auth', 'token']);
  } on ProcessException {
    return null;
  }
  await process.stdin.close();
  // Read the output while the child runs: awaiting the exit code first would
  // deadlock on a child whose output fills the pipe buffer.
  final output = process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();
  unawaited(output.then((_) {}, onError: (Object _) {}));
  unawaited(process.stderr.drain<void>().then((_) {}, onError: (Object _) {}));
  try {
    // A hung `gh` (a credential prompt, a wedged helper) must not wedge the
    // whole janitor run: the token lookup is one bounded attempt.
    final exitCode = await process.exitCode.timeout(
      const Duration(seconds: 10),
    );
    if (exitCode != 0) return null;
    return await output;
  } on TimeoutException {
    // The wait is bounded, so the child must be too: SIGTERM first, the
    // uncatchable kill after the abort grace period, and the exit is awaited
    // either way so the timed-out `gh` is reaped instead of leaking.
    process.kill(ProcessSignal.sigterm);
    try {
      await process.exitCode.timeout(abortGracePeriod);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
    return null;
  }
}
