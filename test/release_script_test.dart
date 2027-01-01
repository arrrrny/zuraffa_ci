import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Runs `scripts/release.sh` for real and returns its process result.
///
/// The script is the publish contract the fleet PUBLISH task invokes verbatim,
/// so the assertions read what it actually printed, not an in-process copy.
Future<ProcessResult> release(
  List<String> arguments, {
  Map<String, String>? environment,
}) => Process.run(
  'bash',
  <String>['scripts/release.sh', ...arguments],
  workingDirectory: Directory.current.path,
  environment: environment,
);

/// The version `pubspec.yaml` declares.
String pubspecVersion() {
  final pubspec = File('pubspec.yaml').readAsStringSync();
  return RegExp(
    r'^version:\s*(\S+)\s*$',
    multiLine: true,
  ).firstMatch(pubspec)!.group(1)!;
}

/// A throwaway package root carrying this package's real version sources, so
/// the script resolves the same CURRENT_VERSION the checkout declares.
Directory packageRoot() {
  final root = Directory.systemTemp.createTempSync('zuraffa_ci_release_');
  File('pubspec.yaml').copySync(p.join(root.path, 'pubspec.yaml'));
  Directory(p.join(root.path, 'lib', 'src')).createSync(recursive: true);
  File(p.join('lib', 'src', 'version.dart'))
      .copySync(p.join(root.path, 'lib', 'src', 'version.dart'));
  return root;
}

void git(Directory repo, List<String> arguments) {
  final result = Process.runSync('git', <String>[
    '-C',
    repo.path,
    ...arguments,
  ]);
  if (result.exitCode != 0) {
    throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
  }
}

/// Commits everything in [repo] so the release preflight sees a clean tree.
void commitAll(Directory repo) {
  git(repo, <String>['init', '-q']);
  git(repo, <String>['config', 'user.email', 'agent@example.com']);
  git(repo, <String>['config', 'user.name', 'agent']);
  git(repo, <String>['add', '-A']);
  git(repo, <String>['commit', '-qm', 'base']);
}

/// Writes an executable stub [name] into [dir] running [body].
File stubExecutable(Directory dir, String name, String body) {
  dir.createSync(recursive: true);
  final file = File(p.join(dir.path, name));
  file.writeAsStringSync('#!/usr/bin/env bash\n$body\n');
  Process.runSync('chmod', <String>['+x', file.path]);
  return file;
}

/// A `dart` stub on PATH that records every invocation into [log] instead of
/// resolving packages, running tests or publishing.
Directory stubDart(Directory root, File log) {
  final bin = Directory(p.join(root.path, 'bin'));
  stubExecutable(
    bin,
    'dart',
    'printf \'%s\\n\' "\$*" >> "${log.path}"\nexit 0',
  );
  return bin;
}

/// The gate adapter the script calls relative to `--root`.
void stubLocalCi(Directory root) {
  Directory(p.join(root.path, 'scripts')).createSync();
  File(p.join(root.path, 'scripts', 'local_ci.sh'))
      .writeAsStringSync('#!/usr/bin/env bash\nexit 0\n');
}

/// The host environment with [bin] first on PATH.
Map<String, String> pathWith(Directory bin) => <String, String>{
  'PATH': '${bin.path}:${Platform.environment['PATH']}',
};

/// Quotes [value] for a single `sh -c` command string.
String shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

/// True when util-linux `script(1)` can allocate a pseudo-TTY.
bool ptyAvailable() {
  if (!Platform.isLinux) return false;
  try {
    final result = Process.runSync('script', <String>['--version']);
    return result.exitCode == 0 && '${result.stdout}'.contains('util-linux');
  } on ProcessException {
    return false;
  }
}

/// Runs [command] with a real pseudo-TTY on stdin/stdout/stderr, the way a
/// TTY-allocating automation harness (Vibe `process.start`, `script(1)`) does,
/// so `[ -t 0 ]` inside the script is true.
Future<ProcessResult> underPty(
  List<String> command, {
  Map<String, String>? environment,
}) => Process.run(
  'script',
  <String>['-qec', command.map(shellQuote).join(' '), '/dev/null'],
  workingDirectory: Directory.current.path,
  environment: environment,
);

