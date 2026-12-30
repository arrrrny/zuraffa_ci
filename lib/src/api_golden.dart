/// The `zci api-golden` subcommand: grade a committed `api.txt` golden by the
/// API contract it records instead of the resolved graph it embeds.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'process.dart';
import 'workspace_command.dart' show ProcessStep;

/// A ` (<constraint>)` annotation is resolution data: the version a
/// dependency happened to resolve to, not a declaration. Any resolved form
/// (caret, range, exact, `any`, or a pub version map like `{git: ...}`) is
/// replaced; a Dart parameter list or record type is never a constraint and
/// is left alone.
final RegExp _resolvedConstraint = RegExp(
  r' \((?:\^?[0-9][^)]*|>=[^)]*|<=[^)]*|>[0-9][^)]*|<[0-9][^)]*|any|\{[^}]*:[^}]*\})\)',
);

/// The normalized form of an api golden: the contract without the resolved
/// graph.
///
/// `api_summary` opens the golden with the package's `environment:` and
/// `dependencies:` blocks and annotates cross-package types with the resolved
/// constraint (` (^3.9.1)`, or any other resolved form). A family version bump
/// rewrites only those lines, moving no declaration, so the header block is
/// dropped and rewritten before the compare, while every declaration line is
/// kept verbatim; the single blank separator between the header block and the
/// next top-level section is preserved.
String normalizeApiGolden(String golden) {
  final lines = <String>[];
  final raw = golden.split('\n');
  var inResolvedBlock = false;
  var sawDependencies = false;
  for (var i = 0; i < raw.length; i++) {
    final line = raw[i];
    final indented = line.startsWith(' ') || line.startsWith('\t');
    if (line.isEmpty) {
      if (!inResolvedBlock) {
        // Outside the resolved block a blank line is ordinary content.
        lines.add('');
        continue;
      }
      // Look past any run of blanks to the following non-blank line.
      var next = i + 1;
      while (next < raw.length && raw[next].isEmpty) {
        next++;
      }
      final following = next < raw.length ? raw[next] : null;
      if (following != null &&
          (following.startsWith(' ') || following.startsWith('\t'))) {
        // Interior blank inside the block: drop it with the block and stay
        // in it, so the indented lines after it are still dropped instead
        // of leaking into the contract.
        continue;
      }
      if (sawDependencies) {
        // The blank separator between the resolved block and the next
        // top-level section is preserved once.
        final closesBlock =
            following != null &&
            following != 'environment:' &&
            following != 'dependencies:';
        if (closesBlock) {
          lines.add('');
          inResolvedBlock = false;
          sawDependencies = false;
          i = next - 1; // the loop's increment lands on the section line
          continue;
        }
      }
      inResolvedBlock = false;
      sawDependencies = false;
      continue;
    }
    if (!indented) {
      inResolvedBlock = line == 'environment:' || line == 'dependencies:';
      sawDependencies = line == 'dependencies:';
      if (inResolvedBlock) continue;
    } else if (inResolvedBlock) {
      continue;
    }
    lines.add(line.replaceAll(_resolvedConstraint, ' (^<resolved>)'));
  }
  return lines.join('\n');
}

/// The isolated lines that differ between [golden] and [fresh], as `-`/`+`
/// lines.
///
/// Each line is paired by exact text, so a rename prints the old declaration
/// and the new one, and a pure reorder prints nothing (the caller reports it
/// separately).
List<String> apiGoldenDiff(String golden, String fresh) {
  final removed = _multisetDifference(golden, fresh);
  final added = _multisetDifference(fresh, golden);
  return <String>[
    for (final line in removed) '- $line',
    for (final line in added) '+ $line',
  ];
}

/// The lines of [from] whose multiplicity exceeds their multiplicity in
/// [against], in [from]'s order.
List<String> _multisetDifference(String from, String against) {
  final counts = <String, int>{};
  for (final line in _lines(against)) {
    counts[line] = (counts[line] ?? 0) + 1;
  }
  final difference = <String>[];
  for (final line in _lines(from)) {
    final count = counts[line] ?? 0;
    if (count == 0) {
      difference.add(line);
    } else {
      counts[line] = count - 1;
    }
  }
  return difference;
}

/// [text]'s lines, without the empty line a final newline leaves behind.
List<String> _lines(String text) {
  final lines = text.split('\n');
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines;
}

