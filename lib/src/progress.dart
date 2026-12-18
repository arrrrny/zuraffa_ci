/// Progress reporting for long-running operations.
library;

import 'dart:convert';
import 'dart:io';

import 'report.dart' show formatSeconds;

/// How progress is rendered.
enum ProgressMode { auto, plain, json, none }

/// Where an event sits in an operation's lifecycle.
enum ProgressKind { start, progress, end }

/// One observation of an operation at a moment in time.
class ProgressEvent {
  ProgressEvent({
    required this.kind,
    required this.operation,
    required this.phase,
    required this.elapsed,
    this.completed,
    this.total,
    this.unit,
    this.eta,
    this.phaseElapsed,
    this.silence,
    this.detail,
    this.outcome,
    this.exitCode,
  });

  final ProgressKind kind;
  final String operation;
  final String phase;
  final int? completed;
  final int? total;
  final String? unit;
  final Duration elapsed;
  final Duration? eta;

  /// How long the current phase has run: [completed] counts this phase's
  /// units, so a rate must divide by this, never by [elapsed].
  final Duration? phaseElapsed;

  /// How long the operation has been silent, on a heartbeat event.
  final Duration? silence;
  final String? detail;
  final String? outcome;
  final int? exitCode;

  Map<String, Object?> toJson() => <String, Object?>{
    'event': kind.name,
    'operation': operation,
    'phase': phase,
    if (completed != null) 'completed': completed,
    if (total != null) 'total': total,
    if (unit != null) 'unit': unit,
    'elapsedMs': elapsed.inMilliseconds,
    if (eta != null) 'etaMs': eta!.inMilliseconds,
    if (phaseElapsed != null) 'phaseElapsedMs': phaseElapsed!.inMilliseconds,
    if (silence != null) 'silenceMs': silence!.inMilliseconds,
    if (detail != null) 'detail': detail,
    if (outcome != null) 'outcome': outcome,
    if (exitCode != null) 'exitCode': exitCode,
  };

  String toJsonLine() => jsonEncode(toJson());
}

/// The ETA as a human fragment: a duration, or the explicit unknown.
String etaLabel(Duration? eta) => eta == null
    ? 'ETA unknown'
    : 'ETA ${formatSeconds(eta.inMilliseconds / 1000)}';

/// The durations of previous runs, keyed by operation, kept on disk.
///
/// Best effort by design: a missing, unreadable or corrupt file reads as "no
/// history", and a failed write never fails the operation it was timing.
class ProgressHistory {
  ProgressHistory(this.path);

  final String path;

  Map<String, Object?> _read() {
    try {
      final file = File(path);
      if (!file.existsSync()) return <String, Object?>{};
      final decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } catch (_) {
      return <String, Object?>{};
    }
  }

  /// The recorded duration of [operation], or null when absent or unreadable.
  Duration? durationFor(String operation) {
    final entry = _read()[operation];
    if (entry is! Map) return null;
    final milliseconds = entry['durationMs'];
    return milliseconds is int ? Duration(milliseconds: milliseconds) : null;
  }

  /// Records [duration] for [operation], replacing any earlier entry.
  void record(String operation, Duration duration) {
    try {
      final entries = _read();
      entries[operation] = <String, Object?>{
        'durationMs': duration.inMilliseconds,
        'recordedAt': DateTime.now().toUtc().toIso8601String(),
      };
      final file = File(path)..parent.createSync(recursive: true);
      // Replace atomically, like the snapshot sink: a concurrent reader sees
      // the old document or the new one, never a partial write.
      final tmp = File('${file.path}.$pid.tmp');
      tmp.writeAsStringSync(jsonEncode(entries));
      tmp.renameSync(file.path);
    } catch (_) {
      // A history that cannot be written is not worth failing a verdict over.
    }
  }
}

/// Keeps [path] holding the latest event as one complete JSON document.
class SnapshotSink {
  SnapshotSink(this.path);

  final String path;

