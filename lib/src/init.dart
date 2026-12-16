/// The `zci init` subcommand: scaffold a repository's CI wiring in one command.
///
/// It writes the smallest set that makes a repository gated:
///
/// * `.github/workflows/ci.yml` - a 10-15 line caller of the fleet's reusable
///   workflow for the profile, pinned to a ref (`--ref`, else
///   `ZCI_WORKFLOW_REF`; a caller with no pin is refused, never defaulted to a
///   moving branch).
/// * `scripts/local_ci.sh` - the local gate adapter.
/// * `hooks/pre_commit.sh`, `hooks/pre_push.sh` and `scripts/install_hooks.sh`
///   - hooksman hook sources: staged format/analyze plus the manifest
///   contract, and the stacked-PR integrity guard before a push.
/// * with `--mutation`, `zmutation_gate init` is run in the target so the
///   mutation scope starts from the tool's own discovery.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'manifest_check.dart';
import 'process.dart';
import 'workspace_command.dart' show ProcessStep;

/// One file [ZciInit] writes.
class _ScaffoldFile {
  const _ScaffoldFile(this.path, this.content);

  /// Path relative to the scaffold target.
  final String path;

  /// The exact bytes written.
  final String content;
}

/// Scaffolds a repository's CI caller, local gate and hooks.
class ZciInit {
  ZciInit({
    required this.root,
    ProcessStep? runProcess,
    void Function(String)? emit,
    void Function(String)? emitError,
    String Function()? resolveRef,
    Map<String, String>? environment,
  }) : runProcess = runProcess ?? processRun,
       emit = emit ?? stdout.writeln,
       emitError = emitError ?? stderr.writeln,
       environment = environment ?? Platform.environment {
    this.resolveRef = resolveRef ?? _refFromEnvironment;
  }

  /// The directory `--dir` is resolved against.
  final String root;

  /// How the optional `zmutation_gate init` is executed; tests record it.
  final ProcessStep runProcess;

  /// Emits one line of output.
  final void Function(String) emit;

  /// Emits one line of error output.
  final void Function(String) emitError;

  /// Where `ZCI_WORKFLOW_REF` is read from; tests substitute a map.
  final Map<String, String> environment;

  /// The ref the caller pins when `--ref` is absent.
  late final String Function() resolveRef;

  /// The manifest profiles a scaffold can target.
  static const List<String> profiles = ManifestCheck.profiles;

  /// The reusable workflow and manifest profile each scaffold profile maps to.
  static const Map<String, ({String file, String? manifestProfile})>
  _profileWorkflows = <String, ({String file, String? manifestProfile})>{
    'kernel': (file: 'reusable-dart.yml', manifestProfile: 'kernel'),
    'ecosystem-dart': (
      file: 'reusable-dart.yml',
      manifestProfile: 'ecosystem-dart',
    ),
    'ecosystem-flutter': (
      file: 'reusable-flutter.yml',
      manifestProfile: 'ecosystem-flutter',
    ),
    'federated-plugin': (
      file: 'reusable-federated-plugin.yml',
      manifestProfile: null,
    ),
    'app': (file: 'reusable-zuraffa-app.yml', manifestProfile: null),
  };

  String _refFromEnvironment() {
    final ref = environment['ZCI_WORKFLOW_REF'];
    if (ref == null || ref.isEmpty) {
      throw const FormatException(
        'no ref to pin the caller to: pass --ref <sha|tag> or set '
        'ZCI_WORKFLOW_REF',
      );
    }
    return ref;
  }

