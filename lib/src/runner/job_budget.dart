/// The wall-clock budget of one job, derived from its `timeout-minutes`.
library;

/// Counts down a job's `timeout-minutes` so every step starts with what is
/// left of the job instead of only its own ceiling.
class JobBudget {
  JobBudget(
    this.timeoutMinutes, {
    required DateTime startedAt,
    DateTime Function()? now,
  }) : _startedAt = startedAt,
       _now = now ?? DateTime.now;

  /// The job's declared `timeout-minutes`.
  final int timeoutMinutes;

  final DateTime _startedAt;
  final DateTime Function() _now;

  /// Whole seconds left in the budget, rounded up so a fraction of a second
  /// still runs its step; 0 once the budget is spent.
  int get remainingSeconds {
    final left =
        Duration(minutes: timeoutMinutes) - _now().difference(_startedAt);
    if (left <= Duration.zero) return 0;
    return (left.inMilliseconds / Duration.millisecondsPerSecond).ceil();
  }

  /// The timeout one step gets: what is left of the job, bounded by the
  /// step's own ceiling when both are set.
  int? boundStepTimeout(int? stepTimeoutSeconds) {
    final remaining = remainingSeconds;
    if (stepTimeoutSeconds == null) return remaining;
    return remaining < stepTimeoutSeconds ? remaining : stepTimeoutSeconds;
  }

  /// The one line a report carries when the job ran out of time.
  String get exceededNote => 'job timeout-minutes $timeoutMinutes exceeded';
}
