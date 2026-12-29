/// Tests for `train_runner.dart` — the fleet train's side effects, injected.
///
/// Every git command, script run, publish and registry read in these tests is a
/// fake: the train's *decisions* are what is under test, and a real publish
/// cannot be part of a unit test.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/train_plan.dart';
import 'package:zuraffa_ci/src/train_runner.dart';

/// A `stderr` that only records, so a usage error's message can be asserted.
class _CapturedStderr implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('test capture carries writes only');
}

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

  /// repo → whether moving a tag the remote already carries succeeds.
  Map<String, bool> forceTagPushes = <String, bool>{};

  /// `repo/script` → exit code.
  Map<String, int> scripts = <String, int>{};

  /// dir → queued publish results, last one repeats.
  Map<String, List<PublishAttempt>> publishes =
      <String, List<PublishAttempt>>{};

  /// path → what was written.
  final Map<String, String> written = <String, String>{};

  /// When set, [commit] throws a [ProcessException] carrying git's
  /// `nothing to commit` when the repo has no uncommitted change — the
  /// clean-tree double commit the train used to hit right after publishing.
  bool failCommitWhenClean = false;

  /// repo → files a publish writes, to model a post-publish `pubspec.lock`
  /// refresh; each path joins the repo's pending changes.
  final Map<String, List<String>> publishWrites = <String, List<String>>{};

  /// repo → uncommitted porcelain lines, seeded from [dirty] and extended by
  /// [writeFile] and [publish]; [commit] consumes them. Models the work tree
  /// so a clean-after-publish tree is distinguishable from a dirty one.
  final Map<String, List<String>> _work = <String, List<String>>{};

  List<String> _workFor(String repo) => _work.putIfAbsent(
    repo,
    () => List<String>.of(dirty[repo] ?? const <String>[]),
  );

  /// The repo directory [path] sits under — the longest `[dirty]` key it is
  /// beneath — or null when it is outside every repo.
  String? _repoFor(String path) {
    String? best;
    for (final repo in dirty.keys) {
      if (path.startsWith('$repo/') &&
          (best == null || repo.length > best.length)) {
        best = repo;
      }
    }
    return best;
  }

  /// Calls that throw a [ProcessException], as `commit:<repo>`,
  /// `push:<repo>` or `tag:<repo>`.
  final Set<String> failures = <String>{};

  void _failIfAsked(String call) {
    if (failures.contains(call)) {
      throw ProcessException(
        'git',
        <String>[call.split(':').first],
        'stderr for $call',
        1,
      );
    }
  }

  @override
  Future<String> branch(String repo) async {
    calls.add('branch:$repo');
    return branches[repo] ?? 'master';
  }

  @override
  Future<List<String>> dirtyPaths(String repo) async {
    calls.add('dirty:$repo');
    return List<String>.of(_workFor(repo));
  }

  @override
  Future<bool> pull(String repo, String branch) async {
    calls.add('pull:$repo');
    return pullable[repo] ?? true;
  }

  @override
  Future<void> commit(String repo, String message) async {
    calls.add('commit:$repo:$message');
    _failIfAsked('commit:$repo');
    if (failCommitWhenClean && _workFor(repo).isEmpty) {
      throw ProcessException(
        'git',
        <String>['commit', '-qam'],
        'nothing to commit, working tree clean',
        1,
      );
    }
    _workFor(repo).clear();
  }

  @override
  Future<void> push(String repo) async {
    calls.add('push:$repo');
    _failIfAsked('push:$repo');
  }

  @override
  Future<void> writeTag(String repo, String tag) async {
    calls.add('tag:$repo:$tag');
    _failIfAsked('tag:$repo');
  }

  @override
  Future<bool> forcePushTag(String repo, String tag) async {
    calls.add('force-tag:$repo:$tag');
    return forceTagPushes[repo] ?? false;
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

  /// dir → whether publish was asked to skip the format gate (--skip).
  final Map<String, bool> publishSkipGates = <String, bool>{};

  @override
  Future<PublishAttempt> publish(
    String dir,
    String log, {
    bool skipGates = false,
  }) async {
    calls.add('publish:$dir');
    publishSkipGates[dir] = skipGates;
    final queue = publishes[dir];
    final attempt = queue == null || queue.isEmpty
        ? const PublishAttempt(exitCode: 0)
        : queue.length == 1
        ? queue.first
        : queue.removeAt(0);
    for (final path in publishWrites[dir] ?? const <String>[]) {
      final repo = _repoFor(path);
      if (repo != null) {
        _workFor(repo).add(' M $path');
      }
    }
    return attempt;
  }

  @override
  Future<void> writeFile(String path, String content) async {
    calls.add('write:$path');
    written[path] = content;
    final repo = _repoFor(path);
    if (repo != null) {
      _workFor(repo).add(' M $path');
    }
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

  @override
  void close() {}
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
    test('untracked non-ignored files are dirt; .dart_tool output is not', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa_ui/pubspec.yaml': 'name: zuraffa_ui\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[
          '?? notes.md',
          '?? .dart_tool/package_config.json',
        ]
        ..dirty['/ws/zuraffa_ui'] = <String>[
          '?? .dart_tool/package_config.json',
        ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      final core = summary.records.firstWhere((r) => r.repo == 'zuraffa_core');
      final ui = summary.records.firstWhere((r) => r.repo == 'zuraffa_ui');
      // An untracked non-ignored file blocks publishing (issue #296)...
      expect(core.outcome, StopOutcome.skipped);
      expect(core.detail, contains('notes.md'));
      expect(io.calls, isNot(contains('publish:/ws/zuraffa_core')));
      // ...while an untracked file inside .dart_tool is build output, not dirt.
      expect(ui.outcome, StopOutcome.ok);
      expect(io.calls, contains('publish:/ws/zuraffa_ui'));
    });

    test(
      'a repo with an untracked lib/stray.dart is skipped, not published',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });
        final io = FakeIo()
          ..dirty['/ws/zuraffa_core'] = <String>['?? lib/stray.dart'];

        final summary = await runner(fs, io, FakeRegistry()).run();

        final record = summary.records.single;
        expect(record.outcome, StopOutcome.skipped);
        expect(record.detail, contains('lib/stray.dart'));
        expect(io.calls, isNot(contains('publish:/ws/zuraffa_core')));
      },
    );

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

    test('the final poll attempt does not sleep', () async {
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
      final pauses = <Duration>[];

      await runner(
        fs,
        FakeIo(),
        FakeRegistry(),
        pause: (duration) async => pauses.add(duration),
      ).run();

      // Five polls, a pause only between them: after the last failed poll the
      // dependency is given up on, so there is nothing left to wait for.
      expect(pauses.length, 4);
    });

    for (final shape in <String, String>{
      '2-space indentation': 'dependencies:\n  zuraffa_core: ^8.0.0-dev.50\n',
      '4-space indentation': 'dependencies:\n    zuraffa_core: ^8.0.0-dev.50\n',
      'a quoted key': 'dependencies:\n  "zuraffa_core": ^8.0.0-dev.50\n',
      'comments around the entry':
          'dependencies:\n'
          '# the core package\n'
          '  zuraffa_core: ^8.0.0-dev.50  # runtime\n',
      'a dev dependency': 'dev_dependencies:\n  zuraffa_core: ^8.0.0-dev.50\n',
      'a dependency override':
          'dependency_overrides:\n  zuraffa_core: ^8.0.0-dev.50\n',
    }.entries) {
      test('a pubspec with ${shape.key} names its dependency', () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          'zuraffa_codegen/pubspec.yaml':
              'name: zuraffa_codegen\nversion: 8.0.0-dev.50\n${shape.value}',
        });
        final emitted = <String>[];

        await runner(
          fs,
          FakeIo(),
          FakeRegistry(),
          emitted: emitted,
          resolveAttempts: 1,
        ).run();

        expect(
          emitted.join('\n'),
          contains('gave up waiting for zuraffa_core 8.0.0-dev.50'),
        );
      });
    }

    test(
      'a malformed pubspec declares no dependency instead of crashing',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          'zuraffa_codegen/pubspec.yaml': '''
name: zuraffa_codegen
version: 8.0.0-dev.50
dependencies:
  zuraffa_core: [unclosed
''',
        });
        final emitted = <String>[];

        final summary = await runner(
          fs,
          FakeIo(),
          FakeRegistry(),
          emitted: emitted,
        ).run();

        expect(emitted.join('\n'), isNot(contains('waiting for')));
        expect(summary.records, hasLength(2));
      },
    );

    test('a section that is not a map declares no dependency', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa_codegen/pubspec.yaml': '''
name: zuraffa_codegen
version: 8.0.0-dev.50
dependencies: not-a-map
''',
      });
      final emitted = <String>[];

      await runner(fs, FakeIo(), FakeRegistry(), emitted: emitted).run();

      expect(emitted.join('\n'), isNot(contains('waiting for')));
    });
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

    test('summary.tsv is flushed after repo 1 before repo 2 fails (FileSystemException)', () async {
      final io = _FlakyIo(
        FileSystemException('/ws/zuraffa_core', 'disk on fire'),
      );
      final summary = await runner(_twoRepoFleet(), io, FakeRegistry()).run();
      expect(summary.records.map((r) => r.outcome), contains(StopOutcome.ok));
      expect(
        summary.records.map((r) => r.outcome),
        contains(StopOutcome.failed),
      );
      _expectIncrementalSummary(io);
    });

    test('summary.tsv is flushed after repo 1 before repo 2 fails (TimeoutException)', () async {
      final io = _FlakyIo(TimeoutException('train killed'));
      final summary = await runner(_twoRepoFleet(), io, FakeRegistry()).run();
      expect(summary.records.map((r) => r.outcome), contains(StopOutcome.ok));
      expect(
        summary.records.map((r) => r.outcome),
        contains(StopOutcome.failed),
      );
      _expectIncrementalSummary(io);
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
    test('already-exists is read from this attempt only', () async {
      final dir = Directory.systemTemp.createTempSync('train_publish_log');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File(p.join(dir.path, 'publish.log'))
        ..writeAsStringSync('Package already exists on the registry\n');
      final offset = log.lengthSync();
      log.writeAsStringSync(
        'Upload failed: stale dependency\n',
        mode: FileMode.append,
      );

      expect(await alreadyExistsSince(log.path, offset), isFalse);

      log.writeAsStringSync(
        'Version 1.0.0 of package foo already exists.\n',
        mode: FileMode.append,
      );

      expect(await alreadyExistsSince(log.path, offset), isTrue);
      expect(await alreadyExistsSince(log.path, log.lengthSync()), isFalse);
    });

    test('a marker before the offset is never read', () async {
      final dir = Directory.systemTemp.createTempSync('train_publish_log');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File(p.join(dir.path, 'publish.log'))
        ..writeAsStringSync('${'x' * 100000}already exists\n');
      final offset = log.lengthSync();
      log.writeAsStringSync('failed\n', mode: FileMode.append);

      expect(await alreadyExistsSince(log.path, offset), isFalse);

      log.writeAsStringSync(
        'Version 1.0.0 of package foo already exists.\n',
        mode: FileMode.append,
      );

      expect(await alreadyExistsSince(log.path, offset), isTrue);
    });

    test('a local tag collision is not a registry duplicate', () async {
      final dir = Directory.systemTemp.createTempSync('train_tag_collision');
      addTearDown(() => dir.deleteSync(recursive: true));
      Future<bool> matches(String tail) async {
        final log = File(p.join(dir.path, 'publish.log'))
          ..writeAsStringSync(tail);
        return alreadyExistsSince(log.path, 0);
      }

      expect(
        await matches('error: tag v1.5.12 already exists locally\n'),
        isFalse,
      );
      expect(
        await matches('error: tag v1.5.12 already exists on origin\n'),
        isFalse,
      );
      expect(await matches('fatal: path already exists\n'), isFalse);
      expect(
        await matches('mkdir: cannot create directory \'/x\': File exists\n'),
        isFalse,
      );
      expect(await matches('Error: package already exists\n'), isFalse);
    });

    test(
      'a genuine pub duplicate version is still an already-exists',
      () async {
        final dir = Directory.systemTemp.createTempSync('train_pub_dup');
        addTearDown(() => dir.deleteSync(recursive: true));
        Future<bool> matches(String tail) async {
          final log = File(p.join(dir.path, 'publish.log'))
            ..writeAsStringSync(tail);
          return alreadyExistsSince(log.path, 0);
        }

        expect(
          await matches('Version 1.0.0 of package foo already exists.\n'),
          isTrue,
        );
        expect(
          await matches('Package already exists on the registry\n'),
          isTrue,
        );
        expect(await matches('already exists on pub.dev\n'), isTrue);
        expect(
          await matches(
            'Package 1.0.0 already exists. Versions are immutable.\n',
          ),
          isTrue,
        );
        expect(
          await matches('already exists. Cannot be overwritten.\n'),
          isTrue,
        );
      },
    );
  });

  group('U24 release script collisions', () {
    test(
      '_scriptRecord fails when release.sh exits 1 on a local tag collision',
      () async {
        final dir = Directory.systemTemp.createTempSync('train_script_log');
        addTearDown(() => dir.deleteSync(recursive: true));
        final fs = _ExecutableFakeFs(<String, String>{
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 1.0.0\n',
          '/ws/zuraffa_core/.git/HEAD': 'ref\n',
          '/ws/zuraffa_core/scripts/release.sh':
              '#!/usr/bin/env bash\n# <environment> production\nexit 0\n',
        });
        final io = _ScriptLogIo(
          logContent: 'error: tag v1.0.0 already exists locally\n',
          exitCode: 1,
        );

        final summary = await runner(
          fs,
          io,
          FakeRegistry(),
          logDir: dir.path,
        ).run();

        expect(summary.records.single.outcome, StopOutcome.failed);
        expect(summary.records.single.detail, contains('release.sh exited 1'));
      },
    );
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
      // The table is fixed-width: a padRight width flipped to a negative
      // leaves the string unpadded and every column after it shifts left.
      final header = lines.first;
      expect(header.indexOf('KIND'), 5 + 32);
      expect(header.indexOf('VERSION'), 5 + 32 + 14);
      final row = lines.firstWhere((line) => line.contains('zuraffa_core'));
      expect(row.indexOf('8.0.0-dev.50'), 5 + 32 + 14);
    });

    test('--help names every option with its exact help', () async {
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>['--help'],
        fs: oneRepo(),
        emit: lines.add,
      );

      expect(code, 0);
      final usage = lines.join('\n');
      for (final help in <String>[
        'The fleet target version, e.g. 8.0.0-dev.51.',
        'A per-repo version, as <repo>=<version>. Repeatable.',
        'Directory holding the checkouts. Default: ~/Developer, ~/releases.',
        'Comma-separated repo name prefixes.',
      ]) {
        expect(usage, contains(help));
      }
    });

    test('the roots default to HOME/Developer and HOME/releases', () async {
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>['--list'],
        fs: FakeFs(<String, String>{
          '/home/u/Developer/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/home/u/Developer/zuraffa_core/.git/HEAD': 'ref\n',
          '/home/u/releases/zorphy/pubspec.yaml':
              'name: zorphy\nversion: 3.9.5\n',
          '/home/u/releases/zorphy/.git/HEAD': 'ref\n',
        }),
        environment: <String, String>{'HOME': '/home/u'},
        emit: lines.add,
      );

      expect(code, 0);
      final text = lines.join('\n');
      expect(text, contains('zuraffa_core'));
      expect(text, contains('zorphy'));
    });

    test(
      'the log directory defaults under HOME/sweep-logs/fleet-train',
      () async {
        final home = Directory.systemTemp.createTempSync('train_home');
        addTearDown(() => home.deleteSync(recursive: true));
        // A mutant that mis-joins the default writes its logs next to the
        // checkout instead: clean that stray up however the run ends.
        addTearDown(() {
          final stray = Directory('sweep-logs');
          if (stray.existsSync()) stray.deleteSync(recursive: true);
        });

        final code = await runTrainCommand(
          <String>['--root', '/ws'],
          fs: oneRepo(),
          io: FakeIo(),
          registry: FakeRegistry(),
          environment: <String, String>{'HOME': home.path},
          emit: (_) {},
        );

        expect(code, 0);
        expect(
          Directory(p.join(home.path, 'sweep-logs', 'fleet-train'))
              .existsSync(),
          isTrue,
        );
      },
    );

    test('a --version-for pair with an empty repo is a usage error', () async {
      final code = await runTrainCommand(
        <String>['--version-for', '=1.0.0', '--dry-run'],
        fs: oneRepo(),
        emit: (_) {},
      );

      expect(code, 2);
    });

    test(
      'a --version-for pair with an empty version is a usage error',
      () async {
        final err = _CapturedStderr();

        final code = await IOOverrides.runZoned(
          () => runTrainCommand(
            <String>['--version-for', 'zuraffa_core=', '--dry-run'],
            fs: oneRepo(),
            emit: (_) {},
          ),
          stderr: () => err,
        );

        expect(code, 2);
        final text = err.buffer.toString();
        expect(text, contains('--version-for expects'));
        expect(text, contains('got "zuraffa_core="'));
        await err.close();
      },
    );

    test('--version-for overrides one repo target', () async {
      final dir = Directory.systemTemp.createTempSync('train_cmd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lines = <String>[];

      final code = await runTrainCommand(
        <String>[
          '--root',
          '/ws',
          '--log-dir',
          dir.path,
          '--version-for',
          'zuraffa_core=9.9.9',
          '--dry-run',
        ],
        fs: oneRepo(),
        io: FakeIo(),
        registry: FakeRegistry(),
        emit: lines.add,
      );

      expect(code, 0);
      expect(lines.join('\n'), contains('would: zuraffa_core -> 9.9.9'));
    });

    test('a parse error names the option on stderr', () async {
      final err = _CapturedStderr();

      final code = await IOOverrides.runZoned(
        () => runTrainCommand(<String>['--nope'], fs: oneRepo(), emit: (_) {}),
        stderr: () => err,
      );

      expect(code, 2);
      final text = err.buffer.toString();
      expect(text, contains('train: '));
      expect(text, contains('nope'));
      // A usage error prints the usage right after the message, so the user
      // sees the accepted options.
      expect(text, contains('--version-for'));
      await err.close();
    });

    test(
      'a malformed --version-for names the expected form on stderr',
      () async {
        final err = _CapturedStderr();

        final code = await IOOverrides.runZoned(
          () => runTrainCommand(
            <String>['--version-for', 'zuraffa_core'],
            fs: oneRepo(),
            emit: (_) {},
          ),
          stderr: () => err,
        );

        expect(code, 2);
        final text = err.buffer.toString();
        expect(text, contains('--version-for expects'));
        expect(text, contains('<repo>=<version>'));
        expect(text, contains('got "zuraffa_core"'));
        // A usage error prints the usage right after the message, so the
        // user sees the accepted options.
        expect(text, contains('--dry-run'));
        await err.close();
      },
    );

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

  group('U18 tag convergence', () {
    test('a rejected tag push is repaired by moving the tag onto the release '
        'commit', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.51\n',
      });
      final io = FakeIo()
        ..tagPushes['/ws/zuraffa_core'] = false
        ..tagsOnRemote['/ws/zuraffa_core'] = true
        ..forceTagPushes['/ws/zuraffa_core'] = true;
      final registry = FakeRegistry();

      final summary = await runner(fs, io, registry).run();

      expect(summary.failed, 0);
      expect(summary.records.single.outcome, StopOutcome.ok);
      expect(summary.records.single.detail, contains('tag moved'));
      expect(io.calls, contains('force-tag:/ws/zuraffa_core:v8.0.0-dev.51'));
    });

    test(
      'a tag that cannot be moved onto the release commit fails the repo',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.51\n',
        });
        final io = FakeIo()
          ..tagPushes['/ws/zuraffa_core'] = false
          ..tagsOnRemote['/ws/zuraffa_core'] = true
          ..forceTagPushes['/ws/zuraffa_core'] = false;
        final registry = FakeRegistry();

        final summary = await runner(fs, io, registry).run();

        expect(summary.failed, 1);
        expect(summary.records.single.detail, contains('rejected'));
      },
    );
  });

  group('the real io', () {
    test('a script\'s stdout and stderr both reach one log, and the sink is '
        'closed once', () async {
      final dir = Directory.systemTemp.createTempSync('train_io');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File(p.join(dir.path, 'noisy.sh'))
        ..writeAsStringSync(
          '#!/bin/bash\n'
          'echo out-line\n'
          'echo err-line >&2\n'
          'exit 7\n',
        );
      File(p.join(dir.path, 'noisy.sh'))
          .writeAsStringSync(script.readAsStringSync());
      Process.runSync('chmod', <String>['+x', script.path]);
      final log = p.join(dir.path, 'run.log');

      // Before the fix, `stdout.pipe(sink)` closed the sink, the stderr pipe
      // threw and the finally-flush threw `FileSystemException: File closed`
      // — which killed a 31-repo train after its first publish.
      final code = await LocalTrainIo().runScript(
        dir.path,
        'noisy.sh',
        const <String>[],
        log,
      );

      expect(code, 7);
      final text = File(log).readAsStringSync();
      expect(text, contains('out-line'));
      expect(text, contains('err-line'));
    });

    test('a second run appends instead of truncating the shared log', () async {
      final dir = Directory.systemTemp.createTempSync('train_io_append');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File(p.join(dir.path, 'once.sh'))
        ..writeAsStringSync('#!/bin/bash\necho once\n');
      Process.runSync('chmod', <String>['+x', script.path]);
      final log = p.join(dir.path, 'run.log');
      final io = LocalTrainIo();

      await io.runScript(dir.path, 'once.sh', const <String>[], log);
      await io.runScript(dir.path, 'once.sh', const <String>[], log);

      expect(File(log).readAsStringSync().trim().split('\n'), <String>[
        'once',
        'once',
      ]);
    });
  });

  group('clean checkout publish', () {
    /// A real git checkout with one commit containing a pubspec and lib/;
    /// [untracked] paths stay uncommitted — the leak vectors a clean publish
    /// must not carry into the clone.
    Future<Directory> gitRepo(
      String prefix, {
      List<String> untracked = const <String>[],
    }) async {
      final dir = Directory.systemTemp.createTempSync(prefix);
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: dir.path,
        );
        if (result.exitCode != 0) {
          throw StateError('git ${args.join(' ')}: ${result.stderr}');
        }
      }

      await git(['init', '-q', '-b', 'master']);
      await git(['config', 'user.email', 'test@example.com']);
      await git(['config', 'user.name', 'test']);
      File(p.join(dir.path, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: pkg\nversion: 1.0.0\n');
      File(p.join(dir.path, 'lib', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      await git(['add', '.']);
      await git(['commit', '-qm', 'base']);
      for (final path in untracked) {
        File(p.join(dir.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync('stray\n');
      }
      return dir;
    }

    /// A git checkout whose publishable package lives in `packages/<member>/` —
    /// a subdirectory with no `.git` of its own, like a federated member; the
    /// repo root carries untracked leak vectors a clean publish must not carry.
    Future<Directory> gitRepoWithSubdirMember(
      String prefix,
      String member,
    ) async {
      final dir = Directory.systemTemp.createTempSync(prefix);
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: dir.path,
        );
        if (result.exitCode != 0) {
          throw StateError('git ${args.join(' ')}: ${result.stderr}');
        }
      }

      await git(['init', '-q', '-b', 'master']);
      await git(['config', 'user.email', 'test@example.com']);
      await git(['config', 'user.name', 'test']);
      File(p.join(dir.path, 'packages', member, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: pkg\nversion: 1.0.0\n');
      File(p.join(dir.path, 'packages', member, 'lib', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      await git(['add', '.']);
      await git(['commit', '-qm', 'base']);
      return dir;
    }

    /// Installs a fake `dart` on PATH that records `REC|cwd|files|cmd` per
    /// invocation to [logPath] and answers the clean-publish steps with the
    /// given exits/delay. The behaviors live in a sourced file because the
    /// child gets a stripped environment (PATH only).
    void installFakeDart({
      required String binPath,
      required String logPath,
      int getExit = 0,
      int formatExit = 0,
      int publishExit = 0,
      int publishDelay = 0,
      bool alreadyExists = false,
    }) {
      Directory(binPath).createSync();
      File(p.join(binPath, 'behaviors.sh')).writeAsStringSync(
        "LOG_PATH='$logPath'\n"
        'GET_EXIT=$getExit\n'
        'FORMAT_EXIT=$formatExit\n'
        'PUBLISH_EXIT=$publishExit\n'
        'PUBLISH_DELAY=$publishDelay\n'
        'ALREADY_EXISTS=$alreadyExists\n',
      );
      File(p.join(binPath, 'dart')).writeAsStringSync(r'''#!/bin/bash
. "$(dirname "$0")/behaviors.sh"
echo "REC|$PWD|$(ls -A | tr '\n' ' ')|$*" >> "$LOG_PATH"
case "$1" in
  pub)
    if [ "$2" = get ]; then exit "$GET_EXIT"; fi
    if [ "$2" = publish ]; then
      [ "$ALREADY_EXISTS" = true ] && echo "Package already exists on the registry" >&2
      [ "$PUBLISH_DELAY" -gt 0 ] && sleep "$PUBLISH_DELAY"
      exit "$PUBLISH_EXIT"
    fi
    ;;
  format) exit "$FORMAT_EXIT" ;;
