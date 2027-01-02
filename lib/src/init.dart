/// The `zci init` subcommand: scaffold a repository's CI wiring in one command.
///
/// It writes the smallest set that makes a repository gated:
///
/// * `.github/workflows/ci.yml` - a 10-24 line caller of the fleet's reusable
///   workflow for the profile, pinned to a ref (`--ref`, else
///   `ZCI_WORKFLOW_REF`; a caller with no pin is refused, never defaulted to a
///   moving branch).
/// * `scripts/local_ci.sh` - the local gate adapter.
/// * `scripts/zci_engine.sh` - the activation contract a global-engine adapter
///   sources: it activates the pin when the activated engine does not satisfy
///   it, and fails with the remedy instead of running a stranger.
/// * `hooks/pre_commit.sh`, `hooks/pre_push.sh` and `scripts/install_hooks.sh`
///   - hooksman hook sources: staged format/analyze plus the manifest
///   contract, and the stacked-PR integrity guard before a push.
/// * with `--mutation`, the hosted mutation callers are written (pinned to
///   `--mutation-ref`, which is required: there is no moving-branch default)
///   and `zmutation_gate init --no-workflow` runs in the target, so the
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

  static final _pinPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._/-]*$');
  static const _movingRefs = {'master', 'main', 'HEAD', 'develop'};

  /// True when [value] cannot pin/branch a caller: pattern or moving ref.
  bool _pin(String flag, String value, {bool rejectMoving = true}) {
    if (!_pinPattern.hasMatch(value) ||
        (rejectMoving && _movingRefs.contains(value))) {
      emitError('init: $flag "$value" is not a fixed ref or branch');
      return true;
    }
    return false;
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
        help:
            'Also scaffold the hosted mutation callers and run '
            '`zmutation_gate init --no-workflow` in the target.',
      )
      ..addOption(
        'default-branch',
        defaultsTo: 'master',
        help:
            'The default branch the caller certifies on push '
            '(and the branch the push trigger names).',
      )
      ..addOption(
        'mutation-ref',
        help:
            'The zuraffa_mutation_gate ref its shared mutation workflows are '
            'called at. Required with --mutation; there is no moving-branch '
            'default.',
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
    final mutation = args['mutation'] as bool;
    final mutationRef = args['mutation-ref'] as String?;
    if (mutation && mutationRef == null) {
      emitError(
        'init: --mutation requires --mutation-ref <ref>: the shared mutation '
        'workflows are pinned to it, and there is no moving-branch default.',
      );
      return 2;
    }
    final defaultBranch = args['default-branch'] as String;
    if (_pin('--ref', ref)) return 2;
    if (mutationRef != null && _pin('--mutation-ref', mutationRef)) return 2;
    if (_pin('--default-branch', defaultBranch, rejectMoving: false)) return 2;
    final files = _files(
      profile,
      ref,
      mutation: mutation,
      defaultBranch: defaultBranch,
      mutationRef: mutationRef ?? '',
    );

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
      if (file.path.endsWith('.sh') && !Platform.isWindows) {
        Process.runSync('chmod', ['+x', path]);
      }
      emit('init: wrote $path');
    }

    if (mutation) {
      if (dryRun) {
        emit(
          'init: would run dart run zuraffa_mutation_gate:zmutation_gate '
          'init --no-workflow in $target',
        );
      } else {
        final result = await runProcess('dart', <String>[
          'run',
          'zuraffa_mutation_gate:zmutation_gate',
          'init',
          // zci writes the caller workflows itself, so the two scaffolds
          // cannot fight over the same file.
          '--no-workflow',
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

  List<_ScaffoldFile> _files(
    String profile,
    String ref, {
    required bool mutation,
    required String defaultBranch,
    required String mutationRef,
  }) => <_ScaffoldFile>[
    _ScaffoldFile(
      '.github/workflows/ci.yml',
      _callerWorkflow(profile: profile, ref: ref, defaultBranch: defaultBranch),
    ),
    if (mutation) ...<_ScaffoldFile>[
      _ScaffoldFile(
        '.github/workflows/mutation.yml',
        _mutationCaller(mutationRef),
      ),
      _ScaffoldFile(
        '.github/workflows/mutation-certification.yml',
        _certificationCaller(mutationRef, defaultBranch),
      ),
    ],
    const _ScaffoldFile('scripts/local_ci.sh', _localCiScript),
    const _ScaffoldFile('scripts/zci_engine.sh', _engineGuardScript),
    const _ScaffoldFile('scripts/install_hooks.sh', _installHooksScript),
    _ScaffoldFile('hooks/pre_commit.sh', _preCommitHook(profile)),
    const _ScaffoldFile('hooks/pre_push.sh', _prePushHook),
  ];

  /// The minimal caller: PRs and the default-branch push, one shared gate.
  ///
  /// The push run is the post-merge certification of the cumulative HEAD and
  /// the concurrency group is the latest-run rule: a newer merge cancels the
  /// superseded run. A release workflow is the opposite case and is never
  /// made cancelable (its group keeps `cancel-in-progress: false`).
  String _callerWorkflow({
    required String profile,
    required String ref,
    required String defaultBranch,
  }) {
    final target = _profileWorkflows[profile]!;
    final lines = <String>[
      '# Generated by `zci init --profile $profile`: one caller, one shared gate.',
      'name: CI',
      'on:',
      '  pull_request:',
      '  push:',
      '    branches: [$defaultBranch]',
      'permissions:',
      '  contents: read',
      'concurrency:',
      '  group: \${{ github.workflow }}-\${{ github.ref }}',
      '  cancel-in-progress: true',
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

  /// The hosted PR slice: changed-scope mutation only, never a full sweep.
  String _mutationCaller(String ref) =>
      '''
# Generated by `zci init --mutation`: the PR changed slice, hosted.
name: mutation
on: [pull_request]
permissions:
  contents: read
concurrency:
  group: mutation-\${{ github.repository }}-\${{ github.ref }}
  cancel-in-progress: true
jobs:
  mutation:
    uses: $_mutationGate/.github/workflows/reusable-mutation.yml@$ref
    with:
      mode: diff
      auto-scope: true
''';

  /// The post-merge + daily certification caller.
  ///
  /// The shared workflow owns the skip/run decision: it skips only on a
  /// successful, complete, full-scope aggregate grade for the exact current
  /// HEAD less than 24 hours old, and a canceled or changed-slice run is never
  /// evidence. This caller only maps the event to a mode and keeps the
  /// latest-run concurrency group.
  String _certificationCaller(String ref, String defaultBranch) =>
      '''
# Generated by `zci init --mutation`: post-merge and daily certification.
# Full-scope mutation is hosted-only; the decision reads the exact HEAD.
name: mutation certification
on:
  push:
    branches: [$defaultBranch]
  schedule:
    - cron: '17 4 * * *'
  workflow_dispatch:
permissions:
  contents: read
  statuses: write
concurrency:
  group: mutation-certification-\${{ github.repository }}-\${{ github.ref }}
  cancel-in-progress: true
jobs:
  certify:
    uses: $_mutationGate/.github/workflows/reusable-certification.yml@$ref
    with:
      mode: \${{ github.event_name == 'push' && 'post-merge' || 'daily' }}
''';

  /// The mutation gate repository that publishes the shared workflows.
  static const String _mutationGate = 'arrrrny/zuraffa_mutation_gate';

  String _preCommitHook(String profile) {
    final zorphy = profile == 'federated-plugin'
        ? r" | { grep -zvE '\.zorphy\.dart$' || true; }"
        : '';
    return '''#!/usr/bin/env bash
# hooksman pre-commit source: format + analyze the staged Dart files, then the
# manifest contract for the $profile profile.
# Install with scripts/install_hooks.sh; bypass with HOOKSMAN=0 or SKIP=1.
set -euo pipefail

git diff --cached -z --name-only --diff-filter=ACMR -- '*.dart'$zorphy | xargs -0 -r dart format --output=none --set-exit-if-changed
git diff --cached -z --name-only --diff-filter=ACMR -- '*.dart'$zorphy | xargs -0 -r ${profile == 'ecosystem-flutter' ? 'flutter analyze' : 'dart analyze'} --fatal-infos
dart run zuraffa_ci:zci manifest-check --profile $profile
''';
  }

  String _usage(ArgParser parser) =>
      '''
Usage: zci init --profile <${profiles.join('|')}> [--dir <path>] [--ref <sha|tag>]
                [--default-branch <name>] [--force] [--dry-run] [--mutation]
                [--mutation-ref <ref>]

Scaffolds the smallest gated repository, per profile:

  .github/workflows/ci.yml   a caller of the fleet's reusable workflow, pinned
                             to --ref (or ZCI_WORKFLOW_REF; there is no
                             moving-branch default), triggered by pull_request
                             and the --default-branch push, with one ref-scoped
                             latest-run concurrency group:
                               kernel, ecosystem-dart -> reusable-dart.yml
                               ecosystem-flutter     -> reusable-flutter.yml
                               federated-plugin      -> reusable-federated-plugin.yml
                               app                   -> reusable-zuraffa-app.yml
  scripts/local_ci.sh        the local gate adapter
  scripts/zci_engine.sh      the activation contract a global-engine adapter
                             sources (ZURAFFA_CI_VERSION pin, default ^1.0.0)
  scripts/install_hooks.sh   registers the hooks (hooksman, or .git/hooks)
  hooks/pre_commit.sh        staged format + analyze + manifest-check
  hooks/pre_push.sh          stacked-PR integrity, then the local gate

--mutation also scaffolds the hosted mutation callers and runs
`zmutation_gate init --no-workflow` in the target:

  .github/workflows/mutation.yml               the PR changed slice
  .github/workflows/mutation-certification.yml post-merge + daily, via the
                                              shared certification workflow
                                              (exact-HEAD 24h evidence)

Full-scope mutation is hosted-only; the local mutation sweep stays changed-scope.
An existing file is refused unless --force; --dry-run prints the plan and writes
nothing.

${parser.usage}''';
}

const String _engineGuardScript = r'''#!/usr/bin/env sh
# zci_engine.sh - resolve a zuraffa_ci engine that satisfies the pin.
#
# Source it from an adapter instead of hand-rolling the check:
#
#   . "$(dirname "$0")/zci_engine.sh"
#   zci_engine_guard || exit 1
#   exec dart pub global run zuraffa_ci:zci "$@"
#
# The pin is ZURAFFA_CI_VERSION, a pub version constraint (default ^1.0.0).
# `zci_engine_guard` activates the pin whenever the activated engine does not
# satisfy it -- not only when nothing is installed -- and fails with the remedy
# instead of running a stranger.
#
# Satisfaction is decided by the engine itself (`zci version --satisfies`), so
# the contract and the engine can never disagree about semver. An engine older
# than that command cannot answer; the guard then falls back to comparing the
# activated version against the pin's lower bound, which is exactly the
# stale-engine failure this contract exists to catch. The fallback is a floor,
# not a full constraint: a probe-less engine above the floor is kept.
#
# Every helper is prefixed `zci_engine_` and every temporary `_zci_`, so a
# source cannot collide with the adapter's own names. POSIX sh only.

# The pin to satisfy.
zci_engine_pin() {
  printf '%s' "${ZURAFFA_CI_VERSION:-^1.0.0}"
}

# The globally activated zuraffa_ci version, empty when none is.
zci_engine_activated() {
  dart pub global list 2>/dev/null | awk '$1 == "zuraffa_ci" { print $2; exit }'
}

# The lower bound of a constraint: ^1.2.3 / >=1.2.3 / ~>1.2.3 / 1.2.3 -> 1.2.3.
# Fails when the pin has no lower bound to read (an upper bound, or a typo):
# awk would coerce that text to 0.0.0, which every engine satisfies.
zci_engine_floor() {
  _zci_floor="$(printf '%s' "$1" |
    sed -e 's/^[[:space:]]*//' -e 's/^[~^]//' -e 's/^>=//' -e 's/^>//' \
      -e 's/^=[[:space:]]*//' -e 's/[[:space:]].*$//')"
  case "$_zci_floor" in
    [0-9]*) printf '%s' "$_zci_floor" ;;
    *) return 1 ;;
  esac
}

# version_ge A B: A is at least B on the release core; a pre-release sorts
# below its release (1.0.0-dev.4 < 1.0.0), as pub does.
zci_engine_version_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    pre_a = (index(a, "-") > 0); pre_b = (index(b, "-") > 0)
    sub(/[-+].*$/, "", a); sub(/[-+].*$/, "", b)
    split(a, A, "."); split(b, B, ".")
    for (i = 1; i <= 3; i++) {
      x = (i in A) ? A[i] + 0 : 0
      y = (i in B) ? B[i] + 0 : 0
      if (x > y) exit 0
      if (x < y) exit 1
    }
    if (pre_a && !pre_b) exit 1
    exit 0
  }'
}

# satisfies <pin>: 0 when the activated engine satisfies it, else 1.
zci_engine_satisfies() {
  _zci_pin="$1"
  _zci_code=0
  dart pub global run zuraffa_ci:zci version --satisfies "$_zci_pin" \
    >/dev/null 2>&1 || _zci_code=$?
  case "$_zci_code" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  # The engine predates the question: judge by the pin's floor.
  _zci_activated="$(zci_engine_activated)"
  [ -n "$_zci_activated" ] || return 1
  _zci_floor="$(zci_engine_floor "$_zci_pin")" || return 1
  zci_engine_version_ge "$_zci_activated" "$_zci_floor"
}

# The precompiled snapshot the activated engine ships -- the artifact a bare
# `zci` executes -- or empty when the engine has none. First match; POSIX glob.
zci_engine_snapshot() {
  _zci_dir="${PUB_CACHE:-$HOME/.pub-cache}/global_packages/zuraffa_ci/bin"
  for _zci_snap in "$_zci_dir/local_ci.dart-"*.snapshot; do
    [ -f "$_zci_snap" ] && { printf '%s\n' "$_zci_snap"; return 0; }
  done
  return 1
}

# 0 when the precompiled snapshot loads under the active SDK (or there is none,
# so nothing is stale); 1 when a snapshot exists but the active SDK cannot load
# it. That is the misfire: the VM refuses the kernel ("Can't load Kernel
# binary: Invalid SDK hash") and a bare `zci` dies before any code runs, with
# no fallback (the pub wrapper only recovers on exit 253).
zci_engine_snapshot_ok() {
  _zci_snap="$(zci_engine_snapshot)" || return 0
  [ -n "$_zci_snap" ] || return 0
  dart "$_zci_snap" version >/dev/null 2>&1
}

# guard: ensure a satisfying AND runnable engine, activating the pin when
# needed. A stale precompiled snapshot is unrunnable even when the version
# satisfies the pin, so it is rebuilt (re-activation) rather than kept.
zci_engine_guard() {
  _zci_pin="$(zci_engine_pin)"
  if ! zci_engine_snapshot_ok; then
    printf 'zci: precompiled snapshot is stale for the active SDK; re-activating\n' >&2
    if ! dart pub global activate zuraffa_ci "$_zci_pin" >&2; then
      printf 'zci: re-activation failed; run: dart pub global activate zuraffa_ci %s\n' "$_zci_pin" >&2
      return 1
    fi
    if zci_engine_snapshot_ok && zci_engine_satisfies "$_zci_pin"; then
      return 0
    fi
    printf 'zci: engine still not runnable after re-activation\n' >&2
    return 1
  fi
  if zci_engine_satisfies "$_zci_pin"; then
    return 0
  fi
  _zci_activated="$(zci_engine_activated)"
  printf 'zci: activated engine %s does not satisfy %s; activating\n' \
    "${_zci_activated:-none}" "$_zci_pin" >&2
  if ! dart pub global activate zuraffa_ci "$_zci_pin" >&2; then
    printf 'zci: activation failed; run: dart pub global activate zuraffa_ci %s\n' \
      "$_zci_pin" >&2
    return 1
  fi
  if zci_engine_satisfies "$_zci_pin"; then
    return 0
  fi
  printf 'zci: the activated engine still does not satisfy %s\n' "$_zci_pin" >&2
  printf 'zci: run: dart pub global activate zuraffa_ci %s\n' "$_zci_pin" >&2
  return 1
}
''';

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
exec sh scripts/local_ci.sh
''';
