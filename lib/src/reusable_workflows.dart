/// Remote reusable workflow references and their pinned sources.
///
/// A generated caller workflow is often nothing but a SHA-pinned call:
///
/// ```yaml
/// jobs:
///   ci:
///     uses: arrrrny/zuraffa_ci/.github/workflows/reusable-flutter.yml@<sha>
/// ```
///
/// GitHub runs the called workflow; a local run must fetch the same workflow
/// at the same ref to build a plan from it. [ReusableWorkflowRef] names one
/// call, [resolveRemoteReusableWorkflows] collects every call a checkout makes
/// (following nested calls), and [fetchReusableWorkflow] reads one from
/// GitHub.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'janitor/github.dart' show resolveGithubToken;

/// A job-level `uses: owner/repo/path@ref` reference to a reusable workflow.
class ReusableWorkflowRef {
  const ReusableWorkflowRef({
    required this.owner,
    required this.repo,
    required this.path,
    required this.ref,
  });

  final String owner;
  final String repo;

  /// The workflow file inside the repository, e.g.
  /// `.github/workflows/reusable-flutter.yml`.
  final String path;

  /// The git ref the call is pinned to: a branch, a tag or a commit SHA.
  final String ref;

  /// The identity used as the cache key and in messages.
  String get key => '$owner/$repo/$path@$ref';

  /// The raw file URL: the public read path, no token needed.
  Uri get rawUri =>
      Uri.https('raw.githubusercontent.com', '/$owner/$repo/$ref/$path');

  /// The contents API URL: the authenticated read path, used when the raw
  /// host answers a private repository with a 404.
  Uri get apiUri => Uri.https(
    'api.github.com',
    '/repos/$owner/$repo/contents/$path',
    <String, String>{'ref': ref},
  );

  /// Parses a job-level `uses:` value, or returns null when it is not a
  /// remote reusable workflow call (a local `./…` path, an action reference
  /// without a path, or a `uses:` with no `@ref`).
  static ReusableWorkflowRef? parse(String uses) {
    if (uses.startsWith('./')) return null;
    final at = uses.lastIndexOf('@');
    if (at <= 0 || at == uses.length - 1) return null;
    final target = uses.substring(0, at);
    final ref = uses.substring(at + 1);
    final segments = target.split('/');
    if (segments.length < 4) return null;
    final owner = segments[0];
    final repo = segments[1];
    final path = segments.skip(2).join('/');
    if (!_isValidSegment(owner) ||
        !_isValidSegment(repo) ||
        !_isValidPath(path) ||
        !_isValidRef(ref)) {
      return null;
    }
    return ReusableWorkflowRef(owner: owner, repo: repo, path: path, ref: ref);
  }

  /// An owner/repo segment: non-empty, not `.`/`..`, and free of whitespace.
  static bool _isValidSegment(String segment) =>
      segment.isNotEmpty &&
      segment != '.' &&
      segment != '..' &&
      !segment.contains(' ');

  /// A path: every segment non-empty and not `.`/`..` (no traversal).
  static bool _isValidPath(String path) => path
      .split('/')
      .every(
        (segment) => segment.isNotEmpty && segment != '.' && segment != '..',
      );

  /// A ref: no `..` and no whitespace.
  static bool _isValidRef(String ref) =>
      !ref.contains('..') && !ref.contains(' ');

  @override
  String toString() => key;
}

/// Reads one pinned reusable workflow, or null when it cannot be read.
typedef ReusableWorkflowFetch = Future<String?> Function(
  ReusableWorkflowRef ref,
);

/// Fetch budget for one workflow file.
const Duration _fetchTimeout = Duration(seconds: 30);

/// Reads [ref] from GitHub: the raw file first (public repositories need no
/// credential), then the contents API with a token when raw answers a miss
/// (a private repository hides itself behind a 404).
///
/// [client], [environment] and [ghToken] are the test seams; a run leaves them
/// unset and uses the ambient client and the lane's GitHub credential. Any
/// transport failure is a null: an unreachable workflow is reported as a
/// skipped call by the caller, never as a crash of the whole gate.
Future<String?> fetchReusableWorkflow(
  ReusableWorkflowRef ref, {
  http.Client? client,
  Map<String, String>? environment,
  Future<String?> Function()? ghToken,
}) async {
  final httpClient = client ?? http.Client();
  try {
    final raw = await _read(httpClient, ref.rawUri);
    if (raw != null) return raw;
    final token = await resolveGithubToken(
      environment: environment,
      ghToken: ghToken,
    );
    if (token == null) return null;
    return await _read(
      httpClient,
      ref.apiUri,
      headers: <String, String>{
        'Authorization': 'Bearer $token',
        'Accept': 'application/vnd.github.raw',
      },
    );
  } on Exception {
    return null;
  } finally {
    if (client == null) httpClient.close();
  }
}

