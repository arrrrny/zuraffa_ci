/// The `zuraffa_ci` engine version.
///
/// A run's verdict only means what the engine that produced it means: 1.0.0 is
/// the revision that provides `$GITHUB_PATH` / `$GITHUB_ENV` to simulated steps
/// and ships the `zci` entrypoint at all, while 0.3.0 provides neither — so a
/// stale activation turns a caller's gates red for reasons that have nothing to
/// do with the caller (arrrrny/zuraffa_ci#54). Every run therefore NAMES the
/// engine it ran on, in the text table and in the `--json` payload, so a log
/// that fails a gate can be read for the engine version instead of re-derived.
///
/// Mirrored from `version:` in `pubspec.yaml`; `test/version_test.dart` pins the
/// two together, so a bump that forgets this constant fails here rather than
/// reporting the previous release in every header.
library;

/// The published `zuraffa_ci` release this engine is.
const String packageVersion = '1.0.0';

/// The name the version line and the JSON payload report.
const String packageName = 'zuraffa_ci';

/// `zuraffa_ci 1.0.0`, the shape every header and `zci version` print.
const String engineVersionLine = '$packageName $packageVersion';
