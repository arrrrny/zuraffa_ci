/// Tests for `train_runner.dart` — the fleet train's side effects, injected.
///
/// Every git command, script run, publish and registry read in these tests is a
/// fake: the train's *decisions* are what is under test, and a real publish
/// cannot be part of a unit test.
library;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/train_plan.dart';
import 'package:zuraffa_ci/src/train_runner.dart';

/// A `TrainIo` that records what the runner asked for and answers from maps.
class FakeIo implements TrainIo {
  final List<String> calls = <String>[];

  /// repo → branch.
  Map<String, String> branches = <String, String>{};

  /// repo → porcelain lines.
  Map<String, List<String>> dirty = <String, List<String>>{};

  /// repo → whether the pull fast-forwards.
  Map<String, bool> pullable = <String, bool>{};

  /// repo → whether `v<version>` is on the remote.
  Map<String, bool> tagsOnRemote = <String, bool>{};

  /// repo → whether the remote accepts the tag push.
  Map<String, bool> tagPushes = <String, bool>{};

  /// `repo/script` → exit code.
  Map<String, int> scripts = <String, int>{};

  /// dir → queued publish results, last one repeats.
  Map<String, List<PublishAttempt>> publishes =
      <String, List<PublishAttempt>>{};

  /// path → what was written.
  final Map<String, String> written = <String, String>{};

  @override
  Future<String> branch(String repo) async {
    calls.add('branch:$repo');
    return branches[repo] ?? 'master';
  }

  @override
  Future<List<String>> dirtyPaths(String repo) async {
    calls.add('dirty:$repo');
    return dirty[repo] ?? const <String>[];
  }

  @override
  Future<bool> pull(String repo, String branch) async {
    calls.add('pull:$repo');
    return pullable[repo] ?? true;
  }

  @override
  Future<void> commit(String repo, String message) async {
    calls.add('commit:$repo:$message');
  }

  @override
  Future<void> push(String repo) async {
    calls.add('push:$repo');
  }

  @override
  Future<void> writeTag(String repo, String tag) async {
    calls.add('tag:$repo:$tag');
  }

  @override
  Future<bool> pushTag(String repo, String tag) async {
    calls.add('push-tag:$repo:$tag');
    return tagPushes[repo] ?? true;
  }

  @override
  Future<bool> tagOnRemote(String repo, String tag) async {
    calls.add('tag-remote:$repo:$tag');
    return tagsOnRemote[repo] ?? true;
  }

  @override
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  ) async {
    calls.add('script:$repo:$script:${args.join(' ')}');
    return scripts['$repo/$script'] ?? 0;
  }

  @override
  Future<PublishAttempt> publish(String dir, String log) async {
    calls.add('publish:$dir');
    final queue = publishes[dir];
    if (queue == null || queue.isEmpty) {
      return const PublishAttempt(exitCode: 0);
    }
    return queue.length == 1 ? queue.first : queue.removeAt(0);
  }

  @override
  Future<void> writeFile(String path, String content) async {
    calls.add('write:$path');
    written[path] = content;
  }
}

/// A registry whose answers can lag, to prove the resolvability wait.
class FakeRegistry implements TrainRegistry {
  FakeRegistry({
    Map<String, Set<String>>? data,
    this.lag = 0,
    this.pending = const {},
  }) : data = data ?? <String, Set<String>>{};

  final Map<String, Set<String>> data;

  /// Polls answered from [before] before [data] is visible.
  final int lag;
  final Map<String, Set<String>> pending;
  final Map<String, Set<String>> before = <String, Set<String>>{};
  int polls = 0;

  @override
  Future<Set<String>> versions(String package) async {
    polls++;
    if (lag > 0 && polls <= lag) {
      return before[package] ?? const <String>{};
    }
    return data[package] ?? const <String>{};
  }
}

/// The fleet fixture builder: one pubspec per repo, plus a git checkout.
FakeFs fleet(Map<String, String> pubspecs) => FakeFs(<String, String>{
  for (final entry in pubspecs.entries)
    if (entry.key.endsWith('pubspec.yaml')) '/ws/${entry.key}': entry.value,
  for (final entry in pubspecs.entries)
    if (entry.key.endsWith('pubspec.yaml'))
      '/ws/${entry.key.split('/').first}/.git/HEAD': 'ref\n',
});