  void add(ProgressEvent event) {
    // A pid-unique temp name: two concurrent runs sharing one --progress-file
    // must not clobber each other's temp file before the rename.
    final tmp = File('$path.$pid.tmp');
    tmp.writeAsStringSync(event.toJsonLine());
    tmp.renameSync(path);
  }
}

/// One plain-text line for [event], the human progress rendering.
String renderPlain(ProgressEvent event) {
  final head = '[${event.operation}]';
  switch (event.kind) {
    case ProgressKind.start:
      return '$head ${event.phase}: started';
    case ProgressKind.end:
      final outcome = event.outcome ?? (event.exitCode == 0 ? 'pass' : 'fail');
      final exit = event.exitCode == null ? '' : ' (exit ${event.exitCode})';
      final detail = event.detail == null ? '' : ' - ${event.detail}';
      final took = formatSeconds(event.elapsed.inMilliseconds / 1000);
      return '$head summary: $outcome$exit after $took$detail';
    case ProgressKind.progress:
      if (event.silence != null) {
        final detail = event.detail == null ? '' : ' - ${event.detail}';
        return '$head heartbeat: still running, no output for '
            '${formatSeconds(event.silence!.inMilliseconds / 1000)} '
            '(elapsed ${formatSeconds(event.elapsed.inMilliseconds / 1000)})'
            '$detail';
      }
      final unit = event.unit ?? 'unit';
      final completed = event.completed;
      final total = event.total;
      final seconds = event.elapsed.inMilliseconds / 1000;
      final rateWindow =
          (event.phaseElapsed ?? event.elapsed).inMilliseconds / 1000;
      final rest = <String>[
        '${formatSeconds(seconds)} elapsed',
        if (completed != null && rateWindow > 0)
          '${(completed / rateWindow).toStringAsFixed(1)} $unit/s',
        etaLabel(event.eta),
      ];
      final lead = completed == null
          ? ''
          : total == null
          ? '$completed $unit'
          : '$completed/$total $unit';
      final detail = event.detail == null ? '' : ' - ${event.detail}';
      return '$head ${event.phase}: '
          '${lead.isEmpty ? rest.join(', ') : '$lead - ${rest.join(', ')}'}$detail';
  }
}

/// Emits [ProgressEvent]s for one long-running operation.
class ProgressReporter {
  ProgressReporter({
    required this.operation,
    required Duration Function() clock,
    required void Function(ProgressEvent) emit,
    this.minInterval = const Duration(seconds: 5),
    this.heartbeatInterval = const Duration(seconds: 30),
    this.displayThreshold = Duration.zero,
    this.previousRun,
  }) : _clock = clock,
       _emit = emit;

  final String operation;
  final Duration Function() _clock;
  final void Function(ProgressEvent) _emit;

  /// The least time between two progress lines.
  final Duration minInterval;

  /// How long the operation may say nothing before a heartbeat proves it runs.
  final Duration heartbeatInterval;

  /// Runs shorter than this print only their summary.
  final Duration displayThreshold;

  /// How long the same operation took last time, when it is known: the ETA
  /// fallback for phases without a denominator.
  final Duration? previousRun;

  String _phase = 'prepare';
  String? _unit;
  int _completed = 0;
  int? _total;
  Duration _lastEmit = Duration.zero;
  Duration _phaseStart = Duration.zero;
  final List<String> _phaseLog = <String>[];

  void phase(String name, {String? unit, int? total, String? detail}) {
    final now = _clock();
    _closePhase(now);
    _phase = name;
    _unit = unit;
    _total = total;
    _completed = 0;
    _lastEmit = now;
    _deliver(
      ProgressEvent(
        kind: ProgressKind.progress,
        operation: operation,
        phase: name,
        completed: total == null ? null : 0,
        total: total,
        unit: unit,
        elapsed: now,
        phaseElapsed: Duration.zero,
        detail: detail,
      ),
    );
  }

