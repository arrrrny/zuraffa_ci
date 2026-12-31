// Copyright 2026, Zuraffa.
// License: BSD-3-Clause
// See LICENSE for the full text of the license

/// `12.4s` or `3m05s`.
///
/// A leaf helper on purpose: `progress.dart` needs it and `report.dart`
/// re-exports it, so a shared home here keeps the runner/progress/report
/// cluster import-cycle free (CI-03).
String formatSeconds(double seconds) {
  if (seconds < 59.95) return '${seconds.toStringAsFixed(1)}s';
  final total = seconds.round();
  final minutes = total ~/ 60;
  final remainder = total % 60;
  return '${minutes}m${remainder.toString().padLeft(2, '0')}s';
}
