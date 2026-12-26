/// The engine's own version, and the floor a caller can require of it.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:pub_semver/pub_semver.dart';

/// The engine's own version.
///
/// Kept in lockstep with `pubspec.yaml` by `test/version_test.dart`: a release
/// bumps both, and a drift is a red test instead of a silent lie.
const String engineVersion = '1.5.10';

/// The environment variable a caller sets to require a minimum engine.
///
/// It is how a workflow says which engine its behaviour depends on
/// (`$GITHUB_PATH`, `$GITHUB_ENV`, `bin/zci.dart`) instead of every adapter
/// re-implementing the comparison.
const String minimumVersionVariable = 'ZCI_MIN_VERSION';

final Version _engineVersion = Version.parse(engineVersion);

/// The line that heads a run and names the engine that produced it.
String get engineHeader => 'zci $engineVersion';

/// The refusal for a caller-required floor this engine does not meet, or null.
///
/// An unparsable floor is a configuration error, never a silent pass: a typo
/// must not disable the check it was meant to tighten.
String? engineFloorError(Map<String, String> environment) {
  final raw = environment[minimumVersionVariable]?.trim();
  if (raw == null || raw.isEmpty) return null;
  final Version required;
  try {
    required = Version.parse(raw);
  } on FormatException {
    return 'local_ci: $minimumVersionVariable is not a version: $raw';
  }
  if (_engineVersion >= required) return null;
  return 'local_ci: zci $engineVersion is older than the '
      '$minimumVersionVariable=$raw the workflow requires\n'
      'local_ci: run: dart pub global activate zuraffa_ci ^$raw';
}

/// `zci version [--satisfies <constraint>]`.
///
/// The engine is the single semver authority for the adapters' activation
/// contract: exit 0 satisfied, 1 not, 2 a usage error. An engine too old to
/// know this command fails it some other way, which the contract reads as
/// "cannot answer" rather than "satisfied".
int runVersionCommand(
  List<String> arguments, {
  void Function(String)? emit,
  void Function(String)? emitError,
}) {
  final out = emit ?? stdout.writeln;
  final err = emitError ?? stderr.writeln;
  final parser = ArgParser()
    ..addOption(
      'satisfies',
      help: 'Exit 0 when this engine satisfies the constraint, 1 when not.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');
  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    err('zci version: ${error.message}\n');
    err(parser.usage);
    return 2;
  }
  if (args['help'] as bool) {
    out('''
Usage: zci version [--satisfies <constraint>]

Prints the engine version -- just the number, for a script to read -- or with
--satisfies answers whether it satisfies a pub constraint such as ^1.0.0:
exit 0 satisfied, exit 1 not, exit 2 a bad constraint.

${parser.usage}''');
    return 0;
  }
  final constraint = args['satisfies'] as String?;
  if (constraint == null) {
    out(engineVersion);
    return 0;
  }
  final VersionConstraint parsed;
  try {
    parsed = VersionConstraint.parse(constraint);
  } on FormatException {
    err('zci version: not a version constraint: $constraint');
    return 2;
  }
  if (parsed.allows(_engineVersion)) return 0;
  err('zci $engineVersion does not satisfy $constraint');
  return 1;
}

/// The name the version line and the JSON payload report.
const String packageName = 'zuraffa_ci';

/// The published `zuraffa_ci` release this engine is.
///
/// An alias of [engineVersion]: the lockstep with `pubspec.yaml` is enforced
/// once, by `test/version_test.dart`.
const String packageVersion = engineVersion;

/// `zuraffa_ci <version>`, the shape the long-form version line prints.
const String engineVersionLine = '$packageName $packageVersion';
