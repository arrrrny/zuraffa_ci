/// The exit-code protocol of the `zfa proof check` gate, as the fleet's proof
/// job pins it.
///
/// `zfa proof check` (zuraffa_codegen) reports its verdict on stdout as JSON
/// and exits with the ratified protocol code. The proof job in the reusable
/// workflows fails on every code but [ExitProtocol.pass]; the mapping is pinned
/// by `test/proof_test.dart`, including the negative control: a red input fails
/// the job, a green input passes.
library;

/// The ratified `zfa` exit-code protocol as the proof job consumes it.
///
/// | code | name     | meaning                                              |
/// |------|----------|------------------------------------------------------|
/// | `0`  | pass     | the proof chain is intact — the job succeeds          |
/// | `1`  | fail     | an honest red verdict (drift, audit failure) — fails  |
/// | `3`  | skew     | contract/manifest/traceability drift — the job fails  |
/// | `4`  | conflict | state conflict (concurrent ownership, stale evidence) |
abstract final class ExitProtocol {
  /// `0` — pass: the proof chain is intact, the job succeeds.
  static const int pass = 0;

  /// `1` — fail: an honest red verdict; the job fails.
  static const int fail = 1;

  /// `3` — skew: contract/manifest/traceability drift; the job fails.
  static const int skew = 3;

  /// `4` — conflict: state conflict (concurrent ownership, stale evidence);
  /// the job fails.
  static const int conflict = 4;

  /// The protocol name per code, for the job's log line.
  static const Map<int, String> names = <int, String>{
    pass: 'pass',
    fail: 'fail',
    skew: 'skew',
    conflict: 'conflict',
  };

  /// The name of [code], or `unknown` outside the pinned set.
  static String name(int code) => names[code] ?? 'unknown';

  /// Whether the proof job fails on [exitCode]: every code but [pass] fails
  /// it, so a skew or conflict fails the job like a red verdict.
  static bool failsJob(int exitCode) => exitCode != pass;
}
