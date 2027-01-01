/// The `zci zorphy` subcommand: regenerate a package's zorphy classes.
///
/// The fleet's publish prep regenerates the `*.zorphy.dart` classes of every
/// consumer repo whenever a zorphy version moves; the train script calls this
/// subcommand per repo. The command runs `dart run build_runner build` in the
/// package directory — build_runner is idempotent, so up-to-date outputs are
/// skipped — and fails closed when the build does not succeed: a regen that
/// did not run is never reported as done.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'process.dart' show processRun;
import 'workspace_command.dart' show ProcessStep;

/// The help text `zci zorphy` and `zci zorphy regen` print, pinned line for
/// line by `test/help_text_test.dart`.
const String zorphyHelp = r'''Usage: zci zorphy regen [--package-path <path>] [--no-delete-conflicting-outputs] [--dry-run]

Regenerates the package's *.zorphy.dart classes by running
`dart run build_runner build` in the package directory. The package must have
a pubspec.yaml and a build.yaml — the zorphy builder is configured in
build.yaml, and without it there is nothing to regenerate.

Exit codes: 0 success, dry-run or help; 1 a failing build_runner (the output
tail is quoted on stderr); 2 a usage error.

    --package-path <path>       The package directory (default: the current directory).
    --delete-conflicting-outputs
                                Overwrite stale generated outputs (default: on;
                                pass --no-delete-conflicting-outputs to disable).
    --dry-run                   Print the command without running it.
    --help                      Show this help.''';

/// `zci zorphy regen`: regenerate the package's `*.zorphy.dart` classes.
class ZorphyCommand {
  ZorphyCommand({
    required this.root,
    ProcessStep? runProcess,
    void Function(String)? emit,
    void Function(String)? emitError,
  }) : _runProcess = runProcess ?? processRun,
       emit = emit ?? stdout.writeln,
       emitError = emitError ?? stderr.writeln;

  /// The directory the command runs in unless `--package-path` selects
  /// another package.
  final String root;

  final ProcessStep _runProcess;

  /// How the verdict is reported; tests capture the lines.
  final void Function(String) emit;

  /// How usage errors and build failures are reported.
  final void Function(String) emitError;

  /// Runs the `zorphy` command line and returns the process exit code.
  Future<int> run(List<String> arguments) async {
    if (arguments.isEmpty) {
      emitError('zci zorphy: missing action (want `regen`)\n$zorphyHelp');
      return 2;
    }
    final action = arguments.first;
    if (action == '--help' || action == '-h') {
      emit(zorphyHelp);
      return 0;
    }
    if (action != 'regen') {
      emitError(
        'zci zorphy: unknown action `$action` (want `regen`)\n$zorphyHelp',
      );
      return 2;
    }
    final parser = ArgParser()
      ..addOption(
        'package-path',
        help: 'The package directory (default: the current directory).',
      )
      ..addFlag(
        'delete-conflicting-outputs',
        negatable: true,
        defaultsTo: true,
        help: 'Overwrite stale generated outputs (default: on).',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Print the command without running it.',
      )
      ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');
    final ArgResults args;
    try {
      args = parser.parse(arguments.sublist(1));
    } on FormatException catch (error) {
      emitError('zci zorphy regen: ${error.message}\n${parser.usage}');
      return 2;
    }
    if (args['help'] as bool) {
      emit(zorphyHelp);
      return 0;
    }
    final requested = args['package-path'] as String?;
    final packageDir = requested == null
        ? root
        : p.normalize(
            p.isAbsolute(requested) ? requested : p.join(root, requested),
          );
    if (!File(p.join(packageDir, 'pubspec.yaml')).existsSync()) {
      emitError('zci zorphy regen: no pubspec.yaml in $packageDir');
      return 2;
    }
    if (!File(p.join(packageDir, 'build.yaml')).existsSync()) {
      emitError(
        'zci zorphy regen: no build.yaml in $packageDir — the zorphy builder '
        'is configured there, so there is nothing to regenerate',
      );
      return 2;
    }
    final buildArgs = <String>['run', 'build_runner', 'build'];
    if (args['delete-conflicting-outputs'] as bool) {
      buildArgs.add('--delete-conflicting-outputs');
    }
    if (args['dry-run'] as bool) {
      emit('dart ${buildArgs.join(' ')}  (in $packageDir)');
      return 0;
    }
    final result = await _runProcess('dart', buildArgs, packageDir);
    if (result.exitCode == 0) {
      emit('zorphy classes regenerated in $packageDir');
      return 0;
    }
    emitError(
      'zci zorphy regen: build_runner failed in $packageDir '
      '(exit ${result.exitCode})',
    );
    final output = '${result.stdout}${result.stderr}'.trim();
    if (output.isNotEmpty) {
      final tail = output.split('\n');
      emitError(
        tail.length > 10 ? tail.sublist(tail.length - 10).join('\n') : output,
      );
    }
    return 1;
  }
}