  /// Parses and runs `init --profile <profile> [options]`.
  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'profile',
        allowed: profiles,
        help: 'The stack to scaffold for.',
      )
      ..addOption(
        'dir',
        defaultsTo: '.',
        help: 'Where to write (absolute, or relative to the cwd).',
      )
      ..addOption(
        'ref',
        help:
            'The zuraffa_ci ref the caller pins. Default: ZCI_WORKFLOW_REF; '
            'there is no moving-branch default.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Overwrite files that already exist.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Print what would be written and run nothing.',
      )
      ..addFlag(
        'mutation',
        negatable: false,
        help: 'Also run `zmutation_gate init` in the target.',
      )
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      emitError('init: ${error.message}\n\n${_usage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }
    final profile = args['profile'] as String?;
    if (profile == null) {
      emitError(
        'init: --profile is required (one of ${profiles.join(', ')})\n\n'
        '${_usage(parser)}',
      );
      return 2;
    }

    final String ref;
    try {
      ref = (args['ref'] as String?) ?? resolveRef();
    } on FormatException catch (error) {
      emitError('init: ${error.message}');
      return 2;
    }

    final dir = args['dir'] as String;
    final target = p.normalize(p.isAbsolute(dir) ? dir : p.join(root, dir));
    final force = args['force'] as bool;
    final dryRun = args['dry-run'] as bool;
    final files = _files(profile, ref);

    final existing = <String>[
      for (final file in files)
        if (File(p.join(target, file.path)).existsSync()) file.path,
    ];
    if (existing.isNotEmpty && !force) {
      emitError(
        'init: ${existing.join(', ')} already exists; pass --force to '
        'overwrite',
      );
      return 2;
    }

    for (final file in files) {
      final path = p.join(target, file.path);
      if (dryRun) {
        emit('init: would write $path');
        continue;
      }
      File(path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(file.content);
      emit('init: wrote $path');
    }

    if (args['mutation'] as bool) {
      if (dryRun) {
        emit(
          'init: would run dart run zuraffa_mutation_gate:zmutation_gate '
          'init in $target',
        );
      } else {
        final result = await runProcess('dart', <String>[
          'run',
          'zuraffa_mutation_gate:zmutation_gate',
          'init',
        ], target);
        if (result.exitCode != 0) {
          emitError(
            'init: zmutation_gate init failed (exit ${result.exitCode})',
          );
          return 1;
        }
      }
    }

    emit('init: $profile scaffold ${dryRun ? 'planned' : 'ready'} in $target');
    return 0;
  }

  List<_ScaffoldFile> _files(String profile, String ref) => <_ScaffoldFile>[
    _ScaffoldFile(
      '.github/workflows/ci.yml',
      _callerWorkflow(profile: profile, ref: ref),
    ),
    const _ScaffoldFile('scripts/local_ci.sh', _localCiScript),
    const _ScaffoldFile('scripts/install_hooks.sh', _installHooksScript),
    _ScaffoldFile('hooks/pre_commit.sh', _preCommitHook(profile)),
    const _ScaffoldFile('hooks/pre_push.sh', _prePushHook),
  ];

  /// The minimal caller: one job, one pinned reusable workflow.
  String _callerWorkflow({required String profile, required String ref}) {
    final target = _profileWorkflows[profile]!;
    final lines = <String>[
      '# Generated by `zci init --profile $profile`: one caller, one shared gate.',
      'name: CI',
      'on:',
      '  pull_request:',
      'permissions:',
      '  contents: read',
      'jobs:',
      '  ci:',
      '    uses: arrrrny/zuraffa_ci/.github/workflows/${target.file}@$ref',
      '    with:',
      '      test-concurrency: 2',
    ];
    final manifestProfile = target.manifestProfile;
    if (manifestProfile != null) {
      lines.add('      manifest-profile: $manifestProfile');
    }
    lines.add('');
    return lines.join('\n');
  }

  String _preCommitHook(String profile) =>
      '''#!/usr/bin/env bash
# hooksman pre-commit source: format + analyze the staged Dart files, then the
# manifest contract for the $profile profile.
# Install with scripts/install_hooks.sh; bypass with HOOKSMAN=0 or SKIP=1.
set -euo pipefail

staged="\$(git diff --cached --name-only --diff-filter=ACM -- '*.dart')"
if [ -n "\$staged" ]; then
  printf '%s\\n' "\$staged" | xargs dart format --output=none --set-exit-if-changed
  printf '%s\\n' "\$staged" | xargs dart analyze --fatal-infos
fi
dart run zuraffa_ci:zci manifest-check --profile $profile
''';

  String _usage(ArgParser parser) =>
      '''
Usage: zci init --profile <${profiles.join('|')}> [--dir <path>] [--ref <sha|tag>]
                [--force] [--dry-run] [--mutation]

Scaffolds the smallest gated repository, per profile:

  .github/workflows/ci.yml   a 10-15 line caller of the fleet's reusable
                             workflow, pinned to --ref (or ZCI_WORKFLOW_REF;
                             there is no moving-branch default):
                               kernel, ecosystem-dart -> reusable-dart.yml
                               ecosystem-flutter     -> reusable-flutter.yml
                               federated-plugin      -> reusable-federated-plugin.yml
                               app                   -> reusable-zuraffa-app.yml
  scripts/local_ci.sh        the local gate adapter
  scripts/install_hooks.sh   registers the hooks (hooksman, or .git/hooks)
  hooks/pre_commit.sh        staged format + analyze + manifest-check
  hooks/pre_push.sh          stacked-PR integrity, then the local gate

--mutation also runs `zmutation_gate init` in the target. An existing file is
refused unless --force; --dry-run prints the plan and writes nothing.

${parser.usage}''';
}

const String _localCiScript = r'''#!/usr/bin/env sh
# The local gate: zci reproduces this repository's pull_request workflows.
set -eu
exec dart run zuraffa_ci:local_ci "$@"
''';

const String _installHooksScript = r'''#!/usr/bin/env bash
# Register the hooks/ sources. hooksman owns them when it is installed;
# otherwise they are copied into the hooks directory git actually reads.
set -euo pipefail
cd "$(dirname "$0")/.."
chmod +x hooks/*.sh
if command -v hooksman >/dev/null 2>&1; then
  hooksman register
  exit 0
fi
hooks_dir="$(git rev-parse --git-path hooks)"
mkdir -p "$hooks_dir"
cp hooks/pre_commit.sh "$hooks_dir/pre-commit"
cp hooks/pre_push.sh "$hooks_dir/pre-push"
chmod +x "$hooks_dir/pre-commit" "$hooks_dir/pre-push"
echo "hooks installed into $hooks_dir"
echo "activate hooksman once with: dart pub global activate hooksman"
''';

const String _prePushHook = r'''#!/usr/bin/env bash
# hooksman pre-push source: stacked-PR integrity, then the local gate.
# A force-push that drops commits already on the upstream branch orphans every
# PR merged into the old tip - GitHub still reports MERGED - so it is refused.
set -euo pipefail

upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
if [ -n "$upstream" ] && ! git merge-base --is-ancestor "$upstream" HEAD; then
  echo "pre-push: HEAD does not contain $upstream - a force-push would drop" >&2
  echo "  already-pushed work (stacked-PR integrity). Rebase the whole stack," >&2
  echo "  or push with --force-with-lease after checking every merged PR." >&2
  exit 1
fi
exec sh scripts/local_ci.sh "$@"
''';
