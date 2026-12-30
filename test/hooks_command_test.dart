import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory repo;
  late List<List<String>> calls;
  late List<String> lines;
  late List<String> errors;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zci_hooks_');
    calls = <List<String>>[];
    lines = <String>[];
    errors = <String>[];
    for (final arguments in <List<String>>[
      <String>['init', '-q'],
      <String>['config', 'user.email', 't@x'],
      <String>['config', 'user.name', 't'],
    ]) {
      Process.runSync('git', <String>['-C', repo.path, ...arguments]);
    }
    File(p.join(repo.path, 'pubspec.yaml'))
        .writeAsStringSync('name: demo\nversion: 1.0.0\n');
    Process.runSync('git', <String>['-C', repo.path, 'add', '-A']);
    Process.runSync('git', <String>['-C', repo.path, 'commit', '-qm', 'base']);
  });

  tearDown(() {
    if (repo.existsSync()) repo.deleteSync(recursive: true);
  });

  HooksCommand command({
    ProcessStep? runProcess,
    Map<String, String>? environment,
  }) => HooksCommand(
    root: repo.path,
    environment: environment,
    runProcess:
        runProcess ??
        (executable, arguments, directory) async {
          calls.add(<String>[executable, ...arguments]);
          return ProcessResult(calls.length, 0, '', '');
        },
    emit: lines.add,
    emitError: errors.add,
  );

  String hookPath(String name) => p.join(repo.path, '.git', 'hooks', name);

  String head() => Process.runSync('git', <String>[
    '-C',
    repo.path,
    'rev-parse',
    'HEAD',
  ]).stdout.toString().trim();

  String branchName() => Process.runSync('git', <String>[
    '-C',
    repo.path,
    'symbolic-ref',
    '--short',
    'HEAD',
  ]).stdout.toString().trim();

  group('install', () {
    test(
      'writes managed, executable hooks; status reports; uninstall removes',
      () async {
        expect(await command().run(<String>['install']), 0);

        final expectedScripts = <String, String>{
          'pre-commit': '''
#!/bin/sh
# zci-hooks: managed by `zci hooks`
# staged format, analyze and manifest-check
exec zci hooks run pre-commit --profile kernel "\$@"
''',
          'pre-push': '''
#!/bin/sh
# zci-hooks: managed by `zci hooks`
# stacked-PR integrity
exec zci hooks run pre-push "\$@"
''',
        };
        for (final name in <String>['pre-commit', 'pre-push']) {
          final file = File(hookPath(name));
          expect(file.existsSync(), isTrue, reason: name);
          final contents = file.readAsStringSync();
          expect(contents, contains(HooksCommand.sentinel));
          expect(contents, contains('#!/bin/sh'));
          expect(contents, contains('exec zci hooks run $name'));
          expect(
            contents,
            expectedScripts[name],
            reason: '$name stub is exact',
          );
          if (!Platform.isWindows) {
            expect(
              file.statSync().mode & 0x49,
              isNot(0),
              reason: '$name must be executable',
            );
          }
        }
        expect(
          lines,
          containsAll(<String>[
            'hooks: installed pre-commit '
                '(staged format, analyze and manifest-check)',
            'hooks: installed pre-push (stacked-PR integrity)',
          ]),
        );

        lines.clear();
        expect(await command().run(<String>['status']), 0);
        expect(lines.join('\n'), contains('pre-commit: zci-managed'));
        expect(lines.join('\n'), contains('pre-push: zci-managed'));

        lines.clear();
        expect(await command().run(<String>['uninstall']), 0);
        expect(File(hookPath('pre-commit')).existsSync(), isFalse);
        expect(File(hookPath('pre-push')).existsSync(), isFalse);
        expect(lines, <String>[
          'hooks: removed pre-commit',
          'hooks: removed pre-push',
        ]);
      },
    );

    test('a foreign hook is refused unless --force', () async {
      File(hookPath('pre-commit'))
          .writeAsStringSync('#!/bin/sh\necho custom\n');

      expect(await command().run(<String>['install']), 1);
      expect(errors.join('\n'), contains('not zci-managed'));
      expect(
        File(hookPath('pre-commit')).readAsStringSync(),
        contains('custom'),
      );

      expect(await command().run(<String>['install', '--force']), 0);
      expect(
        File(hookPath('pre-commit')).readAsStringSync(),
        contains(HooksCommand.sentinel),
      );
    });

    test('uninstall keeps a hook it does not manage', () async {
      File(hookPath('pre-push')).writeAsStringSync('#!/bin/sh\necho custom\n');

      expect(await command().run(<String>['uninstall']), 0);
      expect(File(hookPath('pre-push')).existsSync(), isTrue);
      expect(lines, <String>['hooks: kept pre-push (not zci-managed)']);
    });

    test('install creates the hooks directory git names', () async {
      final custom = p.join(repo.path, '.githooks-custom');
      Process.runSync('git', <String>[
        '-C',
        repo.path,
        'config',
        'core.hooksPath',
        custom,
      ]);

      expect(await command().run(<String>['install']), 0);
      expect(File(p.join(custom, 'pre-commit')).existsSync(), isTrue);
    });

    test('status names an absent hook', () async {
      expect(await command().run(<String>['status']), 0);
      expect(lines.join('\n'), contains('pre-commit: absent'));
    });

    test('a non-git directory is refused', () async {
      final bare = Directory.systemTemp.createTempSync('zci_nogit_');
      addTearDown(() => bare.deleteSync(recursive: true));
      final command = HooksCommand(
        root: bare.path,
        emit: lines.add,
        emitError: errors.add,
      );

      expect(await command.run(<String>['install']), 2);
      expect(errors.join('\n'), contains('not a git checkout'));

      errors.clear();
      expect(await command.run(<String>['uninstall']), 2);
      expect(errors.join('\n'), contains('not a git checkout'));

      errors.clear();
      expect(await command.run(<String>['status']), 2);
      expect(errors.join('\n'), contains('not a git checkout'));
    });

    test('an unknown or missing command is a usage error', () async {
      expect(await command().run(<String>['nope']), 2);
      expect(errors.join('\n'), contains('hooks: unknown command nope'));

      errors.clear();
      expect(await command().run(<String>[]), 2);
      expect(
        errors.join('\n'),
        contains('hooks: expected install, uninstall, status or run'),
      );

      errors.clear();
      expect(await command().run(<String>['run']), 2);
      expect(
        errors.join('\n'),
        contains('hooks: run needs a hook name (pre-commit, pre-push)'),
      );

      errors.clear();
      expect(await command().run(<String>['run', 'nope']), 2);
      expect(errors.join('\n'), contains('hooks: unknown hook nope'));

      errors.clear();
      expect(await command().run(<String>['--nope']), 2);
      expect(
        errors.join('\n'),
        contains('Could not find an option named "--nope"'),
      );
    });

    test(
      'install creates the hooks directory when git points elsewhere',
      () async {
        Process.runSync('git', <String>[
          '-C',
          repo.path,
          'config',
          'core.hooksPath',
          '.zci-hooks',
        ]);

        expect(await command().run(<String>['install']), 0);
        expect(
          File(p.join(repo.path, '.zci-hooks', 'pre-commit')).existsSync(),
          isTrue,
        );
      },
    );

    test('--help documents the commands, hooks, policy and options', () async {
      expect(await command().run(<String>['--help']), 0);
      final usage = lines.join('\n');
      expect(
        usage,
        contains('Usage: zci hooks <install|uninstall|status|run> [options]'),
      );
      expect(
        usage,
        contains(
          'Installs the git hooks that run the same gates a merge needs:',
        ),
      );
      expect(
        usage,
        contains(
          '  pre-commit  dart format and dart analyze over the staged Dart '
          'files, then',
        ),
      );
      expect(
        usage,
        contains('              manifest-check --profile <profile>'),
      );
      expect(
        usage,
        contains(
          '  pre-push    stacked-PR integrity: refuses a push that drops '
          'merge commits',
        ),
      );
      expect(
        usage,
        contains(
          'already on the remote branch (STACK_REBASE_OK=1 bypasses it)',
        ),
      );
      expect(
        usage,
        contains('Only hooks carrying the "${HooksCommand.sentinel}" marker'),
      );
      expect(
        usage,
        contains(
          'are overwritten or removed, so a repo can adopt hooksman later '
          'without a',
        ),
      );
      expect(
        usage,
        contains('fight. Hooks are written to the directory git actually uses'),
      );
      expect(
        usage,
        contains(
          '(`git rev-parse --git-path hooks`, honouring core.hooksPath).',
        ),
      );
      expect(usage, contains('-h, --help'));
      expect(
        usage,
        contains('manifest-check profile the pre-commit hook runs.'),
      );
      expect(usage, contains('Overwrite a hook that zci does not manage.'));
    });

    test('a usage error names what was wrong', () async {
      await command().run(<String>[]);
      expect(
        errors.last,
        contains('hooks: expected install, uninstall, status or run'),
      );

      errors.clear();
      await command().run(<String>['run']);
      expect(
        errors.last,
        contains('hooks: run needs a hook name (pre-commit, pre-push)'),
      );

      errors.clear();
      await command().run(<String>['run', 'nope']);
      expect(errors.last, 'hooks: unknown hook nope');

      errors.clear();
      await command().run(<String>['nope']);
      expect(errors.last, 'hooks: unknown command nope');

      errors.clear();
      await command().run(<String>['--nope']);
      expect(errors.last, contains('Usage: zci hooks'));
    });

    test('--help documents the hooks and their command line', () async {
      expect(await command().run(<String>['--help']), 0);
      final usage = lines.join('\n');
      expect(
        usage,
        contains('Usage: zci hooks <install|uninstall|status|run> [options]'),
      );
      expect(
        usage,
        contains(
          'pre-commit  dart format and dart analyze over the staged Dart '
          'files, then',
        ),
      );
      expect(usage, contains('manifest-check --profile <profile>'));
      expect(
        usage,
        contains(
          'pre-push    stacked-PR integrity: refuses a push that drops merge '
          'commits',
        ),
      );
      expect(
        usage,
        contains(
          '(`git rev-parse --git-path hooks`, honouring core.hooksPath).',
        ),
      );
      expect(
        usage,
        contains('manifest-check profile the pre-commit hook runs.'),
      );
    });
  });

  group('pre-commit', () {
    test('formats and analyzes only the staged Dart files', () async {
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      File(p.join(lib.path, 'b.dart')).writeAsStringSync('int b() => 2;\n');
      File(p.join(lib.path, 'untracked.dart'))
          .writeAsStringSync('int c() => 3;\n');
      Process.runSync('git', <String>[
        '-C',
        repo.path,
        'add',
        'lib/a.dart',
        'lib/b.dart',
      ]);

      expect(await command().run(<String>['run', 'pre-commit']), 0);

      expect(calls.first.sublist(0, 4), <String>[
        'dart',
        'format',
        '--output=none',
        '--set-exit-if-changed',
      ]);
      expect(calls.first, containsAll(<String>['lib/a.dart', 'lib/b.dart']));
      expect(calls.first, isNot(contains('lib/untracked.dart')));
      expect(calls[1].sublist(0, 3), <String>[
        'dart',
        'analyze',
        '--fatal-infos',
      ]);
      expect(calls[1], containsAll(<String>['lib/a.dart', 'lib/b.dart']));
    });

    test('a staged path with unusual characters is passed raw', () async {
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'ü.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'lib/ü.dart']);

      expect(await command().run(<String>['run', 'pre-commit']), 0);
      expect(calls.first, contains('lib/ü.dart'));
    });

    test('a failing format stops before analyze', () async {
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'lib/a.dart']);
      final failing = command(
        runProcess: (executable, arguments, directory) async {
          calls.add(<String>[executable, ...arguments]);
          return ProcessResult(
            0,
            arguments.first == 'format' ? 1 : 0,
            '',
            'changed',
          );
        },
      );

      expect(await failing.run(<String>['run', 'pre-commit']), 1);
      expect(calls, hasLength(1));
      expect(errors.join('\n'), contains('dart format'));
      expect(lines.join('\n'), contains('changed'));
    });

    test('a failing analyze reports its output and stops', () async {
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'lib/a.dart']);
      final failing = command(
        runProcess: (executable, arguments, directory) async {
          calls.add(<String>[executable, ...arguments]);
          final isAnalyze = arguments.first == 'analyze';
          return ProcessResult(
            0,
            isAnalyze ? 1 : 0,
            isAnalyze ? 'analyze-out' : '',
            isAnalyze ? 'analyze-err' : '',
          );
        },
      );

      expect(await failing.run(<String>['run', 'pre-commit']), 1);
      expect(
        errors.join('\n'),
        contains('hooks: dart analyze failed on staged files'),
      );
      expect(lines.join('\n'), contains('analyze-err'));
    });

    test('only pubspec manifests count as manifest files', () async {
      File(p.join(repo.path, 'foo.yaml')).writeAsStringSync('x: 1\n');
      File(p.join(repo.path, 'pubspec.txt')).writeAsStringSync('x\n');
      Process.runSync('git', <String>[
        '-C',
        repo.path,
        'add',
        'foo.yaml',
        'pubspec.txt',
      ]);

      expect(await command().run(<String>['run', 'pre-commit']), 0);
      expect(calls, isEmpty);
      expect(lines.join('\n'), contains('no staged Dart or pubspec files'));
    });

    test('a staged non-pubspec yaml is not a manifest file', () async {
      File(p.join(repo.path, 'notes.yaml')).writeAsStringSync('a: 1\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'notes.yaml']);

      expect(await command().run(<String>['run', 'pre-commit']), 0);
      expect(lines.join('\n'), contains('no staged Dart or pubspec files'));
    });

    test('a staged pubspec.lock is a manifest file', () async {
      File(p.join(repo.path, 'pubspec.lock')).writeAsStringSync('# lock\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'pubspec.lock']);

      expect(await command().run(<String>['run', 'pre-commit']), 0);
      expect(
        lines.join('\n'),
        isNot(contains('no staged Dart or pubspec files')),
      );
    });

    test('a manifest violation fails after format and analyze', () async {
      File(p.join(repo.path, 'pubspec.yaml')).writeAsStringSync(
        'name: demo\nversion: 1.0.0\ndependency_overrides:\n  foo: any\n',
      );
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', '-A']);

      expect(await command().run(<String>['run', 'pre-commit']), 1);
      expect(calls, hasLength(2));
      expect(errors.join('\n'), contains('manifest-check[kernel] failed'));
    });

    test('nothing staged is a clean no-op', () async {
      expect(await command().run(<String>['run', 'pre-commit']), 0);
      expect(calls, isEmpty);
      expect(lines.join('\n'), contains('no staged Dart or pubspec files'));
    });

    test('a staged file with unstaged edits is refused', () async {
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      final file = File(p.join(lib.path, 'a.dart'))
        ..writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', 'lib/a.dart']);
      file.writeAsStringSync('int a() => 2;\n');

      expect(await command().run(<String>['run', 'pre-commit']), 1);
      expect(calls, isEmpty);
      expect(errors.join('\n'), contains('unstaged changes'));
    });

    test('a pubspec-only commit still runs manifest-check', () async {
      File(p.join(repo.path, 'pubspec.yaml')).writeAsStringSync(
        'name: demo\nversion: 1.0.0\ndependency_overrides:\n  foo: any\n',
      );
      Process.runSync('git', <String>['-C', repo.path, 'add', 'pubspec.yaml']);

      expect(await command().run(<String>['run', 'pre-commit']), 1);
      expect(calls, isEmpty);
      expect(errors.join('\n'), contains('manifest-check[kernel] failed'));
    });

    test('a malformed pubspec.yaml fails closed with a clean error', () async {
      File(p.join(repo.path, 'pubspec.yaml'))
          .writeAsStringSync('name: [unclosed\n');
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', '-A']);

      expect(await command().run(<String>['run', 'pre-commit']), 1);
      expect(errors.join('\n'), contains('hooks: malformed pubspec.yaml'));
      expect(errors.join('\n'), isNot(contains('YamlException')));
    });
  });

  group('pre-push', () {
    test('refuses a push that drops a merge commit', () async {
      final branch = branchName();
      final base = head();
      File(p.join(repo.path, 'feature.txt')).writeAsStringSync('feature\n');
      for (final arguments in <List<String>>[
        <String>['checkout', '-qb', 'feature'],
        <String>['add', '-A'],
        <String>['commit', '-qm', 'feature'],
        <String>['checkout', '-q', branch],
        <String>['merge', '-q', '--no-ff', '-m', 'merge feature', 'feature'],
      ]) {
        Process.runSync('git', <String>['-C', repo.path, ...arguments]);
      }
      final remote = head();
      Process.runSync('git', <String>[
        '-C',
        repo.path,
        'reset',
        '-q',
        '--hard',
        base,
      ]);
      final local = head();
      final refLine = 'refs/heads/$branch $local refs/heads/$branch $remote';

      expect(await command().runPrePush(refs: <String>[refLine]), 1);
      expect(errors.join('\n'), contains(remote));
      expect(errors.join('\n'), contains('would drop merge commit'));
      expect(
        errors.join('\n'),
        contains(
          'hooks: this push would drop merge commit(s) already on '
          'refs/heads/$branch:',
        ),
      );
      expect(
        errors.join('\n'),
        contains('hooks: re-target or reopen the PRs those merges landed, or'),
      );
      expect(
        errors.join('\n'),
        contains(
          'rebase and re-merge the whole stack; STACK_REBASE_OK=1 bypasses.',
        ),
      );

      errors.clear();
      expect(
        await command().runPrePush(
          refs: <String>[refLine],
          bypassStackCheck: true,
        ),
        0,
      );
      expect(errors, isEmpty);
    });

    test('STACK_REBASE_OK=1 in the environment bypasses the check', () async {
      expect(
        await command(environment: <String, String>{'STACK_REBASE_OK': '1'})
            .run(<String>['run', 'pre-push']),
        0,
      );
      expect(
        lines,
        contains('hooks: pre-push integrity bypassed (STACK_REBASE_OK=1)'),
      );
    });

    test('a run from a terminal refuses to wait on stdin', () async {
      final terminal = HooksCommand(
        root: repo.path,
        stdinIsTerminal: true,
        emit: lines.add,
        emitError: errors.add,
      );

      expect(await terminal.run(<String>['run', 'pre-push']), 2);
      expect(
        errors.join('\n'),
        contains('hooks: pre-push expects ref lines on stdin; run it from git'),
      );
    });

    test('allows a fast-forward, a new branch and a deletion', () async {
      final base = head();
      File(p.join(repo.path, 'next.txt')).writeAsStringSync('next\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', '-A']);
      Process.runSync('git', <String>[
        '-C',
        repo.path,
        'commit',
        '-qm',
        'next',
      ]);
      final now = head();
      final zero = '0' * 40;

      expect(
        await command().runPrePush(
          refs: <String>[
            'refs/heads/master $now refs/heads/master $base',
            'refs/heads/new $now refs/heads/new $zero',
            'refs/heads/gone $zero refs/heads/gone $base',
          ],
        ),
        0,
      );
      expect(errors, isEmpty);
    });

    test(
      'a ref line naming an unknown commit fails closed and reports',
      () async {
        final now = head();
        final bogus = 'deadbeef' * 5;

        expect(
          await command().runPrePush(
            refs: <String>['refs/heads/x $now refs/heads/x $bogus'],
          ),
          1,
        );
        expect(errors.join('\n'), contains('could not compare'));
        expect(errors.join('\n'), contains('failing closed'));
      },
    );

    test('ignores a malformed ref line', () async {
      expect(await command().runPrePush(refs: <String>['too short']), 0);
    });

    test('asks git whether the remote tip is an ancestor', () async {
      final gitCalls = <List<String>>[];
      final recording = HooksCommand(
        root: repo.path,
        emit: lines.add,
        emitError: errors.add,
        gitProcess: (executable, arguments, directory) async {
          gitCalls.add(<String>[executable, ...arguments]);
          return ProcessResult(0, 0, '', '');
        },
      );
      final local = 'a' * 40;
      final remote = 'b' * 40;

      expect(
        await recording.runPrePush(
          refs: <String>['refs/heads/x $local refs/heads/x $remote'],
        ),
        0,
      );
      expect(gitCalls.first, <String>[
        'git',
        'merge-base',
        '--is-ancestor',
        remote,
        local,
      ]);
    });
  });

  group('issue 316 regressions', () {
    test(
      'install --profile app persists the profile in the pre-commit stub',
      () async {
        expect(await command().run(<String>['install', '--profile', 'app']), 0);

        expect(
          File(hookPath('pre-commit')).readAsStringSync(),
          contains('exec zci hooks run pre-commit --profile app "\$@"'),
        );
        // pre-push carries no profile flag.
        expect(
          File(hookPath('pre-push')).readAsStringSync(),
          contains('exec zci hooks run pre-push "\$@"'),
        );
      },
    );

    test(
      'runPreCommit skips *.zorphy.dart in dart format but still analyzes them',
      () async {
        final lib = Directory(p.join(repo.path, 'lib'))..createSync();
        File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
        File(p.join(lib.path, 'gen.zorphy.dart'))
            .writeAsStringSync('// generated\nint g() => 2;\n');
        Process.runSync('git', <String>[
          '-C',
          repo.path,
          'add',
          'lib/a.dart',
          'lib/gen.zorphy.dart',
        ]);

        expect(await command().run(<String>['run', 'pre-commit']), 0);

        final formatCall = calls.firstWhere(
          (call) =>
              call.length >= 2 && call[0] == 'dart' && call[1] == 'format',
        );
        expect(formatCall, contains('lib/a.dart'));
        expect(formatCall, isNot(contains('lib/gen.zorphy.dart')));

        final analyzeCall = calls.firstWhere(
          (call) =>
              call.length >= 2 && call[0] == 'dart' && call[1] == 'analyze',
        );
        expect(analyzeCall, contains('lib/gen.zorphy.dart'));
      },
    );

    test(
      'runPreCommit skips format when only generated zorphy files are staged',
      () async {
        final lib = Directory(p.join(repo.path, 'lib'))..createSync();
        File(p.join(lib.path, 'gen.zorphy.dart'))
            .writeAsStringSync('// generated\nint g() => 2;\n');
        Process.runSync('git', <String>[
          '-C',
          repo.path,
          'add',
          'lib/gen.zorphy.dart',
        ]);

        expect(await command().run(<String>['run', 'pre-commit']), 0);

        expect(
          calls.where(
            (call) =>
                call.length >= 2 && call[0] == 'dart' && call[1] == 'format',
          ),
          isEmpty,
        );
        final analyzeCall = calls.firstWhere(
          (call) =>
              call.length >= 2 && call[0] == 'dart' && call[1] == 'analyze',
        );
        expect(analyzeCall, contains('lib/gen.zorphy.dart'));
      },
    );

    test('runPreCommit uses flutter analyze for a Flutter package', () async {
      File(p.join(repo.path, 'pubspec.yaml')).writeAsStringSync(
        'name: demo\n'
        'version: 1.0.0\n'
        'environment:\n'
        '  sdk: ^3.0.0\n'
        'dependencies:\n'
        '  flutter:\n'
        '    sdk: flutter\n',
      );
      final lib = Directory(p.join(repo.path, 'lib'))..createSync();
      File(p.join(lib.path, 'a.dart')).writeAsStringSync('int a() => 1;\n');
      Process.runSync('git', <String>['-C', repo.path, 'add', '-A']);

      expect(await command().run(<String>['run', 'pre-commit']), 0);

      final flutterAnalyze = calls.where(
        (call) =>
            call.length >= 2 && call[0] == 'flutter' && call[1] == 'analyze',
      );
      expect(flutterAnalyze, hasLength(1));
      expect(flutterAnalyze.single, contains('--fatal-infos'));
      expect(
        calls.where(
          (call) =>
              call.length >= 2 && call[0] == 'dart' && call[1] == 'analyze',
        ),
        isEmpty,
      );
    });

    test(
      'runPrePush fails closed when merge-base exits unexpectedly',
      () async {
        final failing = HooksCommand(
          root: repo.path,
          emit: lines.add,
          emitError: errors.add,
          gitProcess: (executable, arguments, directory) async =>
              ProcessResult(0, 128, '', 'fatal: bad revision'),
        );

        expect(
          await failing.runPrePush(
            refs: <String>['refs/heads/x ${'a' * 40} refs/heads/x ${'b' * 40}'],
          ),
          1,
        );
        expect(errors.join('\n'), contains('git exit 128'));
        expect(errors.join('\n'), contains('failing closed'));
      },
    );

    test('runPrePush fails closed when rev-list exits unexpectedly', () async {
      final failing = HooksCommand(
        root: repo.path,
        emit: lines.add,
        emitError: errors.add,
        gitProcess: (executable, arguments, directory) async {
          // merge-base says "not an ancestor" (exit 1); rev-list then fails.
          if (arguments.sublist(0, 3) ==
              <String>['merge-base', '--is-ancestor']) {
            return ProcessResult(0, 1, '', '');
          }
          return ProcessResult(0, 2, '', 'fatal: bad revision');
        },
      );

      expect(
        await failing.runPrePush(
          refs: <String>['refs/heads/x ${'a' * 40} refs/heads/x ${'b' * 40}'],
        ),
        1,
      );
      expect(errors.join('\n'), contains('git exit 2'));
      expect(errors.join('\n'), contains('failing closed'));
    });
  });
}