TrainRunner runner(
  FakeFs fs,
  FakeIo io,
  TrainRegistry registry, {
  String logDir = '/logs',
  bool resume = false,
  bool dryRun = false,
  List<String> only = const <String>[],
  bool skip = false,
  List<String>? emitted,
  int resolveAttempts = 5,
  Pause? pause,
}) {
  return TrainRunner(
    fs: fs,
    io: io,
    registry: registry,
    roots: <String>['/ws'],
    logDir: logDir,
    versionFor: const <String, String>{},
    resume: resume,
    dryRun: dryRun,
    only: only,
    skip: skip,
    now: () => DateTime.utc(2026, 12, 18, 9),
    pause: pause ?? (_) async {},
    emit: (line) => emitted?.add(line),
    resolveAttempts: resolveAttempts,
  );
}

void main() {
  group('U15 dirt', () {
    test('untracked files and .dart_tool are not dirt', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[
          '?? notes.md',
          ' M .dart_tool/package_config.json',
        ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
      expect(
        io.calls,
        isNot(
          contains(
            'commit:/ws/zuraffa_core:'
            'chore(release): pending version files',
          ),
        ),
      );
    });

    test('version-only dirt is committed before the bump', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[
          ' M pubspec.yaml',
          ' M CHANGELOG.md',
        ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
      expect(
        io.calls,
        contains(
          'commit:/ws/zuraffa_core:chore(release): pending version files',
        ),
      );
    });

    test('other dirt skips the repo and names it', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[
          ' M pubspec.yaml',
          ' M lib/src/cache.dart',
        ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      final record = summary.records.single;
      expect(record.outcome, StopOutcome.skipped);
      expect(record.detail, contains('lib/src/cache.dart'));
      expect(io.calls, isNot(contains('pull:/ws/zuraffa_core')));
    });

    test(
      'a nested fixture pubspec is foreign dirt, not a train version file',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });
        final io = FakeIo()
          ..dirty['/ws/zuraffa_core'] = <String>[' M example/pubspec.yaml'];

        final summary = await runner(fs, io, FakeRegistry()).run();

        final record = summary.records.single;
        expect(record.outcome, StopOutcome.skipped);
        expect(record.detail, contains('example/pubspec.yaml'));
        expect(
          io.calls,
          isNot(
            contains(
              'commit:/ws/zuraffa_core:chore(release): pending version files',
            ),
          ),
        );
      },
    );

    test('a branch that is not master or main skips the repo', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..branches['/ws/zuraffa_core'] = 'feat/x';

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.skipped);
      expect(summary.records.single.detail, contains('feat/x'));
    });
  });

  group('U16 registry dedupe', () {
    test(
      'a version already on the registry is skipped, not republished',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });
        final io = FakeIo();
        final registry = FakeRegistry(
          data: <String, Set<String>>{
            'zuraffa_core': <String>{'8.0.0-dev.50'},
          },
        );

        final summary = await runner(fs, io, registry).run();

        expect(summary.records.single.outcome, StopOutcome.skipped);
        expect(
          summary.records.single.detail,
          contains('already on the registry'),
        );
        expect(io.calls, isNot(contains('publish:/ws/zuraffa_core')));
      },
    );
  });

  group('U17 resolvability wait', () {
    test('a dependent repo waits until the earlier version resolves', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa_codegen/pubspec.yaml': '''
name: zuraffa_codegen
version: 8.0.0-dev.50
dependencies:
  zuraffa_core: ^8.0.0-dev.50
''',
      });
      final io = FakeIo();
      // The registry answers only after four polls: the codegen publish must
      // wait rather than fail on a stale solve.
      final registry = FakeRegistry(lag: 4)
        ..data['zuraffa_core'] = <String>{'8.0.0-dev.50'};
      final pauses = <Duration>[];

      final summary = await runner(
        fs,
        io,
        registry,
        pause: (duration) async => pauses.add(duration),
      ).run();

      expect(summary.records.map((record) => record.outcome), <StopOutcome>[
        StopOutcome.ok,
        StopOutcome.ok,
      ]);
      final corePublish = io.calls.indexOf('publish:/ws/zuraffa_core');
      final codegenPublish = io.calls.indexOf('publish:/ws/zuraffa_codegen');
      expect(corePublish, lessThan(codegenPublish));
      expect(pauses.length, greaterThanOrEqualTo(1));
    });

    test(
      'a dependency that never resolves is named when the publish fails',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          'zuraffa_codegen/pubspec.yaml': '''
name: zuraffa_codegen
version: 8.0.0-dev.50
dependencies:
  zuraffa_core: ^8.0.0-dev.50
''',
        });
        final io = FakeIo()
          ..publishes['/ws/zuraffa_codegen'] = <PublishAttempt>[
            const PublishAttempt(exitCode: 1),
          ];
        final emitted = <String>[];

        final summary = await runner(
          fs,
          io,
          FakeRegistry(),
          emitted: emitted,
        ).run();

        final codegen = summary.records.last;
        expect(codegen.outcome, StopOutcome.failed);
        expect(codegen.detail, contains('unresolved dependency'));
        expect(codegen.detail, contains('zuraffa_core 8.0.0-dev.50'));
        expect(
          emitted.join('\n'),
          contains('gave up waiting for zuraffa_core 8.0.0-dev.50'),
        );
      },
    );
  });

  group('U18 workspace rounds', () {
    test('members publish in rounds while a round makes progress', () async {
      final fs = fleet(<String, String>{
        'zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml': '''
name: zuraffa_tesseract
version: 8.0.0-dev.50
dependencies:
  zuraffa_tesseract_ffi: ^8.0.0-dev.50
''',
        'zuraffa_tesseract/packages/zuraffa_tesseract_ffi/pubspec.yaml': '''
name: zuraffa_tesseract_ffi
version: 8.0.0-dev.50
''',
      });
      final io = FakeIo()
        // The first round fails on a stale solve, the second succeeds: a
        // round that makes progress is retried, a stuck round is not.
        ..publishes['/ws/zuraffa_tesseract/packages/zuraffa_tesseract'] =
            <PublishAttempt>[
              const PublishAttempt(exitCode: 1),
              const PublishAttempt(exitCode: 0),
            ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
      final publishes = io.calls
          .where((call) => call.startsWith('publish:'))
          .toList();
      expect(publishes.length, 3);
    });

    test('already exists counts as success', () async {
      final fs = fleet(<String, String>{
        'zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml':
            'name: zuraffa_tesseract\nversion: 8.0.0-dev.50\n',
        'zuraffa_tesseract/packages/zuraffa_tesseract_ffi/pubspec.yaml':
            'name: zuraffa_tesseract_ffi\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..publishes['/ws/zuraffa_tesseract/packages/zuraffa_tesseract_ffi'] =
            <PublishAttempt>[
              const PublishAttempt(exitCode: 1, alreadyExists: true),
            ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
    });

    test('a member already on the registry is not republished', () async {
      final fs = fleet(<String, String>{
        'zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml':
            'name: zuraffa_tesseract\nversion: 8.0.0-dev.50\n',
        'zuraffa_tesseract/packages/zuraffa_tesseract_ffi/pubspec.yaml':
            'name: zuraffa_tesseract_ffi\nversion: 8.0.0-dev.50\n',
      });
      final registry = FakeRegistry(
        data: <String, Set<String>>{
          'zuraffa_tesseract_ffi': <String>{'8.0.0-dev.50'},
        },
      );

      final summary = await runner(fs, FakeIo(), registry).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
    });
  });

  group('U19 tag assertion', () {
    test('the tag is pushed before the remote assertion', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
      final pushed = io.calls.indexOf(
        'push-tag:/ws/zuraffa_core:v8.0.0-dev.50',
      );
      final asserted = io.calls.indexOf(
        'tag-remote:/ws/zuraffa_core:v8.0.0-dev.50',
      );
      expect(pushed, greaterThanOrEqualTo(0));
      expect(asserted, greaterThan(pushed));
    });

    test('a rejected tag push fails the repo even when the tag is on the '
        'remote', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..tagPushes['/ws/zuraffa_core'] = false;

      final summary = await runner(fs, io, FakeRegistry()).run();

      final record = summary.records.single;
      expect(record.outcome, StopOutcome.failed);
      expect(record.detail, contains('tag'));
    });

    test('a missing tag fails that repo and only that repo', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..tagsOnRemote['/ws/zuraffa_core'] = false;

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.first.outcome, StopOutcome.failed);
      expect(summary.records.first.detail, contains('tag'));
      expect(summary.records.last.outcome, StopOutcome.ok);
    });
  });

  group('U20 summary and resume', () {
    test('the summary records each repo and is written as TSV', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();

      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.ok, 2);
      expect(io.written[p.join('/logs', 'summary.tsv')], isNotNull);
      final rows = io.written[p.join('/logs', 'summary.tsv')]!.trim().split(
        '\n',
      );
      expect(rows.length, 2);
      expect(rows.first, startsWith('2026-12-18T09:00:00Z\t'));
    });

    test('--resume skips the repos already ok in the summary', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();

      final summary = await runner(fs, io, FakeRegistry(), resume: true).run(
        summaryText: '2026-12-18T08:00:00Z\tzuraffa_core\tok\t8.0.0-dev.50\n',
      );

      expect(summary.records.first.outcome, StopOutcome.skipped);
      expect(summary.records.first.detail, contains('--resume'));
      expect(summary.records.last.outcome, StopOutcome.ok);
      expect(io.calls, isNot(contains('pull:/ws/zuraffa_core')));
    });

    test('--resume keeps the ok rows it resumed from in the summary', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();
      const previous = '2026-12-18T08:00:00Z\tzuraffa_core\tok\t8.0.0-dev.50\n';

      await runner(
        fs,
        io,
        FakeRegistry(),
        resume: true,
      ).run(summaryText: previous);

      final rows = io.written[p.join('/logs', 'summary.tsv')]!.trim().split(
        '\n',
      );
      expect(
        rows,
        contains('2026-12-18T08:00:00Z\tzuraffa_core\tok\t8.0.0-dev.50'),
      );
      expect(rows.length, 2);
    });
  });

  group('U21 preview', () {
    test('a dry run writes, commits and publishes nothing', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();
      final lines = <String>[];

      final summary = await runner(
        fs,
        io,
        FakeRegistry(),
        dryRun: true,
        emitted: lines,
      ).run(fleetVersion: '8.0.0-dev.51');

      expect(summary.records, isEmpty);
      expect(io.calls, isEmpty);
      expect(lines.join('\n'), contains('would: zuraffa_core -> 8.0.0-dev.51'));
    });
  });

  group('A3 acceptance', () {
    test('a three-repo train publishes in order, skips the published one and '
        'asserts a tag per repo', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa_codegen/pubspec.yaml': '''
name: zuraffa_codegen
version: 8.0.0-dev.50
dependencies:
  zuraffa_core: ^8.0.0-dev.50
''',
        'zuraffa_ui/pubspec.yaml': 'name: zuraffa_ui\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();
      final registry = FakeRegistry(
        data: <String, Set<String>>{
          'zuraffa_ui': <String>{'8.0.0-dev.50'},
        },
      );
      final lines = <String>[];

      final summary = await runner(fs, io, registry, emitted: lines).run();

      expect(summary.records.map((record) => record.repo), <String>[
        'zuraffa_core',
        'zuraffa_codegen',
        'zuraffa_ui',
      ]);
      expect(summary.records.map((record) => record.outcome), <StopOutcome>[
        StopOutcome.ok,
        StopOutcome.ok,
        StopOutcome.skipped,
      ]);
      expect(
        io.calls.where((call) => call.startsWith('tag:')).toList(),
        <String>[
          'tag:/ws/zuraffa_core:v8.0.0-dev.50',
          'tag:/ws/zuraffa_codegen:v8.0.0-dev.50',
        ],
      );
      expect(lines.join('\n'), contains('ok=2 failed=0 skipped=1'));
    });
  });

  group('U22 publish log', () {
    test('already-exists is read from this attempt only', () {
      final dir = Directory.systemTemp.createTempSync('train_publish_log');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File(p.join(dir.path, 'publish.log'))
        ..writeAsStringSync('Package already exists on the registry\n');
      final offset = log.lengthSync();
      log.writeAsStringSync(
        'Upload failed: stale dependency\n',
        mode: FileMode.append,
      );

      expect(alreadyExistsSince(log.path, offset), isFalse);

      log.writeAsStringSync(
        'Error: package already exists\n',
        mode: FileMode.append,
      );

      expect(alreadyExistsSince(log.path, offset), isTrue);
      expect(alreadyExistsSince(log.path, log.lengthSync()), isFalse);
    });
  });

  group('the command', () {
    FakeFs oneRepo() => fleet(<String, String>{
      'zuraffa_core/pubspec.yaml':
          'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
    });

    test('a malformed --version-for is a usage error', () async {
      final code = await runTrainCommand(
        <String>['--version-for', 'zuraffa_core'],
        fs: oneRepo(),
        emit: (_) {},
      );

      expect(code, 2);
    });

    test('--help prints the usage', () async {
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>['--help'],
        fs: oneRepo(),
        emit: lines.add,
      );

      expect(code, 0);
      expect(lines.join('\n'), contains('--version-for'));
    });

    test('--list names every repo, its kind and the left-out ones', () async {
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>['--list', '--root', '/ws'],
        fs: FakeFs(<String, String>{
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/ws/zuraffa_core/.git/HEAD': 'ref\n',
          '/ws/zorphy/pubspec.yaml': 'name: zorphy\nversion: 3.9.5\n',
        }),
        emit: lines.add,
      );

      expect(code, 0);
      final text = lines.join('\n');
      expect(text, contains('zuraffa_core'));
      expect(text, contains('8.0.0-dev.50'));
      expect(text, contains('left out: zorphy'));
    });

    test('a dry run exits 0 and writes nothing', () async {
      final dir = Directory.systemTemp.createTempSync('train_cmd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final io = FakeIo();
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>[
          '--root',
          '/ws',
          '--log-dir',
          dir.path,
          '--version',
          '8.0.0-dev.51',
          '--dry-run',
        ],
        fs: oneRepo(),
        io: io,
        registry: FakeRegistry(),
        emit: lines.add,
      );

      expect(code, 0);
      expect(io.calls, isEmpty);
      expect(lines.join('\n'), contains('would: zuraffa_core -> 8.0.0-dev.51'));
    });

    test('a dry run does not create the log directory', () async {
      final dir = Directory.systemTemp.createTempSync('train_cmd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final logDir = p.join(dir.path, 'logs');

      final code = await runTrainCommand(
        <String>['--root', '/ws', '--log-dir', logDir, '--dry-run'],
        fs: oneRepo(),
        io: FakeIo(),
        registry: FakeRegistry(),
        emit: (_) {},
      );

      expect(code, 0);
      expect(Directory(logDir).existsSync(), isFalse);
    });

    test('a failed repo exits 1', () async {
      final dir = Directory.systemTemp.createTempSync('train_cmd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final io = FakeIo()..tagsOnRemote['/ws/zuraffa_core'] = false;

      final code = await runTrainCommand(
        <String>['--root', '/ws', '--log-dir', dir.path],
        fs: oneRepo(),
        io: io,
        registry: FakeRegistry(),
        emit: (_) {},
      );

      expect(code, 1);
    });
  });
  group('HostedTrainRegistry', () {
    HostedTrainRegistry over(MockClient client) =>
        HostedTrainRegistry(base: 'https://pub.example', client: client);

    test('reads the version list a registry serves', () async {
      final registry = over(
        MockClient((request) async {
          expect(request.url.path, '/api/packages/zuraffa_core');
          return http.Response(
            '{"versions":[{"version":"1.0.0"},{"version":"2.0.0"}]}',
            200,
          );
        }),
      );

      expect(await registry.versions('zuraffa_core'), <String>{
        '1.0.0',
        '2.0.0',
      });
    });

    test(
      'a missing package, a wrong shape and a bad body all read as empty',
      () async {
        final notFound = over(
          MockClient((_) async => http.Response('{}', 404)),
        );
        expect(await notFound.versions('x'), isEmpty);

        final notAMap = over(MockClient((_) async => http.Response('[]', 200)));
        expect(await notAMap.versions('x'), isEmpty);

        final versionsNotAList = over(
          MockClient((_) async => http.Response('{"versions":{}}', 200)),
        );
        expect(await versionsNotAList.versions('x'), isEmpty);

        final entriesNotMaps = over(
          MockClient((_) async => http.Response('{"versions":["1.0.0"]}', 200)),
        );
        expect(await entriesNotMaps.versions('x'), isEmpty);

        final badJson = over(
          MockClient((_) async => http.Response('not json', 200)),
        );
        expect(await badJson.versions('x'), isEmpty);
      },
    );

    test('a registry that cannot be reached answers nothing', () async {
      final unreachable = over(
        MockClient((_) async => throw const SocketException('down')),
      );

      expect(await unreachable.versions('x'), isEmpty);
    });
  });
  group('LocalTrainIo', () {
    test('drives a real checkout, its commit, its tag and its remote', () async {
      final root = Directory.systemTemp.createTempSync('train_io');
      addTearDown(() => root.deleteSync(recursive: true));
      final remote = p.join(root.path, 'remote.git');
      final repo = p.join(root.path, 'repo');

      void git(List<String> args) {
        final result = Process.runSync('git', <String>['-C', repo, ...args]);
        if (result.exitCode != 0) {
          throw StateError('git ${args.join(' ')}: ${result.stderr}');
        }
      }

      Process.runSync('git', <String>['init', '--bare', '-q', remote]);
      Directory(repo).createSync();
      git(<String>['init', '-q', '-b', 'master']);
      git(<String>['config', 'user.email', 'test@example.com']);
      git(<String>['config', 'user.name', 'test']);
      File(p.join(repo, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      git(<String>['add', '-A']);
      git(<String>['commit', '-qm', 'init']);
      git(<String>['remote', 'add', 'origin', remote]);
      git(<String>['push', '-q', '-u', 'origin', 'master']);

      const io = LocalTrainIo();

      expect(await io.branch(repo), 'master');
      expect(await io.dirtyPaths(repo), isEmpty);
      expect(await io.pull(repo, 'master'), isTrue);

      File(p.join(repo, 'notes.txt')).writeAsStringSync('wip\n');
      expect((await io.dirtyPaths(repo)).join(' '), contains('notes.txt'));

      await io.writeFile(
        p.join(repo, 'pubspec.yaml'),
        'name: x\nversion: 1.0.0\n',
      );
      await io.commit(repo, 'chore(release): 1.0.0');
      // `commit -a` stages the tracked bump and leaves the untracked note alone.
      expect(
        (await io.dirtyPaths(repo)).join(' '),
        isNot(contains('pubspec.yaml')),
      );

      final script = p.join(repo, 'run.sh');
      File(script).writeAsStringSync('#!/bin/sh\nexit 0\n');
      Process.runSync('chmod', <String>['+x', script]);
      final log = p.join(root.path, 'step.log');
      expect(await io.runScript(repo, 'run.sh', <String>[], log), 0);
      expect(await io.runScript(repo, 'absent.sh', <String>[], log), isNot(0));

      await io.push(repo);
      await io.writeTag(repo, 'v1.0.0');
      expect(await io.tagOnRemote(repo, 'v1.0.0'), isFalse);
      git(<String>['push', '-q', 'origin', 'v1.0.0']);
      expect(await io.tagOnRemote(repo, 'v1.0.0'), isTrue);
    });
  });
}

/// The in-memory filesystem the plan tests also use.
class FakeFs implements TrainFs {
  FakeFs(this.files, {this.dirs = const <String>{}});

  final Map<String, String> files;
  final Set<String> dirs;

  @override
  bool fileExists(String path) => files.containsKey(path);

  @override
  bool directoryExists(String path) =>
      dirs.contains(path) || files.keys.any((key) => key.startsWith('$path/'));

  @override
  String readFile(String path) =>
      files[path] ?? (throw StateError('no such file: $path'));

  @override
  bool isExecutable(String path) => false;

  @override
  List<String> listDirectory(String dir) {
    final names = <String>{};
    for (final key in files.keys) {
      if (!key.startsWith('$dir/')) continue;
      final rest = key.substring(dir.length + 1);
      final cut = rest.indexOf('/');
      names.add(cut < 0 ? rest : rest.substring(0, cut));
    }
    return names.toList()..sort();
  }
}
