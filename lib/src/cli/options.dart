part of '../cli.dart';

ArgParser _buildParser() {
  final parser = ArgParser()
    ..addOption(
      'repo',
      abbr: 'r',
      defaultsTo: '.',
      help: 'Repository to gate (defaults to the cwd).',
    )
    ..addMultiOption(
      'workflow',
      help: 'Restrict to workflow files (repeatable, comma-separated).',
    )
    ..addMultiOption(
      'job',
      abbr: 'j',
      help: 'Restrict to job ids (repeatable, comma-separated).',
    )
    ..addOption(
      'base',
      defaultsTo: 'origin/master',
      help: 'Branch the PR targets (supplies github.base_ref).',
    )
    ..addOption(
      'head',
      defaultsTo: 'HEAD',
      help: 'Branch under test (supplies github.head_ref).',
    )
    ..addFlag(
      'diff-only',
      negatable: false,
      help:
          'Grade only the files the diff touches instead of the whole '
          'scope a PR run judges. Leaves github.base_ref empty, which is how '
          'each workflow picks the pushed-range scope. Combine with --before '
          'to name the commit the range starts at.',
    )
    ..addOption(
      'before',
      help:
          'Commit the simulated push started from, for '
          'github.event.before. Defaults to the merge base with --base, '
          'which is the range a local run judges.',
    )
    ..addOption(
      'merge-with',
      help: 'Merge this ref into the checkout first, in a throwaway worktree.',
    )
    ..addOption(
      'event',
      defaultsTo: 'pull_request',
      help: 'GitHub event to simulate: pull_request (default) or push.',
    )
    ..addFlag(
      'include-mutation',
      negatable: false,
      help: 'Also run the mutation sweeps (hours).',
    )
    ..addFlag(
      'mutation',
      negatable: false,
      help:
          'Run only the mutation chain: the scope census, the shards and '
          'the grader that consumes their reports.',
    )
    ..addFlag(
      'run-off-platform',
      negatable: false,
      help:
          'Run jobs whose `runs-on:` names another OS instead of '
          'reporting them INCONCLUSIVE-OFF-PLATFORM. Each such job runs '
          'natively here and every verdict carries the OS it was written '
          'for; a step needing that OS\'s tooling fails honestly.',
    )
    ..addFlag(
      'dry-run',
      negatable: false,
      help: 'Print the plan and its cost hints, run nothing.',
    )
    ..addFlag(
      'plan',
      negatable: false,
      help: 'Alias for --dry-run, as the earlier scripts had.',
    )
    ..addFlag(
      'keep-going',
      negatable: false,
      help: 'Keep running unrelated jobs after one fails.',
    )
    ..addFlag(
      'list',
      negatable: false,
      help: 'List the workflows and jobs found, run nothing.',
    )
    ..addFlag(
      'json',
      negatable: false,
      help: 'Print the machine-readable report.',
    )
    ..addFlag(
      'quiet',
      abbr: 'q',
      negatable: false,
      help: 'Print the report only, not each step.',
    )
    ..addOption(
      'progress',
      allowed: const <String>['auto', 'plain', 'json', 'none'],
      defaultsTo: 'auto',
      help: 'Progress rendering on the diagnostic stream.',
    )
    ..addOption(
      'progress-file',
      valueHelp: 'path',
      help: 'Also write the latest status snapshot to this path.',
    )
    ..addOption(
      'parallel',
      defaultsTo: '1',
      help:
          'How many jobs to run at once. Above 1, each job gets its own '
          'worktree so two jobs cannot write the same working files.',
    )
    ..addOption(
      'jobs',
      help: 'Alias of --parallel: how many jobs to run at once.',
    )
    ..addOption(
      'test-concurrency',
      help:
          'Cap the concurrency of a bare `dart test` / `flutter test` in '
          'every step (env LOCAL_CI_TEST_CONCURRENCY). --optimal defaults '
          'it to 2, the shared-host cap.',
    )
    ..addOption(
      'test-timeout',
      help:
          'Per-test timeout for a bare `dart test` / `flutter test` in every '
          'step (e.g. 90s; env LOCAL_CI_TEST_TIMEOUT). Under '
          '--run-off-platform it defaults to 90s: the 30s default is '
          'calibrated for one Linux runner.',
    )
    ..addFlag(
      'optimal',
      negatable: false,
      help:
          'Choose --parallel from this machine: one job per core, one core '
          'left free, and no more than the memory allows.',
    )
    ..addOption(
      'timeout',
      help:
          'Kill any step still running after this many seconds. A killed '
          'step fails the job, naming the timeout.',
    )
    ..addOption(
      'step-timeout',
      help:
          'The hard ceiling for one step (default 45m). Accepts seconds '
          'or a duration such as 45m; --timeout is its old spelling.',
    )
    ..addOption(
      'idle-timeout',
      help:
          'Kill a step that emits no output for this long (default 15m, '
          'env LOCAL_CI_STEP_IDLE_MINUTES). The run then exits 4, because a '
          'silent step is inconclusive, not red.',
    )
    ..addOption(
      'min-free-mb',
      help:
          'Abort with exit 4 before running jobs when the volume has less '
          'than this many MB free (default 256, env LOCAL_CI_MIN_FREE_MB; '
          '0 disables the guard).',
    )
    ..addFlag(
      'allow-clean',
      negatable: false,
      help:
          'Run `flutter clean` / `pub cache clean` lines instead of '
          'skipping them. Off by default: the cache is the host\'s.',
    )
    ..addFlag(
      'keep-worktree',
      negatable: false,
      help: 'Leave the throwaway merge and per-job worktrees on disk.',
    )
    ..addFlag(
      'version',
      abbr: 'v',
      negatable: false,
      help:
          'Print the engine version and exit. Every run names the engine it '
          'ran on, because a stale activation fails a caller\'s gates for '
          'reasons the caller cannot see (zuraffa_ci#54).',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');
  return parser;
}

/// The subcommands the same entrypoint serves as `zci` / `local_ci`.
const String _subcommandsHelp = '''
Subcommands (zci <command> --help for each):
  version [--satisfies <constraint>]
          print the engine version (also --version)
  workspace <format|analyze|test|all|pub-get|pub-upgrade|task> [--packages <glob>]
            [--test-concurrency <N>] [--parallel <N>]
  manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|app>
  publish-check --package <name[@version]> [--package …] [--registry <url>]
                  [--enforce-lockfile] [--wait-live] [--wait-seconds 180]
  janitor [--owner <login>] [--repos a,b] [--older-than 30] [--cap 1000]
          [--concurrency 4] [--rate-floor 500] [--dry-run] [--yes] [--json]
  coverage [--min 100] [--lcov <path>] [--sdk auto|dart|flutter]
           [--runner auto|dart|flutter]
           [--exempt-file <glob>] [--exempt-declaration <regex>]
           [--exempt-marker <text>] [--json]
  hooks <install|uninstall|status|run> [--force] [--profile <profile>]
  app-gate [--skip <step>]... [--coverage-min 100] [--matrix]
  init --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app>
       [--dir <path>] [--ref <sha|tag>] [--force] [--dry-run] [--mutation]
  api-golden check [--package-path <path>] [--normalize|--strict]
             write [--package-path <path>]
  sweep-progress <measure-dir> [--json]
          per-shard and aggregate progress of a parallel mutation sweep
  status --pid <pid> [--phase <name>] [--log <path>] [--done <n>] [--total <n>]
         [--exit-code <n>] [--json]
          alive / phase / elapsed / cpu / last-output age / eta, and a verdict
          that tells alive-quiet apart from suspected-hang
  run [--status <path>] [--log <path>] [--profile <name>] [--quiet] [--json]
      [--heartbeat-seconds <n>] [--max-seconds <n>] [--kill-after <n>] -- <cmd…>
          run any command and keep one status document current, so a reader can
          tell alive from hung without a log tail
  train [--version <v>] [--version-for <repo>=<v>]... [--only a,b]
        [--root <dir>]... [--registry <url>] [--log-dir <path>]
        [--skip] [--dry-run] [--resume] [--list]
          the fleet release train: discovery, tiers, versions, publish, tags
  release-audit [--root <path>] [--branch <name>] [--only <prefixes>]
                [--skip <prefixes>] [--no-fetch] [--json]''';
