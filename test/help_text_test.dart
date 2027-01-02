import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart' show depsHelp, zorphyHelp;

import 'package:test/test.dart';

import 'help_texts.dart';

/// The help text every entrypoint prints, pinned line for line.
///
/// `--help` writes to the real stdout, which an in-process test cannot
/// capture, so each assertion runs the CLI for real. The pin is exact: a
/// mutant that changes any character of the text (or drops the write) fails.
Future<String> help(List<String> arguments) async {
  final result = await Process.run(Platform.resolvedExecutable, <String>[
    'run',
    'bin/local_ci.dart',
    ...arguments,
    '--help',
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return result.stdout as String;
}

void main() {
  test('the flat command --help is pinned', () async {
    expect(await help(<String>[]), '$_flatHelp\n');
  });

  test('workspace --help is pinned', () async {
    expect(await help(<String>['workspace']), '$_workspaceHelp\n');
  });

  test('manifest-check --help is pinned', () async {
    expect(await help(<String>['manifest-check']), '$_manifestCheckHelp\n');
  });

  test('publish-check --help is pinned', () async {
    expect(await help(<String>['publish-check']), '$_publishCheckHelp\n');
  });

  test('janitor --help is pinned', () async {
    expect(await help(<String>['janitor']), '$janitorHelp\n');
  });

  test('coverage --help is pinned', () async {
    expect(await help(<String>['coverage']), '$coverageHelp\n');
  });

  test('app-gate --help is pinned', () async {
    expect(await help(<String>['app-gate']), '$appGateHelp\n');
  });

  test('init --help is pinned', () async {
    expect(await help(<String>['init']), '$initHelp\n');
  });

  test('api-golden --help is pinned', () async {
    expect(await help(<String>['api-golden']), '$apiGoldenHelp\n');
  });

  test('version --help is pinned', () async {
    expect(await help(<String>['version']), '$versionHelp\n');
  });

  test('hooks --help is pinned', () async {
    expect(await help(<String>['hooks']), '$hooksHelp\n');
  });

  test('file-length-check --help is pinned', () async {
    expect(await help(<String>['file-length-check']), '$fileLengthCheckHelp\n');
  });

  test('proof-check --help is pinned', () async {
    expect(await help(<String>['proof-check']), '$proofCheckHelp\n');
  });

  test('status --help is pinned', () async {
    expect(await help(<String>['status']), '$statusHelp\n');
  });

  test('run --help is pinned', () async {
    expect(await help(<String>['run']), '$runHelp\n');
  });

  test('train --help is pinned', () async {
    expect(await help(<String>['train']), '$trainHelp\n');
  });

  test('deps --help is pinned', () async {
    expect(await help(<String>['deps']), '$depsHelp\n');
  });

  test('zorphy --help is pinned', () async {
    expect(await help(<String>['zorphy']), '$zorphyHelp\n');
  });

  test('release-audit --help is pinned', () async {
    expect(await help(<String>['release-audit']), '$releaseAuditHelp\n');
  });

  // sweep-progress takes a positional <measure-dir> and has no separate help
  // text: `--help` prints its usage line and exits 0 (#310). The pin locks
  // that behavior exactly rather than inventing a help text the command does
  // not have.
  test('sweep-progress --help is pinned', () async {
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'bin/local_ci.dart',
      'sweep-progress',
      '--help',
    ]);
    expect(result.exitCode, 0);
    expect(result.stdout, '$sweepProgressUsage\n');
  });
}