/// Runs `api-golden` and returns the process exit code.
///
/// Exit codes: 0 the golden matches, 1 the golden differs or `api_summary`
/// failed, 2 usage.
class ApiGoldenCommand {
  ApiGoldenCommand({
    required this.root,
    ProcessStep? runProcess,
    void Function(String line)? report,
  }) : runProcess = runProcess ?? processRun,
       _report = report ?? stdout.writeln;

  /// The directory a relative `--package-path` resolves against, and the
  /// directory the api_summary executable resolves from.
  ///
  /// It is the invocation directory, not the golden's package: a consumer may
  /// keep its `api_summary` dev dependency in a harness package (zuraffa_flutter
  /// runs it from `verification/` against `--package-path ..`) while the
  /// golden lives at the root.
  final String root;

  /// How a command is executed; tests substitute a recorder.
  final ProcessStep runProcess;

  final void Function(String line) _report;

  Future<int> run(List<String> arguments) async {
    if (arguments.isEmpty) {
      _report(_usage());
      return 2;
    }
    final subcommand = arguments.first;
    if (subcommand == '--help' || subcommand == '-h' || subcommand == 'help') {
      _report(_usage());
      return 0;
    }
    final rest = arguments.sublist(1);
    switch (subcommand) {
      case 'check':
        return _check(rest);
      case 'write':
        return _write(rest);
      default:
        _report('api-golden: unknown subcommand "$subcommand"\n\n${_usage()}');
        return 2;
    }
  }

  Future<int> _check(List<String> arguments) async {
    // The hand-written usage below is the one help surface: `parser.usage`
    // is never printed, so flag help strings here would be dead text.
    final parser = ArgParser()
      ..addOption('package-path', defaultsTo: '.')
      ..addFlag('normalize', defaultsTo: true)
      ..addFlag('strict', negatable: false)
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      _report('api-golden: ${error.message}\n\n${_usage()}');
      return 2;
    }
    if (args['help'] as bool) {
      _report(_usage());
      return 0;
    }
    if (args.rest.isNotEmpty) {
      _report('api-golden: unexpected argument(s): ${args.rest.join(' ')}');
      return 2;
    }
    if (args.wasParsed('normalize') && args.wasParsed('strict')) {
      _report('api-golden: --normalize and --strict are alternatives');
      return 2;
    }

    final package = _resolvePackage(args['package-path'] as String);
    if (!File(p.join(package, 'pubspec.yaml')).existsSync()) {
      _report('api-golden: no pubspec.yaml under $package');
      return 2;
    }
    final goldenFile = File(p.join(package, 'api.txt'));
    if (!goldenFile.existsSync()) {
      _report(
        'api-golden: no api.txt golden under $package — run '
        '`zci api-golden write` first',
      );
      return 2;
    }

