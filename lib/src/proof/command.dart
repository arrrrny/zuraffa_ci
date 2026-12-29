/// The `zci proof-check` subcommand: runs the `zfa proof check` gate and
/// exits through [ExitProtocol], so the proof job fails on any non-zero exit
/// and an unproven allowlist entry fails too.
library;

import 'dart:io';

import 'package:args/args.dart';

import 'proof_check.dart';

/// Runs the proof gate for the current repository.
class ProofCheckCommand {
  ProofCheckCommand({required this.root, void Function(String)? emit})
    : emit = emit ?? stderr.writeln;

  /// The repository root the gate runs in.
  final String root;

  final void Function(String) emit;

  /// Parses `--app <path>` and runs the gate; exits 0 on pass, 1 on fail.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'app',
        help:
            'Audit the consumer application at <path> instead of the package '
            'chain.',
      )
      ..addFlag('help', abbr: 'h', negatable: false);
    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      stderr.writeln('proof-check: ${error.message}\n\n${parser.usage}');
      return 2;
    }
    if (args['help'] as bool) {
      stdout.writeln(_usage(parser));
      return 0;
    }
    if (args.rest.isNotEmpty) {
      stderr.writeln(
        'proof-check: unexpected argument(s): ${args.rest.join(' ')}\n'
        '${parser.usage}',
      );
      return 2;
    }
    final appPath = args['app'] as String?;
    final check = ProofCheck(root: root);
    final ProofResult result;
    try {
      result = await check.run(app: appPath != null, appPath: appPath ?? '.');
    } on ProcessException catch (error) {
      stderr.writeln(
        'proof-check: could not run ${check.zfaExecutable}: '
        '${error.message} (activate zuraffa_codegen)',
      );
      return 2;
    }

    // The zfa JSON report goes to stdout verbatim (pure JSON for `jq`
    // consumers); the verdict summary and any captured zfa stderr go to
    // stderr so the stdout stream stays pure JSON.
    if (result.report.trim().isNotEmpty) stdout.write(result.report);
    emit(result.summary);

    if (!result.passesJob) {
      if (result.stderr.isNotEmpty) stderr.writeln(result.stderr);
      stderr.writeln('proof-check: FAIL — ${result.summary}');
      return 1;
    }
    return 0;
  }

  String _usage(ArgParser parser) => '''
Usage: zci proof-check [--app <path>]

Runs `zfa proof check --json` (the package chain) or, with --app, `zfa proof
check --app <path> --json` (consumer-app hygiene), validates a committed
.zfa/proof_allowlist.json (every entry needs reason+issue+expires), and exits
through the zfa ExitProtocol: 0 pass, 1 fail, and 2 on a usage error. The tool version is pinned by
the caller (zuraffa_codegen 8.0.0-dev.66 in the reusable workflows).

${parser.usage}''';
}