Future<String?> _read(
  http.Client client,
  Uri uri, {
  Map<String, String> headers = const <String, String>{},
}) async {
  final response = await client
      .get(uri, headers: headers)
      .timeout(_fetchTimeout);
  if (response.statusCode != 200) return null;
  return utf8.decode(response.bodyBytes, allowMalformed: true);
}

/// Every workflow file under [repoRoot]/.github/workflows, in file-name order.
///
/// The one scan both the loader and the remote resolver seed from, so they
/// cannot drift on what counts as a workflow file.
List<File> workflowFiles(String repoRoot) {
  final dir = Directory(p.join(repoRoot, '.github', 'workflows'));
  if (!dir.existsSync()) return const <File>[];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    return name.endsWith('.yml') || name.endsWith('.yaml');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
}

/// How many pinned workflows one resolution fetches at a time.
const int _maxConcurrentFetches = 4;

/// The wall-clock budget for one resolution: a network that blackholes
/// packets cannot stall the gate for 30 s per pinned ref.
const Duration _resolveDeadline = Duration(minutes: 2);

/// Collects the source of every remote reusable workflow a checkout calls.
///
/// Seeds from the job-level `uses:` of every workflow under
/// [repoRoot]/.github/workflows, then follows the calls inside each fetched
/// document to [maxNesting] levels. Each reference is fetched once (a cycle
/// costs one fetch per distinct ref), at most [maxConcurrent] at a time and
/// within one overall [deadline]. A reference that cannot be fetched is a
/// [onGap] line, not a failure: the rest of the plan still builds.
Future<Map<String, String>> resolveRemoteReusableWorkflows({
  required String repoRoot,
  required ReusableWorkflowFetch fetch,
  int maxNesting = 5,
  int maxConcurrent = _maxConcurrentFetches,
  Duration deadline = _resolveDeadline,
  void Function(String message)? onGap,
}) async {
  final resolved = <String, String>{};
  final failed = <String>{};
  // Every key queued or being fetched: a nested call shared by two in-flight
  // documents is fetched once.
  final inFlight = <String>{};
  final pending = <({ReusableWorkflowRef ref, int depth})>[];

  void enqueue(String source, int depth) {
    for (final ref in _refsIn(source)) {
      if (resolved.containsKey(ref.key) || failed.contains(ref.key)) continue;
      if (!inFlight.add(ref.key)) continue;
      pending.add((ref: ref, depth: depth));
    }
  }

  void recordGap(String key) {
    inFlight.remove(key);
    failed.add(key);
    onGap?.call('reusable workflow could not be fetched: $key');
  }

  for (final file in workflowFiles(repoRoot)) {
    enqueue(file.readAsStringSync(), 0);
  }

  final stopwatch = Stopwatch()..start();
  while (pending.isNotEmpty) {
    final batch = <({ReusableWorkflowRef ref, int depth})>[];
    while (pending.isNotEmpty && batch.length < maxConcurrent) {
      batch.add(pending.removeAt(0));
    }
    final remaining = deadline - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      for (final entry in batch) {
        recordGap(entry.ref.key);
      }
      continue;
    }
    final sources = await Future.wait(
      batch.map((entry) async {
        try {
          return await fetch(entry.ref).timeout(remaining);
        } on TimeoutException {
          return null;
        } on Exception {
          return null;
        }
      }),
    );
    for (var i = 0; i < batch.length; i++) {
      final entry = batch[i];
      final key = entry.ref.key;
      final source = sources[i];
      if (source == null) {
        recordGap(key);
        continue;
      }
      inFlight.remove(key);
      resolved[key] = source;
      if (entry.depth + 1 < maxNesting) enqueue(source, entry.depth + 1);
    }
  }
  return resolved;
}

/// Every remote reusable workflow reference in one workflow document.
Iterable<ReusableWorkflowRef> _refsIn(String source) sync* {
  final Object? document;
  try {
    document = loadYaml(source);
  } on YamlException {
    return;
  }
  if (document is! Map) return;
  final jobs = document['jobs'];
  if (jobs is! Map) return;
  for (final job in jobs.values) {
    if (job is! Map) continue;
    final uses = job['uses'];
    if (uses is! String) continue;
    final ref = ReusableWorkflowRef.parse(uses);
    if (ref != null) yield ref;
  }
}
