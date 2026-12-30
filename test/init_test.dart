import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory root;
  late Directory target;
  late List<List<String>> calls;
  late List<String> lines;
  late List<String> errors;
  late int processExit;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zci_init_root_');
    target = Directory.systemTemp.createTempSync('zci_init_target_');
    calls = <List<String>>[];
    lines = <String>[];
    errors = <String>[];
    processExit = 0;
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
    if (target.existsSync()) target.deleteSync(recursive: true);
  });

  ZciInit init({Map<String, String>? environment}) => ZciInit(
    root: root.path,
    emit: lines.add,
    emitError: errors.add,
    environment: environment,
    runProcess: (executable, arguments, directory) async {
      calls.add(<String>[executable, ...arguments, '@$directory']);
      return ProcessResult(0, processExit, '', '');
    },
    resolveRef: environment == null ? () => 'v9.9.9' : null,
  );

  Future<int> scaffold(
    String profile, {
    List<String> extra = const <String>[],
  }) => init().run(<String>[
    '--profile',
    profile,
    '--dir',
    target.path,
    ...extra,
  ]);

  String read(String relative) =>
      File(p.join(target.path, relative)).readAsStringSync();

  /// A committed golden of the scaffold, byte for byte: a changed character in
  /// any generated script is a changed file, never a silently looser test.
  String golden(String relative) =>
      File(p.join('test', 'fixtures', 'init', relative)).readAsStringSync();

  test(
    'every profile scaffolds the caller, the adapter and the hooks',
    () async {
      for (final profile in ZciInit.profiles) {
        target = Directory.systemTemp.createTempSync('zci_init_target_');

        expect(await scaffold(profile), 0, reason: profile);

        final caller = read('.github/workflows/ci.yml');
        expect(
          caller.trimRight().split('\n').length,
          inInclusiveRange(10, 24),
          reason:
              '$profile: a minimal caller (triggers + latest-run concurrency '
              '+ one job), not a pipeline',
        );
        expect(caller, golden('ci/$profile.yml'), reason: profile);
        expect(read('hooks/pre_commit.sh'), golden('pre_commit/$profile.sh'));
        expect(read('hooks/pre_push.sh'), golden('pre_push.sh'));
        expect(read('scripts/local_ci.sh'), golden('local_ci.sh'));
        expect(read('scripts/install_hooks.sh'), golden('install_hooks.sh'));
        expect(
          read('scripts/zci_engine.sh'),
          File('scripts/zci_engine.sh').readAsStringSync(),
          reason: 'the scaffolded contract is the canonical one, not a fork',
        );
      }
    },
  );

  test('--ref pins the caller instead of the resolved ref', () async {
    const sha = '0123456789abcdef0123456789abcdef01234567';

    expect(await scaffold('kernel', extra: <String>['--ref', sha]), 0);

    expect(
      read('.github/workflows/ci.yml'),
      contains('reusable-dart.yml@$sha'),
    );
  });

  test('--dry-run writes nothing and names every file', () async {
    expect(await scaffold('app', extra: <String>['--dry-run']), 0);

    expect(target.listSync(), isEmpty);
    final plan = lines.join('\n');
    for (final path in <String>[
      '.github/workflows/ci.yml',
      'scripts/local_ci.sh',
      'scripts/zci_engine.sh',
      'scripts/install_hooks.sh',
      'hooks/pre_commit.sh',
      'hooks/pre_push.sh',
    ]) {
      expect(plan, contains(path), reason: path);
    }
  });

  test(
    'an existing file is refused without --force, and nothing is written',
    () async {
      expect(await scaffold('kernel'), 0);
      final caller = File(p.join(target.path, '.github/workflows/ci.yml'));
      caller.writeAsStringSync('operator edit\n');
      lines.clear();
      errors.clear();

      expect(await scaffold('kernel'), 2);

      expect(caller.readAsStringSync(), 'operator edit\n');
      expect(errors.join('\n'), contains('already exists'));
      expect(errors.join('\n'), contains('--force'));
    },
  );

  test('--force overwrites the scaffold', () async {
    expect(await scaffold('kernel'), 0);
    final caller = File(p.join(target.path, '.github/workflows/ci.yml'));
    caller.writeAsStringSync('operator edit\n');

    expect(await scaffold('kernel', extra: <String>['--force']), 0);

    expect(caller.readAsStringSync(), contains('reusable-dart.yml'));
  });

  test('--mutation wires zmutation_gate init in the target', () async {
    expect(
      await scaffold(
        'app',
        extra: <String>['--mutation', '--mutation-ref', 'v0.18.1'],
      ),
      0,
    );

    expect(calls, <List<String>>[
      <String>[
        'dart',
        'run',
        'zuraffa_mutation_gate:zmutation_gate',
        'init',
        '--no-workflow',
        '@${target.path}',
      ],
    ], reason: 'zci owns the caller templates, so the gate writes no workflow');
  });

  test(
    'the caller supports PR and the default-branch push, latest-run',
    () async {
      expect(await scaffold('kernel'), 0);

      final caller = read('.github/workflows/ci.yml');
      expect(caller, contains('  pull_request:\n'));
      expect(caller, contains('  push:\n    branches: [master]\n'));
      expect(
        caller,
        contains(
          'concurrency:\n'
          '  group: \${{ github.workflow }}-\${{ github.ref }}\n'
          '  cancel-in-progress: true\n',
        ),
      );
    },
  );

  test('--default-branch names the push branch', () async {
    expect(
      await scaffold('kernel', extra: <String>['--default-branch', 'main']),
      0,
    );

    expect(read('.github/workflows/ci.yml'), contains('branches: [main]'));
  });

  test('--mutation scaffolds the hosted PR and certification callers', () async {
    expect(
      await scaffold(
        'app',
        extra: <String>['--mutation', '--mutation-ref', 'v0.18.1'],
      ),
      0,
    );

    final slice = read('.github/workflows/mutation.yml');
    expect(slice, contains('on: [pull_request]'));
    expect(
      slice,
      contains(
        'arrrrny/zuraffa_mutation_gate/.github/workflows/'
        'reusable-mutation.yml@v0.18.1',
      ),
    );
    expect(slice, contains('mode: diff'));
    expect(slice, contains('cancel-in-progress: true'));

    final certification = read('.github/workflows/mutation-certification.yml');
    expect(
      certification,
      contains(
        'arrrrny/zuraffa_mutation_gate/.github/workflows/'
        'reusable-certification.yml@v0.18.1',
      ),
      reason: 'the shared workflow owns the exact-HEAD evidence decision',
    );
    expect(
      certification,
      contains(
        "mode: \${{ github.event_name == 'push' && 'post-merge' || 'daily' }}",
      ),
    );
    expect(certification, contains('statuses: write'));
    expect(certification, contains('branches: [master]'));
    expect(certification, contains('cancel-in-progress: true'));
    expect(certification, contains('group: mutation-certification-'));
    expect(
      certification,
      isNot(contains('mode: changed')),
      reason: 'certification is never the PR slice',
    );
  });

  test('--mutation-ref pins the shared mutation workflows', () async {
    expect(
      await scaffold(
        'app',
        extra: <String>['--mutation', '--mutation-ref', 'v0.18.1'],
      ),
      0,
    );

    expect(
      read('.github/workflows/mutation.yml'),
      contains('reusable-mutation.yml@v0.18.1'),
    );
    expect(
      read('.github/workflows/mutation-certification.yml'),
      contains('reusable-certification.yml@v0.18.1'),
    );
  });

  test('--mutation --dry-run only plans the wiring', () async {
    expect(
      await scaffold(
        'app',
        extra: <String>['--mutation', '--mutation-ref', 'v0.18.1', '--dry-run'],
      ),
      0,
    );

    expect(calls, isEmpty);
    expect(lines.join('\n'), contains('zmutation_gate init'));
  });

  test('a failed zmutation_gate init fails the scaffold', () async {
    processExit = 1;

    expect(
      await scaffold(
        'app',
        extra: <String>['--mutation', '--mutation-ref', 'v0.18.1'],
      ),
      1,
    );

    expect(errors.join('\n'), contains('zmutation_gate init failed (exit 1)'));
  });

  test('--mutation without --mutation-ref is a usage error', () async {
    expect(await scaffold('app', extra: <String>['--mutation']), 2);

    expect(errors.join('\n'), contains('--mutation-ref'));
    expect(target.listSync(), isEmpty);
  });

  test('--dir is resolved against the root when relative', () async {
    expect(
      await init().run(<String>['--profile', 'kernel', '--dir', 'nested']),
      0,
    );

    expect(
      File(p.join(root.path, 'nested', 'scripts', 'local_ci.sh')).existsSync(),
      isTrue,
    );
  });

  test('a missing profile is a usage error naming every profile', () async {
    expect(await init().run(<String>['--dir', target.path]), 2);

    final message = errors.join('\n');
    for (final profile in ZciInit.profiles) {
      expect(message, contains(profile), reason: profile);
    }
    expect(target.listSync(), isEmpty);
  });

  test('an unknown profile is rejected by the parser', () async {
    expect(await scaffold('nope'), 2);
    expect(errors.join('\n'), contains('nope'));
  });

  test('--help lists every profile and every scaffolded path', () async {
    expect(await init().run(<String>['--help']), 0);

    final help = lines.join('\n');
    for (final profile in ZciInit.profiles) {
      expect(help, contains(profile), reason: profile);
    }
    expect(help, contains('hooks/pre_commit.sh'));
    expect(help, contains('hooks/pre_push.sh'));
    expect(help, contains('--mutation'));
    expect(target.listSync(), isEmpty);
  });

  group('the default ref', () {
    test('is ZCI_WORKFLOW_REF when the environment sets it', () async {
      expect(
        await init(environment: <String, String>{'ZCI_WORKFLOW_REF': 'abc1234'})
            .run(<String>['--profile', 'kernel', '--dir', target.path]),
        0,
      );

      expect(
        read('.github/workflows/ci.yml'),
        contains('reusable-dart.yml@abc1234'),
      );
    });

    test('fails closed when the environment has no ref', () async {
      expect(
        await init(environment: <String, String>{})
            .run(<String>['--profile', 'kernel', '--dir', target.path]),
        2,
      );

      expect(errors.join('\n'), contains('--ref'));
      expect(errors.join('\n'), contains('ZCI_WORKFLOW_REF'));
      expect(target.listSync(), isEmpty);
    });

    test('an empty ZCI_WORKFLOW_REF is no ref', () async {
      expect(
        await init(environment: <String, String>{'ZCI_WORKFLOW_REF': ''})
            .run(<String>['--profile', 'kernel', '--dir', target.path]),
        2,
      );

      expect(errors.join('\n'), contains('ZCI_WORKFLOW_REF'));
    });
  });

  group('ref and branch validation', () {
    test('a moving --ref exits 2', () async {
      for (final moving in <String>['master', 'main', 'HEAD', 'develop']) {
        expect(
          await scaffold('kernel', extra: <String>['--ref', moving]),
          2,
          reason: '--ref $moving',
        );
        expect(target.listSync(), isEmpty, reason: '--ref $moving');
      }
    });

    test('an empty or whitespace --ref exits 2', () async {
      for (final empty in <String>['', '   ']) {
        expect(
          await scaffold('kernel', extra: <String>['--ref', empty]),
          2,
          reason: '--ref "$empty"',
        );
        expect(target.listSync(), isEmpty);
      }
    });

    test('a tag --ref is accepted and pinned', () async {
      expect(await scaffold('kernel', extra: <String>['--ref', 'v1.5.12']), 0);
      expect(
        read('.github/workflows/ci.yml'),
        contains('reusable-dart.yml@v1.5.12'),
      );
    });

    test('a commit SHA --ref is accepted and pinned', () async {
      const sha = '0123456789abcdef0123456789abcdef01234567';
      expect(await scaffold('kernel', extra: <String>['--ref', sha]), 0);
      expect(
        read('.github/workflows/ci.yml'),
        contains('reusable-dart.yml@$sha'),
      );
    });

    test('a moving --mutation-ref exits 2', () async {
      expect(
        await scaffold(
          'app',
          extra: <String>['--mutation', '--mutation-ref', 'main'],
        ),
        2,
      );
      expect(target.listSync(), isEmpty);
    });

    test('an invalid --default-branch exits 2', () async {
      for (final invalid in <String>['bad branch', 'a:b', '']) {
        expect(
          await scaffold(
            'kernel',
            extra: <String>['--default-branch', invalid],
          ),
          2,
          reason: '--default-branch "$invalid"',
        );
        expect(target.listSync(), isEmpty);
      }
    });

    test('a plain --default-branch is accepted', () async {
      expect(
        await scaffold(
          'kernel',
          extra: <String>['--default-branch', 'release/1.5'],
        ),
        0,
      );
      expect(
        read('.github/workflows/ci.yml'),
        contains('branches: [release/1.5]'),
      );
    });
  });

  group('generated hooks', () {
    test('pre_commit is NUL-delimited and space-safe (kernel)', () async {
      expect(await scaffold('kernel'), 0);
      final hook = read('hooks/pre_commit.sh');
      expect(
        hook,
        contains(
          "git diff --cached -z --name-only --diff-filter=ACMR -- '*.dart'",
        ),
      );
      expect(
        hook,
        contains('xargs -0 -r dart format --output=none --set-exit-if-changed'),
      );
      expect(hook, contains('xargs -0 -r dart analyze --fatal-infos'));
      expect(hook, isNot(contains('printf')));
      expect(hook, isNot(contains('xargs dart format')));
      expect(hook, isNot(contains('--diff-filter=ACM --')));
    });

    test('pre_commit uses flutter analyze for ecosystem-flutter', () async {
      expect(await scaffold('ecosystem-flutter'), 0);
      final hook = read('hooks/pre_commit.sh');
      expect(hook, contains('xargs -0 -r flutter analyze --fatal-infos'));
      expect(hook, isNot(contains('xargs -0 -r dart analyze')));
    });

    test(
      'pre_commit excludes generated zorphy files only for federated-plugin',
      () async {
        expect(await scaffold('federated-plugin'), 0);
        final hook = read('hooks/pre_commit.sh');
        expect(hook, contains(r"grep -zvE '\.zorphy\.dart$'"));
        expect(hook, contains('--diff-filter=ACMR'));

        final plain = Directory.systemTemp.createTempSync('zci_init_plain_');
        try {
          expect(
            await init().run(['--profile', 'kernel', '--dir', plain.path]),
            0,
          );
          expect(
            File(p.join(plain.path, 'hooks/pre_commit.sh')).readAsStringSync(),
            isNot(contains('zorphy')),
          );
        } finally {
          plain.deleteSync(recursive: true);
        }
      },
    );

    test('pre_push does not forward git remote/url args', () async {
      expect(await scaffold('kernel'), 0);
      final hook = read('hooks/pre_push.sh');
      expect(hook, contains('exec sh scripts/local_ci.sh'));
      expect(hook, isNot(contains(r'"$@')));
    });
  });

  test('scaffolded shell scripts are executable on POSIX', () async {
    expect(
      Platform.isWindows,
      isFalse,
      reason: 'the executable bit is a POSIX property',
    );
    expect(await scaffold('kernel'), 0);

    for (final path in <String>[
      'scripts/local_ci.sh',
      'scripts/zci_engine.sh',
      'scripts/install_hooks.sh',
      'hooks/pre_commit.sh',
      'hooks/pre_push.sh',
    ]) {
      final mode = File(p.join(target.path, path)).statSync().mode;
      expect(
        (mode & 0x49) == 0x49,
        isTrue,
        reason: '$path is not executable',
      ); // 0x49 == 0o111: u/g/o execute bits
    }
  });
}