  void update(int completed, {int? total, String? detail, bool force = false}) {
    _completed = completed;
    if (total != null) _total = total;
    final now = _clock();
    // A step transition is worth a line of its own even inside the window:
    // the throttle exists for counter noise, not for state changes.
    if (!force && now - _lastEmit < minInterval) return;
    _lastEmit = now;
    _deliver(
      ProgressEvent(
        kind: ProgressKind.progress,
        operation: operation,
        phase: _phase,
        completed: _completed,
        total: _total,
        unit: _unit,
        elapsed: now,
        eta: _eta(now),
        phaseElapsed: now - _phaseStart,
        detail: detail,
      ),
    );
  }

  void _safeEmit(ProgressEvent event) {
    try {
      _emit(event);
    } catch (_) {
      // Progress is best-effort: a closed pipe or a full disk is not a verdict.
    }
  }

  /// Proves the operation is alive when it has said nothing for a while.
  ///
  /// [silence] overrides how long it has been quiet: a step's own last-output
  /// stamp is finer than this reporter's last-emitted event. [detail] carries
  /// the evidence (CPU advancing or flat) the plain rendering prints.
  void tick({String? detail, Duration? silence}) {
    final now = _clock();
    final quiet = silence ?? now - _lastEmit;
    if (quiet < heartbeatInterval) return;
    _lastEmit = now;
    _deliver(
      ProgressEvent(
        kind: ProgressKind.progress,
        operation: operation,
        phase: _phase,
        completed: _completed,
        total: _total,
        unit: _unit,
        elapsed: now,
        phaseElapsed: now - _phaseStart,
        silence: quiet,
        detail: detail,
      ),
    );
  }

  /// Delivers [event] unless the run is still too young to be worth narrating.
  void _deliver(ProgressEvent event) {
    if (_shown) {
      _safeEmit(event);
      return;
    }
    final brief = event.elapsed < displayThreshold;
    if (event.kind != ProgressKind.end && brief) {
      _held.add(event);
      return;
    }
    _shown = true;
    if (!brief) {
      for (final held in _held) {
        _safeEmit(held);
      }
    }
    _held.clear();
    _safeEmit(event);
  }

  final List<ProgressEvent> _held = <ProgressEvent>[];
  bool _shown = false;

  /// Closes the operation: emits the terminal event and answers [exitCode].
  int end({required int exitCode, String? outcome}) {
    final now = _clock();
    _closePhase(now);
    _deliver(
      ProgressEvent(
        kind: ProgressKind.end,
        operation: operation,
        phase: _phase,
        elapsed: now,
        detail: _phaseLog.join(', '),
        outcome: outcome ?? (exitCode == 0 ? 'pass' : 'fail'),
        exitCode: exitCode,
      ),
    );
    return exitCode;
  }

  void _closePhase(Duration now) {
    _phaseLog.add(
      '$_phase ${formatSeconds((now - _phaseStart).inMilliseconds / 1000)}',
    );
    _phaseStart = now;
  }

  /// Time left from the measured rate against the best known denominator.
  ///
  /// [completed] counts only the current phase's units, so the rate divides
  /// the phase's elapsed time: a long prepare phase must not inflate it.
  Duration? _eta(Duration now) {
    final total = _total;
    final completed = _completed;
    if (total != null && completed > 0) {
      final phaseElapsed = now - _phaseStart;
      final perUnit = phaseElapsed.inMicroseconds / completed;
      final remaining = total - completed;
      if (remaining <= 0) return Duration.zero;
      return Duration(microseconds: (remaining * perUnit).round());
    }
    final previous = previousRun;
    if (previous != null) {
      final left = previous - now;
      return left.isNegative ? Duration.zero : left;
    }
    return null;
  }

  void start() {
    final now = _clock();
    _phaseStart = now;
    _deliver(
      ProgressEvent(
        kind: ProgressKind.start,
        operation: operation,
        phase: 'prepare',
        elapsed: now,
      ),
    );
  }
}