/// Runs `scripts/release.sh` with stdin redirected from `/dev/null`: an
/// explicitly non-TTY stdin, so the decision never depends on the ambient
/// terminal (a developer's TTY or CI's pipe).
Future<ProcessResult> releaseNonTty(
  List<String> arguments, {
  Map<String, String>? environment,
}) => Process.run(
  'bash',
  <String>[
    '-c',
    'exec bash ${shellQuote('scripts/release.sh')} '
        '${arguments.map(shellQuote).join(' ')} < /dev/null',
  ],
  workingDirectory: Directory.current.path,
  environment: environment,
);

/// [Platform.environment] with [bin] first on PATH and [overrides] applied.
Map<String, String> envWith(Directory bin, Map<String, String> overrides) =>
    <String, String>{
      ...Platform.environment,
      'PATH': '${bin.path}:${Platform.environment['PATH']}',
      ...overrides,
    };

/// A throwaway package root that passes the production preflight and stubs
/// every external side effect: a recording `dart` (argv log), a green stub
/// `scripts/local_ci.sh`, and a stub `curl` that already lists the version
/// (one-poll registry wait). The real `git` in [root] does the tag and the
/// tag push, so preflight and post-publish run against real repositories.
({Directory root, Directory tools, File log}) productionHarness() {
  final root = Directory.systemTemp.createTempSync('zuraffa_ci_release_');
  File('pubspec.yaml').copySync(p.join(root.path, 'pubspec.yaml'));
  Directory(p.join(root.path, 'lib', 'src')).createSync(recursive: true);
  File(p.join('lib', 'src', 'version.dart'))
      .copySync(p.join(root.path, 'lib', 'src', 'version.dart'));
  // The gate stub must be in place before the commit, or the production
  // preflight sees the uncommitted scripts/ as a dirty tree.
  stubLocalCi(root);
  commitAll(root);
  final origin = Directory.systemTemp.createTempSync('zuraffa_ci_origin_');
  addTearDown(() {
    root.deleteSync(recursive: true);
    origin.deleteSync(recursive: true);
  });
  git(root, <String>['init', '--bare', '-q', origin.path]);
  git(root, <String>['remote', 'add', 'origin', origin.path]);

  final tools = Directory.systemTemp.createTempSync('zuraffa_ci_tools_');
  addTearDown(() => tools.deleteSync(recursive: true));
  final log = File(p.join(tools.path, 'dart.log'));
  stubExecutable(
    tools,
    'dart',
    'printf \'%s\\n\' "\$*" >> "${log.path}"\nexit 0',
  );
  stubExecutable(tools, 'curl', 'printf \'{"version":"${pubspecVersion()}"}\'');
  return (root: root, tools: tools, log: log);
}

