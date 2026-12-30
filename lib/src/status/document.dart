part of '../status.dart';

/// What a probe concluded about one running step.
enum OperationVerdict {
  /// Alive and writing output within the heartbeat.
  aliveProgressing,

  /// Alive, silent for longer than the heartbeat, but consuming CPU.
  aliveQuiet,

  /// Alive, silent, and consuming no CPU: the shape of a hang.
  suspectedHang,

  /// The process is gone and reported success.
  done,

  /// The process is gone and reported a failure.
  failed,

  /// Not alive and nothing recorded its outcome.
  unknown,
}

/// One polled snapshot of a running (or finished) step.
class OperationStatus {
  OperationStatus({
    required this.pid,
    required this.alive,
    required this.verdict,
    this.phase,
    this.elapsed,
    this.cpu,
    this.lastOutputAge,
    this.done,
    this.total,
    this.etaSeconds,
    this.exitCode,
  });

  /// The process the snapshot describes.
  final int pid;

  /// Whether the process was alive when polled.
  final bool alive;

  /// The probe's conclusion.
  final OperationVerdict verdict;

  /// The step's phase name, when the caller knows it.
  final String? phase;

  /// How long the step has been running, when it can be read.
  final Duration? elapsed;

  /// CPU time the process has consumed.
  final Duration? cpu;

  /// How long since the step last wrote output.
  final Duration? lastOutputAge;

  /// Units of work finished, when the caller knows a total.
  final int? done;

  /// Units of work planned.
  final int? total;

  /// Best-effort remaining time, when a denominator exists.
  final int? etaSeconds;

  /// The step's exit code, when it has already finished.
  final int? exitCode;

  /// The wire form of the snapshot.
  Map<String, Object?> toJson() => <String, Object?>{
    'pid': pid,
    'alive': alive,
    'verdict': verdict.name,
    'phase': phase,
    'elapsedSeconds': elapsed?.inSeconds,
    'cpuSeconds': cpu?.inSeconds,
    'lastOutputAgeSeconds': lastOutputAge?.inSeconds,
    'done': done,
    'total': total,
    'etaSeconds': etaSeconds,
    'exitCode': exitCode,
  };

  /// The one-line human form.
  String render() {
    final age = lastOutputAge;
    final eta = etaSeconds;
    final spent = elapsed;
    final burned = cpu;
    final parts = <String>[
      alive ? 'alive' : 'not running',
      ?phase,
      if (done != null && total != null) '$done/$total',
      if (spent != null) 'elapsed ${renderSeconds(spent.inSeconds)}',
      if (burned != null) 'cpu ${renderSeconds(burned.inSeconds)}',
      if (age != null) 'last output ${renderSeconds(age.inSeconds)} ago',
      if (eta != null) 'eta ${renderSeconds(eta)}',
      verdict.name,
    ];
    return parts.join('  ');
  }
}

/// Renders a status document `zci run` wrote, in this command's own vocabulary.
///
/// One document, two producers (`zci run` while a command runs, `zci status
/// --pid` for a step zci does not own) and one reader: an agent that knows
/// these field names never needs a second parser.
String renderStatusDocument(Map<String, Object?> document) {
  final alive = document['alive'] == true;
  final operation = document['operation'];
  final elapsed = document['elapsedSeconds'];
  final cpu = document['cpuSeconds'];
  final age = document['lastOutputAgeSeconds'];
  final done = document['done'];
  final total = document['total'];
  final eta = document['etaSeconds'];
  final parts = <String>[
    alive ? 'alive' : 'not running',
    if (operation is String) operation,
    '${document['phase'] ?? (alive ? 'running' : 'finished')}',
    if (done != null) '$done/${total ?? '?'}',
    if (elapsed is int) 'elapsed ${renderSeconds(elapsed)}',
    if (cpu is int) 'cpu ${renderSeconds(cpu)}',
    if (age is int) 'last output ${renderSeconds(age)} ago',
    if (eta is int) 'eta ${renderSeconds(eta)}',
    '${document['verdict'] ?? 'unknown'}',
    if (document['timedOut'] == true) 'timed out',
  ];
  return parts.join('  ');
}

/// Whether [document] is a `ProgressEvent` snapshot written by a
/// `--progress-file`, rather than a `zci run` status document.
bool isProgressEventDocument(Map<String, Object?> document) {
  final event = document['event'];
  return event is String &&
      const <String>{'start', 'progress', 'end'}.contains(event) &&
      document.containsKey('elapsedMs');
}

/// [document] in the status vocabulary: a `ProgressEvent` is rewritten into
/// it, a status document passes through untouched.
Map<String, Object?> normalizeStatusDocument(Map<String, Object?> document) =>
    isProgressEventDocument(document)
    ? _progressEventAsStatus(document)
    : document;

int? _intField(Object? value) => value is num ? value.toInt() : null;

String _endedVerdict(int? exitCode, String? outcome) {
  if (exitCode != null) {
    return exitCode == 0 ? 'done' : 'failed';
  }
  if (outcome == 'pass') {
    return 'done';
  }
  return outcome == null ? 'unknown' : 'failed';
}

/// A `ProgressEvent` in the field names `zci run` and `zci status --pid` use:
/// milliseconds become seconds, and the event's kind decides alive/verdict.
Map<String, Object?> _progressEventAsStatus(Map<String, Object?> event) {
  final kind = event['event'] as String;
  final ended = kind == 'end';
  final exitCode = _intField(event['exitCode']);
  final outcome = event['outcome'];
  final silence = _intField(event['silenceMs']);
  final status = <String, Object?>{
    'event': kind,
    if (event['operation'] is String) 'operation': event['operation'],
    if (event['phase'] is String) 'phase': event['phase'],
    'alive': !ended,
    // Without a CPU sample a hang can never be proven, so a live snapshot is
    // at worst quiet; a silent heartbeat is exactly that.
    'verdict': ended
        ? _endedVerdict(exitCode, outcome is String ? outcome : null)
        : (silence == null ? 'aliveProgressing' : 'aliveQuiet'),
  };
  const seconds = <String, String>{
    'elapsedMs': 'elapsedSeconds',
    'phaseElapsedMs': 'phaseElapsedSeconds',
    'silenceMs': 'lastOutputAgeSeconds',
    'etaMs': 'etaSeconds',
    'cpuMs': 'cpuSeconds',
  };
  seconds.forEach((from, to) {
    final milliseconds = _intField(event[from]);
    if (milliseconds != null) {
      status[to] = milliseconds ~/ 1000;
    }
  });
  final completed = _intField(event['completed']);
  final total = _intField(event['total']);
  if (completed != null) status['done'] = completed;
  if (total != null) status['total'] = total;
  if (exitCode != null) status['exitCode'] = exitCode;
  for (final field in <String>['unit', 'outcome', 'detail']) {
    if (event[field] != null) status[field] = event[field];
  }
  return status;
}

/// Renders seconds as `1h 2m 3s` / `4m 5s` / `6s`.
String renderSeconds(int seconds) {
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  if (hours > 0) {
    return '${hours}h ${minutes}m ${rest}s';
  }
  if (minutes > 0) {
    return '${minutes}m ${rest}s';
  }
  return '${rest}s';
}