const String _flatHelp =
    r'''-r, --repo                    Repository to gate (defaults to the cwd).
                              (defaults to ".")
    --workflow                Restrict to workflow files (repeatable, comma-separated).
-j, --job                     Restrict to job ids (repeatable, comma-separated).
    --base                    Branch the PR targets (supplies github.base_ref).
                              (defaults to "origin/master")
    --head                    Branch under test (supplies github.head_ref).
                              (defaults to "HEAD")
    --diff-only               Grade only the files the diff touches instead of the whole scope a PR run judges. Leaves github.base_ref empty, which is how each workflow picks the pushed-range scope. Combine with --before to name the commit the range starts at.
    --before                  Commit the simulated push started from, for github.event.before. Defaults to the merge base with --base, which is the range a local run judges.
    --merge-with              Merge this ref into the checkout first, in a throwaway worktree.
    --event                   GitHub event to simulate: pull_request (default) or push.
                              (defaults to "pull_request")
    --include-mutation        Also run the mutation sweeps (hours).
    --mutation                Run only the mutation chain: the scope census, the shards and the grader that consumes their reports.
    --allow-local-full        Run a full-scope mutation sweep locally. Hosted CI is the certification path and automation never enables this; a changed slice needs no flag.
    --run-off-platform        Run jobs whose `runs-on:` names another OS instead of reporting them INCONCLUSIVE-OFF-PLATFORM; automatic when no job targets this OS. Each such job runs natively here and every verdict carries the OS it was written for; a step needing that OS's tooling fails honestly.
    --dry-run                 Print the plan and its cost hints, run nothing.
    --plan                    Alias for --dry-run, as the earlier scripts had.
    --keep-going              Keep running unrelated jobs after one fails.
    --list                    List the workflows and jobs found, run nothing.
    --json                    Print the machine-readable report.
-q, --quiet                   Print the report only, not each step.
    --progress                Progress rendering on the diagnostic stream.
                              [auto (default), plain, json, none]
    --progress-file=<path>    Also write the latest status snapshot to this path.
    --parallel                How many jobs to run at once. Above 1, each job gets its own worktree so two jobs cannot write the same working files.
                              (defaults to "1")
    --jobs                    Alias of --parallel: how many jobs to run at once.
    --test-concurrency        Cap the concurrency of a bare `dart test` / `flutter test` in every step (env LOCAL_CI_TEST_CONCURRENCY). --optimal defaults it to 2, the shared-host cap.
    --test-timeout            Per-test timeout for a bare `dart test` / `flutter test` in every step (e.g. 90s; env LOCAL_CI_TEST_TIMEOUT). Under --run-off-platform it defaults to 90s: the 30s default is calibrated for one Linux runner.
    --optimal                 Choose --parallel from this machine: one job per core, one core left free, and no more than the memory allows.
    --timeout                 Kill any step still running after this many seconds. A killed step fails the job, naming the timeout.
    --step-timeout            The hard ceiling for one step (default 45m). Accepts seconds or a duration such as 45m; --timeout is its old spelling.
    --idle-timeout            Kill a step that emits no output for this long (default 15m, env LOCAL_CI_STEP_IDLE_MINUTES). The run then exits 4, because a silent step is inconclusive, not red.
    --min-free-mb             Abort with exit 4 before running jobs when the volume has less than this many MB free (default 256, env LOCAL_CI_MIN_FREE_MB; 0 disables the guard).
    --allow-clean             Run `flutter clean` / `pub cache clean` lines instead of skipping them. Off by default: the cache is the host's.
    --keep-worktree           Leave the throwaway merge and per-job worktrees on disk.
-v, --version                 Print the engine version and exit. Every run names the engine it ran on, because a stale activation fails a caller's gates for reasons the caller cannot see (zuraffa_ci#54).
-h, --help                    Show this help.

Subcommands (zci <command> --help for each):
  version          Print the engine version (also --version).
  workspace        Run format, analyze, test, pub-get or pub-upgrade in every
                   workspace package, or run a scripts.yaml task.
  manifest-check   Check every pubspec and lib source against a profile.
  publish-check    Verify packages with a publish dry-run, then optionally wait
                   until their versions are live.
  janitor          Cancel stale and delete old GitHub Actions runs.
  coverage         Run the suite with coverage and enforce the lib/ floor.
  hooks            Install, uninstall, inspect or run the git hooks.
  app-gate         Run the strict v8 app gate chain.
  init             Scaffold a gated repository for a profile.
  api-golden       Check or write a package's api.txt golden.
  sweep-progress   Per-shard and aggregate progress of a mutation sweep.
  status           Alive / phase / elapsed / cpu / last-output age / eta, and a
                   verdict that tells alive-quiet from suspected-hang.
  run              Run a command and keep a status document current, so a reader
                   can tell alive from hung without a log tail.
  train            The fleet release train: discovery, versions, publish, tags.
  release-audit    Audit that every published version lives on its branch.
  deps             Hold every zuraffa_* caret against the registry's latest
                   (check), or move the stale ones there (latest).
  zorphy           Regenerate a package's *.zorphy.dart classes (regen).''';