void main() {
  final version = pubspecVersion();

  group('scripts/release.sh', () {
    test('--help prints the usage and exits 0', () async {
      final result = await release(<String>['--help']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('usage: release.sh'));
      expect(result.stdout, contains('development | staging | production'));
    });

    test('a missing environment is a usage error (exit 2)', () async {
      final result = await release(<String>[]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('missing <environment>'));
    });

    test('an unknown environment is a usage error (exit 2)', () async {
      final result = await release(<String>['staging-ish']);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('unknown environment'));
    });

    test('staging --dry-run prints the plan and changes nothing', () async {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = File('lib/src/version.dart').readAsStringSync();
      final result = await release(<String>['staging', '--dry-run']);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final out = '${result.stdout}';
      expect(out, contains('dart pub get --enforce-lockfile'));
      expect(out, contains('scripts/local_ci.sh --job analyze --job test'));
      expect(out, contains('dart pub publish --dry-run'));
      expect(out, isNot(contains('dart pub publish --force')));
      // A dry run is a plan: no file is rewritten.
      expect(File('pubspec.yaml').readAsStringSync(), pubspec);
      expect(File('lib/src/version.dart').readAsStringSync(), version);
    });

    test('staging --dry-run never invokes the gate', () async {
      final root = Directory.systemTemp.createTempSync('zuraffa_ci_stub_');
      addTearDown(() => root.deleteSync(recursive: true));
      final log = File(p.join(root.path, 'dart.log'));
      final bin = stubDart(root, log);
      final result = await release(<String>[
        'staging',
        '--dry-run',
      ], environment: pathWith(bin));
      expect(result.exitCode, 0, reason: '${result.stderr}');
      // Executing the gate would have reached the stub; a plan must not.
      expect(
        log.existsSync(),
        isFalse,
        reason: 'the gate ran during a dry run',
      );
      expect(result.stdout, isNot(contains(r'$ dart pub get')));
    });

    test(
      'production --dry-run plans the live publish, tag and verify',
      () async {
        final result = await releaseNonTty(<String>['production', '--dry-run']);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final out = '${result.stdout}';
        expect(out, contains('dart pub publish --force'));
        expect(out, contains('tag -a v'));
        expect(out, contains('push origin v'));
        expect(out, contains('publish-check'));
        expect(out, contains('wait for zuraffa_ci'));
      },
    );

    test('--version in dry-run announces the bump without rewriting', () async {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = File('lib/src/version.dart').readAsStringSync();
      final result = await release(<String>[
        'staging',
        '--dry-run',
        '--version',
        '9.9.9',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('version bump'));
      expect(File('pubspec.yaml').readAsStringSync(), pubspec);
      expect(File('lib/src/version.dart').readAsStringSync(), version);
    });

    test('--version accepts semver build metadata', () async {
      final result = await release(<String>[
        'staging',
        '--dry-run',
        '--version',
        '1.1.0+1',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('version bump'));
      expect(result.stderr, isNot(contains('invalid --version')));
    });

    test('a malformed --version is a usage error (exit 2)', () async {
      final result = await release(<String>[
        'staging',
        '--dry-run',
        '--version',
        'not a version',
      ]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('invalid --version'));
    });

    test('--version rewrites pubspec.yaml and version.dart for real', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      final log = File(p.join(root.path, 'dart.log'));
      final bin = stubDart(root, log);
      stubLocalCi(root);
      final result = await release(<String>[
        'staging',
        '--version',
        '2.3.4',
        '--root',
        root.path,
      ], environment: pathWith(bin));
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      expect(
        File(p.join(root.path, 'pubspec.yaml')).readAsStringSync(),
        contains('version: 2.3.4'),
      );
      expect(
        File(p.join(root.path, 'lib', 'src', 'version.dart'))
            .readAsStringSync(),
        contains("engineVersion = '2.3.4'"),
      );
      expect(log.readAsLinesSync(), contains('pub get --enforce-lockfile'));
    });

    test('production refuses a dirty working tree (exit 1)', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      commitAll(root);
      File(p.join(root.path, 'untracked.txt')).writeAsStringSync('dirty\n');
      final result = await release(<String>['production', '--root', root.path]);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('working tree is not clean'));
    });

    test(
      'production refuses a tag that already exists locally (exit 1)',
      () async {
        final root = packageRoot();
        addTearDown(() => root.deleteSync(recursive: true));
        commitAll(root);
        git(root, <String>['tag', 'v$version']);
        final result = await release(<String>[
          'production',
          '--root',
          root.path,
        ]);
        expect(result.exitCode, 1);
        expect(result.stderr, contains('already exists locally'));
      },
    );

    test(
      'production refuses a tag that already exists on origin (exit 1)',
      () async {
        final root = packageRoot();
        final origin = Directory.systemTemp.createTempSync(
          'zuraffa_ci_origin_',
        );
        addTearDown(() {
          root.deleteSync(recursive: true);
          origin.deleteSync(recursive: true);
        });
        commitAll(root);
        Process.runSync('git', <String>['init', '--bare', '-q', origin.path]);
        git(root, <String>['remote', 'add', 'origin', origin.path]);
        git(root, <String>['tag', 'v$version']);
        git(root, <String>['push', '-q', 'origin', 'v$version']);
        // Only the remote has it: the local check must pass and the ls-remote
        // check must be the one that refuses.
        git(root, <String>['tag', '-d', 'v$version']);
        final result = await release(<String>[
          'production',
          '--root',
          root.path,
        ]);
        expect(result.exitCode, 1);
        expect(result.stderr, contains('already exists on origin'));
      },
    );

    test('production refuses when ls-remote cannot reach origin', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      commitAll(root);
      git(root, <String>[
        'remote',
        'add',
        'origin',
        p.join(root.path, 'missing-origin.git'),
      ]);
      final result = await release(<String>['production', '--root', root.path]);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('cannot reach origin'));
    });

    test('production --skip never skips the preflight (dirty tree)', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      commitAll(root);
      File(p.join(root.path, 'untracked.txt')).writeAsStringSync('dirty\n');
      final result = await release(<String>[
        'production',
        '--skip',
        '--root',
        root.path,
      ]);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('working tree is not clean'));
    });

    test('--help documents --skip', () async {
      final result = await release(<String>['--help']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('--skip'));
      expect(result.stdout, contains('publish and tag'));
    });

    test('without --skip a red release gate fails the release', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      final log = File(p.join(root.path, 'dart.log'));
      final bin = stubDart(root, log);
      stubExecutable(
        Directory(p.join(root.path, 'scripts')),
        'local_ci.sh',
        'exit 1',
      );
      final result = await release(<String>[
        'staging',
        '--root',
        root.path,
      ], environment: pathWith(bin));
      expect(result.exitCode, 1);
      final invocations = log.readAsLinesSync();
      expect(invocations, contains('pub get --enforce-lockfile'));
      expect(invocations, isNot(contains('pub publish --dry-run')));
    });

    test('--skip bypasses the gate but still publishes (staging)', () async {
      final root = packageRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      final log = File(p.join(root.path, 'dart.log'));
      final bin = stubDart(root, log);
      final marker = File(p.join(root.path, 'local_ci.ran'));
      stubExecutable(
        Directory(p.join(root.path, 'scripts')),
        'local_ci.sh',
        'touch "${marker.path}"\nexit 1',
      );
      final result = await release(<String>[
        'staging',
        '--skip',
        '--root',
        root.path,
      ], environment: pathWith(bin));
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      expect(marker.existsSync(), isFalse, reason: 'the gate ran under --skip');
      final invocations = log.readAsLinesSync();
      expect(invocations, contains('pub publish --dry-run'));
      expect(invocations, isNot(contains('pub get --enforce-lockfile')));
      // Loud: each skipped check is printed and repeated in the summary.
      expect(
        RegExp(r'SKIPPED \(--skip\)').allMatches('${result.stdout}').length,
        4,
        reason: '2 gate steps, each printed at the gate and in the summary',
      );
      expect(result.stdout, contains('SKIPPED CHECKS'));
    });

    test(
      'production --skip still publishes, tags and pushes the tag',
      () async {
        final root = packageRoot();
        final origin = Directory.systemTemp.createTempSync(
          'zuraffa_ci_origin_',
        );
        final tools = Directory.systemTemp.createTempSync('zuraffa_ci_tools_');
        addTearDown(() {
          root.deleteSync(recursive: true);
          origin.deleteSync(recursive: true);
          tools.deleteSync(recursive: true);
        });
        commitAll(root);
        Process.runSync('git', <String>['init', '--bare', '-q', origin.path]);
        git(root, <String>['remote', 'add', 'origin', origin.path]);
        final log = File(p.join(tools.path, 'dart.log'));
        stubExecutable(
          tools,
          'dart',
          'printf \'%s\\n\' "\$*" >> "${log.path}"\nexit 0',
        );
        // The registry already lists the version: the post-publish wait is a
        // single poll, no network.
        stubExecutable(tools, 'curl', 'printf \'{"version":"$version"}\'');
        final result = await releaseNonTty(<String>[
          'production',
          '--skip',
          '--root',
          root.path,
        ], environment: pathWith(tools));
        expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
        final invocations = log.readAsLinesSync();
        expect(invocations, contains('pub publish --force'));
        expect(invocations, isNot(contains('pub get --enforce-lockfile')));
        expect(
          invocations.where((line) => line.contains('publish-check')),
          isEmpty,
        );
        expect(
          Process.runSync('git', <String>[
            '-C',
            root.path,
            'tag',
            '-l',
            'v$version',
          ]).stdout,
          contains('v$version'),
        );
        expect(
          Process.runSync('git', <String>[
            '-C',
            origin.path,
            'tag',
            '-l',
            'v$version',
          ]).stdout,
          contains('v$version'),
        );
        expect(
          RegExp(r'SKIPPED \(--skip\)').allMatches('${result.stdout}').length,
          6,
          reason: '3 checks (2 gate steps + publish-check), each printed twice',
        );
      },
    );
  });

  group('release.sh non-interactive decision (#434)', () {
    test(
      'a TTY-allocating harness with CI set publishes with --force',
      () async {
        final h = productionHarness();
        final result = await underPty(<String>[
          'bash',
          'scripts/release.sh',
          'production',
          '--root',
          h.root.path,
        ], environment: envWith(h.tools, <String, String>{'CI': '1'}));
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expect(
          h.log.readAsLinesSync(),
          contains('pub publish --force'),
          reason:
              'CI set must beat a TTY: automation must not drop to the prompt',
        );
      },
      skip: ptyAvailable() ? null : 'no util-linux script(1) PTY allocator',
    );

    test(
      'a TTY with no CI still prompts (plain publish, no --force)',
      () async {
        final h = productionHarness();
        final result = await underPty(<String>[
          'bash',
          'scripts/release.sh',
          'production',
          '--root',
          h.root.path,
        ], environment: envWith(h.tools, <String, String>{'CI': ''}));
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        final invocations = h.log.readAsLinesSync();
        expect(invocations, contains('pub publish'));
        expect(
          invocations,
          isNot(contains('pub publish --force')),
          reason: 'a human on a TTY without the flag keeps the safety prompt',
        );
      },
      skip: ptyAvailable() ? null : 'no util-linux script(1) PTY allocator',
    );

    test('--force under a TTY with no CI publishes with --force', () async {
      final h = productionHarness();
      final result = await underPty(<String>[
        'bash',
        'scripts/release.sh',
        'production',
        '--force',
        '--root',
        h.root.path,
      ], environment: envWith(h.tools, <String, String>{'CI': ''}));
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(h.log.readAsLinesSync(), contains('pub publish --force'));
    }, skip: ptyAvailable() ? null : 'no util-linux script(1) PTY allocator');

    test('--help documents --force and --yes', () async {
      final result = await release(<String>['--help']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('--force'));
      expect(result.stdout, contains('--yes'));
    });
  });

  group('the release entrypoints never start a mutation sweep (#168)', () {
    test('release, publish and train code invokes no mutation gate', () {
      // Full mutation is hosted-only, and a release entrypoint is the last
      // place a sweep could start implicitly: if one ever does, this pin
      // fails before the release flow grows a local full run.
      for (final source in <String>[
        'lib/src/train_runner.dart',
        'lib/src/train/io.dart',
        'lib/src/train/registry.dart',
        'lib/src/train/trainer.dart',
        'lib/src/release_audit.dart',
        'lib/src/publish_check.dart',
        'scripts/release.sh',
      ]) {
        final text = File(source).readAsStringSync();
        expect(text, isNot(contains('zmutation_gate')), reason: source);
        expect(text, isNot(contains('mutation_test')), reason: source);
      }
    });
  });
}
