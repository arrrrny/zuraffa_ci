/// The `zfa proof check` gate as the proof job runs it.
///
/// Runs `zfa proof check --json` for a package, or the consumer-app hygiene
/// `zfa proof check --app . --json` for an application, validates a committed
/// `.zfa/proof_allowlist.json` against its strict schema (every entry carries
/// `reason` + `issue` + `expires`), and decides the job on [ExitProtocol]: a
/// green run with a well-formed allowlist passes; any red exit code or an
/// unproven allowlist entry fails it. The tool version is pinned by the caller
/// activating `zuraffa_codegen <version>` before this runs; this class runs the
/// `zfa` that PATH resolves.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'allowlist.dart';
import 'exit_protocol.dart';

/// Runs one `zfa proof check` invocation and returns its verdict for the job.
class ProofCheck {
  /// Creates a check over [root]; [runner] overrides the `zfa` process (tests
  /// inject a fake; production runs the activated `zfa` from PATH).
  ProofCheck({required this.root, this.zfaExecutable = 'zfa', Runner? runner})
    : _runner = runner ?? _defaultRunner(zfaExecutable);

  /// The repository root the check runs in.
  final String root;

  /// The `zfa` executable to run (the version the caller activated).
  final String zfaExecutable;

  final Runner _runner;

  /// The production runner: the activated `zfa` from PATH, in [root], with
  /// UTF-8 stdio so the JSON report arrives as text.
  static Runner _defaultRunner(String zfaExecutable) =>
      (List<String> args, String cwd) => Process.run(
        zfaExecutable,
        args,
        workingDirectory: cwd,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );

  /// Runs the proof check and returns the verdict; never throws on a red run.
  Future<ProofResult> run({bool app = false, String appPath = '.'}) async {
    final args = <String>['proof', 'check', '--json'];
    if (app) args.addAll(['--app', appPath]);
    final ProcessResult result = await _runner(args, root);
    final allowlist = ProofAllowlist.read(root);
    return ProofResult(
      exitCode: result.exitCode,
      allowlistValid: allowlist.valid,
      allowlistError: allowlist.error,
      report: _asText(result.stdout),
      stderr: _asText(result.stderr),
    );
  }

  /// `ProcessResult.stdout` is untyped (its type depends on the encoding the
  /// runner used), so normalize String or bytes to the report text.
  static String _asText(Object? output) => switch (output) {
    String text => text,
    Uint8List bytes => utf8.decode(bytes),
    null => '',
    _ => output.toString(),
  };
}

/// A `zfa proof check` invocation: the arguments and the working directory.
typedef Runner = Future<ProcessResult> Function(
  List<String> args,
  String workingDirectory,
);

/// The outcome of one proof run and the job decision it implies.
class ProofResult {
  const ProofResult({
    required this.exitCode,
    required this.allowlistValid,
    this.allowlistError,
    this.report = '',
    this.stderr = '',
  });

  /// The `zfa proof check` process exit code.
  final int exitCode;

  /// Whether the committed allowlist (or its absence) is well-formed.
  final bool allowlistValid;

  /// Why the allowlist is invalid, when it is.
  final String? allowlistError;

  /// The raw `zfa` JSON report, for the job log.
  final String report;

  /// The captured stderr of the `zfa` process, preserved for the job log.
  final String stderr;

  /// Whether the proof job passes: green exit code and a well-formed allowlist.
  bool get passesJob => !ExitProtocol.failsJob(exitCode) && allowlistValid;

  /// A one-line verdict for the job log and the allowlist failures.
  String get summary {
    if (!allowlistValid) return 'allowlist invalid: $allowlistError';
    return 'zfa proof check exit ${ExitProtocol.name(exitCode)}';
  }
}
