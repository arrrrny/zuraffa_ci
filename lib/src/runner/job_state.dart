/// Mutable state of one job's execution, shared with its composite actions.
library;

import 'dart:convert';

import 'step_process.dart';

/// The step list, notes, gaps, env and outputs one job accumulates.
class JobState {
  final List<StepResult> steps = <StepResult>[];
  final List<String> notes = <String>[];
  final List<String> gaps = <String>[];

  /// Each step's `$GITHUB_STEP_SUMMARY` content, aggregated in step order as
  /// a `### <step name>` block. `$GITHUB_STEP_SUMMARY` is one job-scoped file
  /// on GitHub; locally every step gets its own path, so the content would be
  /// discarded with the step without this list (the gap PR #356's review
  /// found). Composite inner steps aggregate through their own recursive
  /// `execute` call; a `uses:` step itself writes no content of its own.
  final List<String> stepSummaries = <String>[];
  Map<String, String> jobEnv = <String, String>{};

  /// True once a non-advisory step failed. Shared with composite actions, so
  /// a nested step sees the same status `success()`, `failure()` and
  /// `always()` do: GitHub tracks it per job, not per step list.
  bool failed = false;

  /// Directories a step published through `$GITHUB_PATH`, newest first.
  final List<String> jobPath = <String>[];

  /// Step outputs, scoped to the job the way GitHub scopes them.
  final Map<String, Map<String, String>> stepOutputs =
      <String, Map<String, String>>{};
}

/// Reads the `KEY=VALUE` lines GitHub writes to `$GITHUB_OUTPUT` /
/// `$GITHUB_ENV`. The heredoc form (`KEY<<DELIM`) is supported too.
Map<String, String> parseKeyValues(String contents) {
  final values = <String, String>{};
  final lines = const LineSplitter().convert(contents);
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.isEmpty) continue;
    final heredoc = RegExp(r'^([A-Za-z_][A-Za-z0-9_-]*?)<<(.+)$')
        .firstMatch(line);
    if (heredoc != null) {
      final key = heredoc.group(1)!;
      final delimiter = heredoc.group(2)!;
      final buffer = <String>[];
      i += 1;
      while (i < lines.length && lines[i] != delimiter) {
        buffer.add(lines[i]);
        i += 1;
      }
      values[key] = buffer.join('\n');
      continue;
    }
    final eq = line.indexOf('=');
    if (eq > 0) values[line.substring(0, eq)] = line.substring(eq + 1);
  }
  return values;
}

/// A human step duration: seconds under a minute, `1m5s` above it.
String formatStepDuration(double seconds) {
  if (seconds < 59.95) return '${seconds.toStringAsFixed(1)}s';
  final total = seconds.round();
  final minutes = total ~/ 60;
  final remainder = total % 60;
  return '${minutes}m${remainder}s';
}
