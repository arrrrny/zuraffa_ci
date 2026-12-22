/// The registry seam and the records the train reports.
part of '../train_runner.dart';

/// The versions a registry serves for a package.
abstract class TrainRegistry {
  /// Every published version of [package].
  Future<Set<String>> versions(String package);

  /// Releases what this registry owns. The default owns nothing.
  void close() {}
}

/// A registry read over HTTP.
class HostedTrainRegistry implements TrainRegistry {
  HostedTrainRegistry({required this.base, http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;

  /// The registry base URL, for example `https://pub.zuzu.dev`.
  final String base;
  final http.Client _client;
  final bool _ownsClient;

  /// Closes the HTTP client, when this registry created it.
  ///
  /// A client the caller supplied stays open: its lifetime is the caller's.
  @override
  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }

  @override
  Future<Set<String>> versions(String package) async {
    try {
      final response = await _client
          .get(Uri.parse('$base/api/packages/$package'))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        return const <String>{};
      }
      final body = jsonDecode(response.body);
      if (body is! Map) {
        return const <String>{};
      }
      final versions = body['versions'];
      if (versions is! List) {
        return const <String>{};
      }
      return <String>{
        for (final version in versions)
          if (version is Map && version['version'] is String)
            version['version'] as String,
      };
    } on Object {
      // A registry that cannot be read answers nothing; the caller's dedupe
      // then re-publishes, which the registry refuses if it already has it.
      return const <String>{};
    }
  }
}

/// How one repo ended.
enum StopOutcome { ok, skipped, failed }

/// One repo's line in the summary.
class TrainRecord {
  const TrainRecord({
    required this.repo,
    required this.outcome,
    required this.detail,
  });

  /// The repo directory name.
  final String repo;

  /// What happened.
  final StopOutcome outcome;

  /// Why, in one line.
  final String detail;
}

/// The train's verdict over the whole fleet.
class TrainSummary {
  TrainSummary(this.records);

  /// One record per repo the train visited.
  final List<TrainRecord> records;

  /// Repos published and tagged.
  int get ok => records.where((r) => r.outcome == StopOutcome.ok).length;

  /// Repos that did not publish, and why.
  int get skipped =>
      records.where((r) => r.outcome == StopOutcome.skipped).length;

  /// Repos that failed.
  int get failed =>
      records.where((r) => r.outcome == StopOutcome.failed).length;
}

/// How long the train waits between registry polls, and how many polls.
typedef Pause = Future<void> Function(Duration duration);