    final workdir = Directory.systemTemp.createTempSync('zci_api_golden_');
    try {
      final freshPath = p.join(workdir.path, 'api.txt');
      final result = await runProcess('dart', <String>[
        'run',
        _apiSummaryExecutable(root),
        '--package-path',
        package,
        '--output',
        freshPath,
      ], root);
      if (result.exitCode != 0) {
        _report('api-golden: api_summary failed (exit ${result.exitCode})');
        _quote('${result.stdout}\n${result.stderr}');
        return 1;
      }
      final freshFile = File(freshPath);
      if (!freshFile.existsSync()) {
        _report('api-golden: api_summary wrote no summary to $freshPath');
        return 1;
      }

      final golden = goldenFile.readAsStringSync();
      final fresh = freshFile.readAsStringSync();
      final strict = args['strict'] as bool;
      final normalized = (args['normalize'] as bool) && !strict;
      final gradedGolden = normalized ? normalizeApiGolden(golden) : golden;
      final gradedFresh = normalized ? normalizeApiGolden(fresh) : fresh;
      if (gradedGolden == gradedFresh) {
        _report(
          'api-golden: OK ${goldenFile.path}${normalized ? '' : ' (strict)'}',
        );
        if (normalized && golden != fresh) {
          _report(
            'api-golden: only resolved-version lines differ; --strict pins '
            'them',
          );
        }
        return 0;
      }

      final diff = apiGoldenDiff(gradedGolden, gradedFresh);
      _report(
        'api-golden: FAIL ${goldenFile.path} '
        '(${normalized ? 'normalized contract' : 'strict'})',
      );
      if (diff.isEmpty) {
        _report('  the same declarations are in a different order');
      } else {
        for (final line in diff) {
          _report('  $line');
        }
      }
      _report('api-golden: regenerate with `zci api-golden write`');
      return 1;
    } finally {
      try {
        workdir.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing a verdict over.
      }
    }
  }

  Future<int> _write(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption('package-path', defaultsTo: '.')
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      _report('api-golden: ${error.message}\n\n${_usage()}');
      return 2;
    }
    if (args['help'] as bool) {
      _report(_usage());
      return 0;
    }
    if (args.rest.isNotEmpty) {
      _report('api-golden: unexpected argument(s): ${args.rest.join(' ')}');
      return 2;
    }

    final package = _resolvePackage(args['package-path'] as String);
    if (!File(p.join(package, 'pubspec.yaml')).existsSync()) {
      _report('api-golden: no pubspec.yaml under $package');
      return 2;
    }

    final result = await runProcess('dart', <String>[
      'run',
      _apiSummaryExecutable(root),
      '--package-path',
      package,
      '--write',
    ], root);
    if (result.exitCode != 0) {
      _report('api-golden: api_summary failed (exit ${result.exitCode})');
      _quote('${result.stdout}\n${result.stderr}');
      return 1;
    }
    _report('api-golden: wrote ${p.join(package, 'api.txt')}');
    return 0;
  }

  String _resolvePackage(String packagePath) =>
      p.normalize(p.absolute(p.join(root, packagePath)));

  /// The api_summary executable to run from [root]: the vendored
  /// `zuraffa_ci:api_summary` when [root]'s package config provides the
  /// `zuraffa_ci` package — the repo itself, or any consumer depending on it,
  /// matching `.github/workflows/ci.yml` — otherwise the standalone
  /// `api_summary` package a consumer may depend on instead, and that name
  /// when the root carries no package config at all (the historical
  /// behaviour, which fails loudly when neither exists).
  String _apiSummaryExecutable(String root) {
    final config = File(p.join(root, '.dart_tool', 'package_config.json'));
    if (config.existsSync()) {
      try {
        final decoded = jsonDecode(config.readAsStringSync());
        if (decoded is Map<String, Object?>) {
          final packages = decoded['packages'];
          if (packages is List) {
            final names = <String>{};
            for (final Object? entry in packages) {
              if (entry is Map && entry['name'] is String) {
                names.add(entry['name'] as String);
              }
            }
            if (names.contains('zuraffa_ci')) return 'zuraffa_ci:api_summary';
            if (names.contains('api_summary')) return 'api_summary';
          }
        }
      } on FormatException {
        // A malformed package_config.json must not crash the command: fall
        // through to the standalone api_summary name.
      }
    }
    return 'api_summary';
  }

  /// The failure output, indented under the report line; a silent process
  /// adds nothing.
  void _quote(String output) {
    final trimmed = output.trim();
    if (trimmed.isEmpty) return;
    for (final line in trimmed.split('\n')) {
      _report('  $line');
    }
  }

  String _usage() => '''
Usage: zci api-golden check [--package-path <path>] [--normalize|--strict]
       zci api-golden write [--package-path <path>]

Grades a committed api.txt golden by the API contract it records instead of
the resolved dependency graph it embeds. api_summary writes the golden from
the package's current public API; its environment: and dependencies: blocks
and every " (^<version>)" annotation are resolution data, which a family
version bump rewrites without moving a declaration.

  check      regenerate the golden into a temp file and compare it against the
             committed api.txt after normalization (the default): the
             environment/dependencies blocks are dropped and resolved
             constraints become one placeholder, so a version bump is
             invisible while a renamed, added, removed or retyped declaration
             still fails, with the isolated lines printed
  --strict   compare the raw golden, for a repo that wants the resolved graph
             pinned too
  --normalize
             the explicit spelling of the default compare; --no-normalize is
             the raw compare
  write      regenerate the committed api.txt in place (the fix command the
             gate names)

There is no --allow-non-public-types: api_summary accepts it only with
--check, and this command generates with --output, where no type-exposure
validation runs.

Exit codes: 0 the golden matches, 1 the golden differs or api_summary failed,
2 usage.''';
}