esac
exit 0
''');
      Process.runSync('chmod', ['+x', p.join(binPath, 'dart')]);
    }

    late Directory repo;
    late Directory logs;

    setUp(() async {
      repo = await gitRepo('train_clean_repo_');
      logs = Directory.systemTemp.createTempSync('train_clean_logs_');
    });

    tearDown(() {
      if (repo.existsSync()) repo.deleteSync(recursive: true);
      if (logs.existsSync()) logs.deleteSync(recursive: true);
    });

    /// An untracked, uncommitted file in [repo] — a leak vector.
    void stray(String path) {
      File(p.join(repo.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync('stray\n');
    }

    String fakeDart({
      int getExit = 0,
      int formatExit = 0,
      int publishExit = 0,
      int publishDelay = 0,
      bool alreadyExists = false,
    }) {
      final bin = Directory(p.join(logs.path, 'bin'))..createSync();
      installFakeDart(
        binPath: bin.path,
        logPath: p.join(logs.path, 'invocations.log'),
        getExit: getExit,
        formatExit: formatExit,
        publishExit: publishExit,
        publishDelay: publishDelay,
        alreadyExists: alreadyExists,
      );
      return bin.path;
    }

    LocalTrainIo ioWithFake(String binPath, {Duration? publishTimeout}) =>
        LocalTrainIo(
          registry: <String, String>{
            'PATH': '$binPath:${Platform.environment['PATH']}',
          },
          publishTimeout: publishTimeout ?? const Duration(minutes: 1),
        );

    /// One recorded invocation: `[cwd, space-separated listing, argv]`.
    List<List<String>> invocations() {
      final log = File(p.join(logs.path, 'invocations.log'));
      if (!log.existsSync()) return const <List<String>>[];
      return log.readAsLinesSync().where((line) => line.startsWith('REC|')).map(
        (line) {
          final parts = line.split('|');
          return <String>[parts[1], parts[2], parts.skip(3).join('|')];
        },
      ).toList();
    }

    List<String> commands() => invocations().map((i) => i[2]).toList();
    List<String> cwds() => invocations().map((i) => i[0]).toList();
    List<String> listings() => invocations().map((i) => i[1]).toList();

    test(
      'publishes from a pristine clone of HEAD with the clean step sequence',
      () async {
        stray('lib/stray.dart');
        stray('pubspec_overrides.yaml');
        final binPath = fakeDart();
        final log = p.join(logs.path, 'publish.log');

        final attempt = await ioWithFake(binPath).publish(repo.path, log);

        expect(attempt.succeeded, isTrue);
        // The clean step sequence, in order.
        expect(commands(), <String>[
          'pub get --enforce-lockfile',
          'format --output=none --set-exit-if-changed .',
          'pub publish --force',
        ]);
        // Every step ran in a fresh clone, never the maintainer's checkout.
        for (final cwd in cwds()) {
          expect(cwd, isNot(repo.path));
          expect(p.basename(cwd), startsWith('zci_train_clean_'));
        }
        // The clone carries the committed content and none of the leak vectors,
        // and no stale .dart_tool.
        for (final listing in listings()) {
          expect(listing, contains('pubspec.yaml'));
          expect(listing, contains('lib'));
          expect(listing, isNot(contains('stray.dart')));
          expect(listing, isNot(contains('pubspec_overrides.yaml')));
          expect(listing, isNot(contains('.dart_tool')));
        }
        // Cleanup: the clone is removed; the repo's untracked files are not.
        final clone = cwds().first;
        expect(File(clone).existsSync(), isFalse);
        expect(File(p.join(repo.path, 'lib/stray.dart')).existsSync(), isTrue);
        expect(
          File(p.join(repo.path, 'pubspec_overrides.yaml')).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'removes the clean clone when the format gate fails, repo intact',
      () async {
        stray('lib/stray.dart');
        final binPath = fakeDart(formatExit: 1);
        final log = p.join(logs.path, 'publish.log');

        final attempt = await ioWithFake(binPath).publish(repo.path, log);

        expect(attempt.succeeded, isFalse);
        expect(attempt.exitCode, 1);
        expect(commands(), <String>[
          'pub get --enforce-lockfile',
          'format --output=none --set-exit-if-changed .',
        ]);
        expect(
          File(cwds().first).existsSync(),
          isFalse,
        ); // cleaned up in finally
        expect(File(p.join(repo.path, 'lib/stray.dart')).existsSync(), isTrue);
      },
    );

    test('a failed pub get reports its code and publishes nothing', () async {
      final binPath = fakeDart(getExit: 3);
      final log = p.join(logs.path, 'publish.log');

      final attempt = await ioWithFake(binPath).publish(repo.path, log);

      expect(attempt.exitCode, 3);
      expect(attempt.succeeded, isFalse);
      expect(commands(), <String>['pub get --enforce-lockfile']);
      expect(File(cwds().first).existsSync(), isFalse); // cleaned up
    });

    test('a publish that outlives its timeout fails and cleans up', () async {
      final binPath = fakeDart(publishDelay: 1);
      final log = p.join(logs.path, 'publish.log');

      final attempt = await ioWithFake(
        binPath,
        publishTimeout: const Duration(milliseconds: 200),
      ).publish(repo.path, log);

      expect(attempt.exitCode, 124);
      expect(attempt.succeeded, isFalse);
      expect(File(cwds().first).existsSync(), isFalse);
    });

    test('a publish that answers already-exists is a success', () async {
      final binPath = fakeDart(alreadyExists: true, publishExit: 1);
      final log = p.join(logs.path, 'publish.log');

      final attempt = await ioWithFake(binPath).publish(repo.path, log);

      expect(attempt.exitCode, 1);
      expect(attempt.alreadyExists, isTrue);
      expect(attempt.succeeded, isTrue);
      // The clean gate still ran before the publish attempt.
      expect(commands(), contains('pub get --enforce-lockfile'));
      expect(
        commands(),
        contains('format --output=none --set-exit-if-changed .'),
      );
    });

    test('skipGates skips the format step but still publishes from the clean clone', () async {
      stray('lib/stray.dart');
      final binPath = fakeDart(formatExit: 1); // the format step would fail
      final log = p.join(logs.path, 'publish.log');

      final attempt = await ioWithFake(binPath)
          .publish(repo.path, log, skipGates: true);

      expect(attempt.succeeded, isTrue);
      expect(commands(), <String>[
        'pub get --enforce-lockfile',
        'pub publish --force',
      ]);
      expect(File(log).readAsStringSync(), contains('format gate skipped'));
      expect(File(cwds().first).existsSync(), isFalse);
    });

    test(
      'publishes a packages/<member> subdirectory member from a clean clone of '
      'its repo root',
      () async {
        final memberRepo = await gitRepoWithSubdirMember(
          'train_clean_member_',
          'zuraffa_member',
        );
        addTearDown(() => memberRepo.deleteSync(recursive: true));
        File(
            p.join(memberRepo.path, 'packages', 'zuraffa_member', 'stray.dart'),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync('stray\n');
        File(p.join(memberRepo.path, 'root_stray.txt'))
            .writeAsStringSync('stray\n');
        final binPath = fakeDart();
        final log = p.join(logs.path, 'member_publish.log');

        final attempt = await ioWithFake(
          binPath,
        ).publish(p.join(memberRepo.path, 'packages', 'zuraffa_member'), log);

        expect(attempt.succeeded, isTrue);
        expect(commands(), <String>[
          'pub get --enforce-lockfile',
          'format --output=none --set-exit-if-changed .',
          'pub publish --force',
        ]);
        // Every step ran in the clone's mirror of the member — never the
        // maintainer's checkout and never the clone root.
        for (final cwd in cwds()) {
          expect(cwd, isNot(memberRepo.path));
          expect(p.basename(cwd), 'zuraffa_member');
          expect(
            p.basename(p.dirname(p.dirname(cwd))),
            startsWith('zci_train_clean_'),
          );
          expect(cwd, contains(p.join('packages', 'zuraffa_member')));
        }
        // The clone carries the committed member and none of the leak vectors.
        for (final listing in listings()) {
          expect(listing, contains('pubspec.yaml'));
          expect(listing, contains('lib'));
          expect(listing, isNot(contains('stray.dart')));
          expect(listing, isNot(contains('root_stray.txt')));
        }
        // Cleanup: the clone is removed; the member's untracked files are not.
        final clone = cwds().first;
        expect(File(clone).existsSync(), isFalse);
        expect(
          File(
            p.join(memberRepo.path, 'packages', 'zuraffa_member', 'stray.dart'),
          ).existsSync(),
          isTrue,
        );
      },
    );
  });

  group('skip forwarding', () {
    test(
      'a pub release with --skip asks the io to skip the format gate',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });
        final io = FakeIo();

        final summary = await runner(fs, io, FakeRegistry(), skip: true).run();

        expect(summary.records.single.outcome, StopOutcome.ok);
        expect(io.publishSkipGates['/ws/zuraffa_core'], isTrue);
      },
    );

    test('without --skip the format gate stays on', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo();

      await runner(fs, io, FakeRegistry()).run();

      expect(io.publishSkipGates['/ws/zuraffa_core'], isFalse);
    });
  });

  group('U23 guarded side effects', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('train_io_guard');
    });
    tearDown(() {
      if (dir.existsSync()) {
        dir.deleteSync(recursive: true);
      }
    });

    Future<void> git(String cwd, List<String> args) async {
      final result = await Process.run('git', args, workingDirectory: cwd);
      if (result.exitCode != 0) {
        throw StateError('git ${args.join(' ')}: ${result.stderr}');
      }
    }

    Future<void> configUser(String cwd) async {
      await git(cwd, <String>['config', 'user.email', 'test@example.com']);
      await git(cwd, <String>['config', 'user.name', 'test']);
    }

    test('a failed git commit throws with git\'s stderr', () async {
      await git(dir.path, <String>['init', '-q', '-b', 'master']);
      await configUser(dir.path);

      await expectLater(
        LocalTrainIo().commit(dir.path, 'nothing to commit'),
        throwsA(isA<ProcessException>()),
      );
    });

    test('a failed git push throws instead of proceeding', () async {
      await git(dir.path, <String>['init', '-q', '-b', 'master']);
      await configUser(dir.path);
      File(p.join(dir.path, 'a.txt')).writeAsStringSync('a');
      await git(dir.path, <String>['add', '.']);
      await git(dir.path, <String>['commit', '-qm', 'one']);

      await expectLater(
        LocalTrainIo().push(dir.path),
        throwsA(
          isA<ProcessException>()
              .having((error) => error.errorCode, 'errorCode', isNot(0))
              .having((error) => error.message, 'message', isNotEmpty),
        ),
      );
    });

    test('a failed git tag throws instead of proceeding', () async {
      await git(dir.path, <String>['init', '-q', '-b', 'master']);
      await configUser(dir.path);
      File(p.join(dir.path, 'a.txt')).writeAsStringSync('a');
      await git(dir.path, <String>['add', '.']);
      await git(dir.path, <String>['commit', '-qm', 'one']);

      await expectLater(
        LocalTrainIo().writeTag(dir.path, 'not a tag'),
        throwsA(isA<ProcessException>()),
      );
    });

    test('a pull fast-forwards when pull.rebase is configured', () async {
      final origin = p.join(dir.path, 'origin.git');
      final work = p.join(dir.path, 'work');
      final clone = p.join(dir.path, 'clone');
      await git(dir.path, <String>[
        'init',
        '-q',
        '--bare',
        '-b',
        'master',
        origin,
      ]);
      await git(dir.path, <String>['init', '-q', '-b', 'master', work]);
      await configUser(work);
      File(p.join(work, 'a.txt')).writeAsStringSync('one');
      await git(work, <String>['add', '.']);
      await git(work, <String>['commit', '-qm', 'one']);
      await git(work, <String>['remote', 'add', 'origin', origin]);
      await git(work, <String>['push', '-q', 'origin', 'master']);
      await git(dir.path, <String>['clone', '-q', origin, clone]);
      await git(clone, <String>['config', 'pull.rebase', 'true']);
      File(p.join(work, 'a.txt')).writeAsStringSync('two');
      await git(work, <String>['commit', '-qam', 'two']);
      await git(work, <String>['push', '-q', 'origin', 'master']);

      expect(await LocalTrainIo().pull(clone, 'master'), isTrue);
    });

    test('a script that outlives its timeout is killed and fails', () async {
      final script = File(p.join(dir.path, 'slow.sh'))
        ..writeAsStringSync('#!/bin/bash\nsleep 1\necho done > "\$1"\n');
      Process.runSync('chmod', <String>['+x', script.path]);
      final marker = p.join(dir.path, 'finished');
      final io = LocalTrainIo(scriptTimeout: const Duration(milliseconds: 200));

      final code = await io.runScript(dir.path, 'slow.sh', <String>[
        marker,
      ], p.join(dir.path, 'run.log'));

      expect(code, 124);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(File(marker).existsSync(), isFalse);
    });

    test('close leaves a client the caller supplied open', () {
      final client = RecordingClient();

      HostedTrainRegistry(base: 'http://127.0.0.1:9', client: client).close();

      expect(client.closed, isFalse);
    });

    test('close closes the client the registry owns', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response
          ..headers.contentType = ContentType.json
          ..write('{"versions":[{"version":"1.0.0"}]}');
        await request.response.close();
      });
      final registry = HostedTrainRegistry(
        base: 'http://127.0.0.1:${server.port}',
      );

      expect(await registry.versions('pkg'), <String>{'1.0.0'});

      registry.close();

      expect(await registry.versions('pkg'), isEmpty);
    });

    test('the command closes the registry at teardown', () async {
      final registry = ClosingRegistry();

      final code = await runTrainCommand(
        <String>['--root', '/ws', '--log-dir', p.join(dir.path, 'logs')],
        fs: fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        }),
        io: FakeIo(),
        registry: registry,
        emit: (_) {},
      );

      expect(code, 0);
      expect(registry.closed, isTrue);
    });

    test('a git failure fails one repo and the train keeps going', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..failures.add('commit:/ws/zuraffa_core');

      // A version bump so the failing commit is the release bump itself: an
      // unbumped clean repo must NOT fail on a spurious post-publish commit
      // (issue 294) — that commit is skipped when the tree is clean.
      final summary = await runner(
        fs,
        io,
        FakeRegistry(),
      ).run(fleetVersion: '8.0.0-dev.51');

      expect(summary.records, hasLength(2));
      expect(summary.records.first.outcome, StopOutcome.failed);
      expect(
        summary.records.first.detail,
        contains('stderr for commit:/ws/zuraffa_core'),
      );
      expect(summary.records.last.outcome, StopOutcome.ok);
      expect(io.written[p.join('/logs', 'summary.tsv')], isNotNull);
    });

    test('a push failure after a publish records what was published', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..failures.add('push:/ws/zuraffa_core');

      final summary = await runner(fs, io, FakeRegistry()).run();

      final record = summary.records.single;
      expect(record.outcome, StopOutcome.failed);
      expect(record.detail, contains('published'));
      expect(record.detail, contains('stderr for push:/ws/zuraffa_core'));
    });

    test('a tag failure after a publish is a record, not a crash', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()..failures.add('tag:/ws/zuraffa_core');

      final summary = await runner(fs, io, FakeRegistry()).run();

      final record = summary.records.single;
      expect(record.outcome, StopOutcome.failed);
      expect(record.detail, contains('published'));
    });

    test('a deadline kills the script\'s descendants too', () async {
      final script = File(p.join(dir.path, 'tree.sh'))
        ..writeAsStringSync(
          '#!/bin/bash\n'
          '( sleep 1; echo done > "\$1" ) &\n'
          'wait\n',
        );
      Process.runSync('chmod', <String>['+x', script.path]);
      final marker = p.join(dir.path, 'descendant-finished');
      final io = LocalTrainIo(scriptTimeout: const Duration(milliseconds: 200));

      final code = await io.runScript(dir.path, 'tree.sh', <String>[
        marker,
      ], p.join(dir.path, 'run.log'));

      expect(code, 124);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(File(marker).existsSync(), isFalse);
    });

    test(
      'an exit 0 is not a timeout when a grandchild holds the pipe',
      () async {
        final script = File(p.join(dir.path, 'holder.sh'))
          ..writeAsStringSync('#!/bin/bash\n( sleep 2 ) &\nexit 0\n');
        Process.runSync('chmod', <String>['+x', script.path]);
        final io = LocalTrainIo(
          scriptTimeout: const Duration(milliseconds: 200),
        );

        final code = await io.runScript(
          dir.path,
          'holder.sh',
          const <String>[],
          p.join(dir.path, 'run.log'),
        );

        expect(code, 0);
      },
    );
  });

  group('U24 commit ordering (issue 294)', () {
    test(
      'a bumped pub repo does not double-commit after a clean publish',
      () async {
        final fs = fleet(<String, String>{
          'zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });
        final io = FakeIo()
          ..dirty['/ws/zuraffa_core'] = <String>[]
          ..failCommitWhenClean = true;

        final summary = await runner(
          fs,
          io,
          FakeRegistry(),
        ).run(fleetVersion: '8.0.0-dev.51');

        // The bump commit is the only commit: a clean tree after publishing
        // must not commit a second time (git commit -qam would exit 1).
        expect(summary.records.single.outcome, StopOutcome.ok);
        expect(
          io.calls,
          contains('commit:/ws/zuraffa_core:chore(release): 8.0.0-dev.51'),
        );
        expect(io.calls, contains('push:/ws/zuraffa_core'));
        expect(io.calls, contains('tag:/ws/zuraffa_core:v8.0.0-dev.51'));
        expect(
          io.calls.where((call) => call.startsWith('commit:/ws/zuraffa_core:')),
          hasLength(1),
        );
      },
    );

    test('a failed pull leaves no pending version files commit', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[' M pubspec.yaml']
        ..pullable['/ws/zuraffa_core'] = false
        ..failCommitWhenClean = true;

      final summary = await runner(fs, io, FakeRegistry()).run();

      final record = summary.records.single;
      expect(record.outcome, StopOutcome.failed);
      expect(record.detail, contains('not a fast-forward'));
      // The pull is attempted before any commit, so a failed pull leaves no
      // stray `pending version files` commit behind.
      expect(
        io.calls,
        isNot(
          contains(
            'commit:/ws/zuraffa_core:chore(release): pending version files',
          ),
        ),
      );
    });

    test(
      'a releaseScript repo pushes its bump before running release.sh',
      () async {
        final fs = FakeFs(
          <String, String>{
            '/ws/zuraffa_core/pubspec.yaml':
                'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
            '/ws/zuraffa_core/scripts/release.sh':
                '#!/bin/bash\n# release production --version <environment>\n',
            '/ws/zuraffa_core/.git/HEAD': 'ref\n',
          },
          executables: <String>{'/ws/zuraffa_core/scripts/release.sh'},
        );
        final io = FakeIo()
          ..dirty['/ws/zuraffa_core'] = <String>[]
          ..failCommitWhenClean = true;

        final summary = await runner(
          fs,
          io,
          FakeRegistry(),
        ).run(fleetVersion: '8.0.0-dev.51');

        expect(summary.records.single.outcome, StopOutcome.ok);
        final push = io.calls.indexOf('push:/ws/zuraffa_core');
        final script = io.calls.indexWhere(
          (call) =>
              call.startsWith('script:/ws/zuraffa_core:scripts/release.sh'),
        );
        expect(push, greaterThanOrEqualTo(0));
        expect(script, greaterThan(push));
      },
    );

    test('an unbumped pub repo with a post-publish lock update still commits, '
        'pushes and tags', () async {
      final fs = fleet(<String, String>{
        'zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[]
        ..failCommitWhenClean = true
        ..publishWrites['/ws/zuraffa_core'] = <String>[
          '/ws/zuraffa_core/pubspec.lock',
        ];

      final summary = await runner(fs, io, FakeRegistry()).run();

      // No version bump, but publishing refreshed the lock: that tracked
      // change must still be committed, pushed and tagged.
      expect(summary.records.single.outcome, StopOutcome.ok);
      expect(
        io.calls,
        contains('commit:/ws/zuraffa_core:chore(release): 8.0.0-dev.50'),
      );
      expect(io.calls, contains('push:/ws/zuraffa_core'));
      expect(io.calls, contains('tag:/ws/zuraffa_core:v8.0.0-dev.50'));
    });

    test('a releaseScript repo pushes a pending version file commit before the '
        'script', () async {
      final fs = FakeFs(
        <String, String>{
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/ws/zuraffa_core/scripts/release.sh':
              '#!/bin/bash\n# release production --version <environment>\n',
          '/ws/zuraffa_core/.git/HEAD': 'ref\n',
        },
        executables: <String>{'/ws/zuraffa_core/scripts/release.sh'},
      );
      final io = FakeIo()
        ..dirty['/ws/zuraffa_core'] = <String>[' M pubspec.yaml']
        ..failCommitWhenClean = true;

      // No version bump (target == current), but a bump from an interrupted
      // run is waiting to be committed: it must reach the remote before the
      // script tags.
      final summary = await runner(fs, io, FakeRegistry()).run();

      expect(summary.records.single.outcome, StopOutcome.ok);
      expect(
        io.calls,
        contains(
          'commit:/ws/zuraffa_core:chore(release): pending version files',
        ),
      );
      final push = io.calls.indexOf('push:/ws/zuraffa_core');
      final script = io.calls.indexWhere(
        (call) => call.startsWith('script:/ws/zuraffa_core:scripts/release.sh'),
      );
      expect(push, greaterThanOrEqualTo(0));
      expect(script, greaterThan(push));
    });
  });
}

/// The in-memory filesystem the plan tests also use.
class FakeFs implements TrainFs {
  FakeFs(
    this.files, {
    this.dirs = const <String>{},
    this.executables = const <String>{},
  });

  final Map<String, String> files;
  final Set<String> dirs;
  final Set<String> executables;

  @override
  bool fileExists(String path) => files.containsKey(path);

  @override
  bool directoryExists(String path) =>
      dirs.contains(path) || files.keys.any((key) => key.startsWith('$path/'));

  @override
  String readFile(String path) =>
      files[path] ?? (throw StateError('no such file: $path'));

  @override
  bool isExecutable(String path) => executables.contains(path);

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

/// An HTTP client that records whether it was closed.
class RecordingClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream<List<int>>.value(<int>[]), 500);

  @override
  void close() {
    closed = true;
  }
}

/// A registry that records its teardown.
class ClosingRegistry implements TrainRegistry {
  bool closed = false;

  @override
  Future<Set<String>> versions(String package) async => const <String>{};

  @override
  void close() {
    closed = true;
  }
}

/// A [FakeFs] whose release/publish scripts report executable, so the plan
/// picks a script stop instead of a pub stop.
class _ExecutableFakeFs extends FakeFs {
  _ExecutableFakeFs(super.files);

  @override
  bool isExecutable(String path) =>
      path.endsWith('scripts/release.sh') || path.endsWith('scripts/publish.sh')
      ? true
      : super.isExecutable(path);
}

/// A [FakeIo] whose script run writes [logContent] to the log and exits
/// [exitCode], to exercise _scriptRecord's log grading.
class _ScriptLogIo extends FakeIo {
  _ScriptLogIo({required this.logContent, required this.exitCode});

  final String logContent;
  final int exitCode;

  @override
  Future<int> runScript(
    String repo,
    String script,
    List<String> args,
    String log,
  ) async {
    calls.add('script:$repo:$script:${args.join(' ')}');
    File(log).writeAsStringSync(logContent);
    return exitCode;
  }
}

/// A [FakeIo] that throws [error] on the second distinct repo's first commit
/// and snapshots every summary.tsv write, to prove the per-repo flush.
class _FlakyIo extends FakeIo {
  _FlakyIo(this.error);

  final Object error;
  final List<String> summarySnapshots = <String>[];
  final Set<String> _seenCommits = <String>{};
  int _distinctCommits = 0;

  @override
  Future<void> commit(String repo, String message) async {
    if (!_seenCommits.contains(repo)) {
      _seenCommits.add(repo);
      _distinctCommits++;
      if (_distinctCommits == 2) {
        throw error;
      }
    }
    await super.commit(repo, message);
  }

  @override
  Future<void> writeFile(String path, String content) async {
    if (path.endsWith('summary.tsv')) {
      summarySnapshots.add(content);
    }
    await super.writeFile(path, content);
  }
}

FakeFs _twoRepoFleet() => fleet(<String, String>{
  'zuraffa_core/pubspec.yaml': 'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
  'zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
});

void _expectIncrementalSummary(_FlakyIo io) {
  expect(io.summarySnapshots, hasLength(greaterThan(1)));
  final firstRows = io.summarySnapshots.first.trim().split('\n');
  expect(
    firstRows.length,
    1,
    reason: 'repo 1 must be flushed before repo 2 runs',
  );
  expect(firstRows.single, contains('\tok\t'));
  final lastRows = io.summarySnapshots.last.trim().split('\n');
  expect(lastRows.length, 2);
  expect(lastRows.where((r) => r.contains('\tok\t')), isNotEmpty);
  expect(lastRows.where((r) => r.contains('\tfailed\t')), isNotEmpty);
}