const String _workspaceHelp = r'''Usage: zci workspace <operation> [options]
       zci workspace <scripts.yaml task> [-- <forwarded args>]

Discovers the workspace's packages - the root pubspec's workspace: entries,
the federated packages/*, *_platform_interface, *_android, *_ios, *_macos,
*_windows, *_linux and *_web directories, and every package below example/,
verification/ and apps/ - orders them by internal dependencies, and runs one
operation in each:

  format      dart format --output=none --set-exit-if-changed .
  analyze     flutter analyze --fatal-infos when the package declares Flutter,
              else dart analyze --fatal-infos
  test        flutter test --concurrency=<N> when the package declares
              Flutter, else dart test -j <N>
  all         format, then analyze, then test, per package
  pub-get     dart pub get (flutter pub get for a Flutter package)
  pub-upgrade dart pub upgrade (flutter pub upgrade for a Flutter package)

Any other operation is a task path in the root scripts.yaml, delegated to
sip_cli: `zci workspace pub:get -- --enforce-lockfile` runs
`sip run pub get --enforce-lockfile` (arguments after `--` are forwarded).

    --packages                Only packages whose name or path matches this glob.
    --test-concurrency        Concurrent test files/suites (default 2, the fleet cap).
                              (defaults to "2")
-j, --parallel                How many independent packages run at once (default 1).
                              (defaults to "1")
    --progress                Progress rendering on the diagnostic stream.
                              [auto (default), plain, json, none]
    --progress-file=<path>    Also write the latest status snapshot to this path.
-h, --help                    ''';

const String _manifestCheckHelp = r'''Usage: zci manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app>

Scans every pubspec.yaml and lib/ source under the current directory with pure
YAML + text matching (no package:analyzer).

  kernel             lockstep, zorphy/.g.dart, v7 symbols, proof.v2 skew,
                     zorphy_annotation >=3.8.0, no dependency_overrides
  ecosystem-dart     kernel + banned production dependencies
  ecosystem-flutter  kernel + banned production dependencies
  federated-plugin   ecosystem-dart + endorsements, family lockstep, a
                     zuraffa_core-only platform interface, api.txt goldens
                     and the ZfaPlatformConformanceSuite
  app                lockstep, v7 symbols, proof.v2 skew, legacy v7
                     dependencies and private zuraffa*/src imports

Every profile except app rejects a zorphy_annotation constraint that permits
versions below 3.8.0 (a stale emergency pin) and any committed non-empty
dependency_overrides: block. app is exempt from both.

A pubspec_overrides.yaml that git does not track (untracked or git-ignored) is
a machine-local resolution aid and is skipped; a committed or staged one is
held to every rule above.

Registry law (every profile) - one package, one registry:
  dual-host-drift              a package that exists on pub.zuzu.dev must
                               declare publish_to: https://pub.zuzu.dev, and
                               a pub.dev-only package (zorphy*, zuraffa*)
                               must never target pub.zuzu.dev
  zuzu-override-of-pubdev-package
                               no dependency_overrides entry, and no
                               hosted: https://pub.zuzu.dev dependency, may
                               target a pub.dev-only package
  reverse-registry-leakage     a pub.dev package must not depend on a
                               package hosted on pub.zuzu.dev

The dual-host ruling exempts dart_web_scraper, dws_contract, dws_testing,
zuraffa_browser_core, zuraffa_browser_agent, dart_curl and dart_curl_flutter from the publish side:
they may declare publish_to: https://pub.zuzu.dev, but must still consume
zorphy*/zuraffa* from pub.dev.

--registry <file> supplies the offline pub.zuzu.dev catalogue (a YAML list of
package names, or a map with that list under pub_zuzu_dev: or packages:).
--live probes https://pub.zuzu.dev/api/packages/<name> for every scanned
package name instead.

    --profile     Rule set to apply.
                  [kernel, ecosystem-dart, ecosystem-flutter, federated-plugin, app]
    --registry    Offline pub.zuzu.dev package-name snapshot (YAML list).
    --live        Probe pub.zuzu.dev for every scanned package name.
-h, --help        ''';

const String _publishCheckHelp = r'''Usage: zci publish-check --package <name[@version]> [--package …] [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release).
Several --package entries are verified in workspace topological order, so a
dependency is checked before what depends on it. Then optionally polls
--registry until each version is live and resolvable.

    --package=<name[@version]>    Package to verify (repeatable; an entry without @version uses --version). Packages are verified in workspace topological order.
    --version                     Version for entries without @version.
    --registry                    Registry --wait-live polls (https://pub.zuzu.dev included).
                                  (defaults to "https://pub.dev")
    --enforce-lockfile            Run `pub get --enforce-lockfile` in the clean worktree before the dry run.
    --wait-live                   Poll the registry until the version is live and resolvable.
    --wait-seconds                How long --wait-live keeps polling (default 180).
                                  (defaults to "180")
    --check-consumer=<package>    Materialize a throwaway consumer depending on this published package with a local dependency_overrides for the candidate, then run `dart pub get` and `dart analyze --fatal-infos`.
    --progress                    Progress rendering on the diagnostic stream.
                                  [auto (default), plain, json, none]
    --progress-file=<path>        Also write the latest status snapshot to this path.
-h, --help                        ''';
