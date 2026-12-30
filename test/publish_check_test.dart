import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory root;
  late List<List<String>> calls;
  late List<String> lines;
  late List<String> errors;
  late DateTime clock;
  late bool sawPubspecInWorktree;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_publish_');
    calls = <List<String>>[];
    lines = <String>[];
    errors = <String>[];
    clock = DateTime(2026, 1, 1);
    sawPubspecInWorktree = false;
    Process.runSync('git', <String>['-C', root.path, 'init', '-q']);
    Process.runSync('git', <String>[
      '-C',
      root.path,
      'config',
      'user.email',
      't@x',
    ]);
    Process.runSync('git', <String>[
      '-C',
      root.path,
      'config',
      'user.name',
      't',
    ]);
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
version: 1.0.0
description: A demo package.
''');
    Process.runSync('git', <String>['-C', root.path, 'add', '-A']);
    Process.runSync('git', <String>['-C', root.path, 'commit', '-qm', 'base']);
  });

  tearDown(() => root.deleteSync(recursive: true));

  Future<ProcessResult> fakeRun(
    String executable,
    List<String> arguments,
    String directory,
  ) async {
    calls.add(<String>[executable, ...arguments, '@$directory']);
    sawPubspecInWorktree = File(p.join(directory, 'pubspec.yaml')).existsSync();
    return ProcessResult(calls.length, 0, 'Package has 0 warnings.', '');
  }

  PublishCheck check({
    ProcessStep? runProcess,
    ProcessStep? gitProcess,
    http.Client? client,
    int exitCode = 0,
    Future<void> Function(Duration)? sleep,
  }) => PublishCheck(
    root: root.path,
    gitProcess: gitProcess,
    runProcess:
        runProcess ??
        ((executable, arguments, directory) async {
          final result = await fakeRun(executable, arguments, directory);
          return exitCode == 0
              ? result
              : ProcessResult(
                  result.pid,
                  exitCode,
                  '',
                  'Package validation found the following error',
                );
        }),
    client: client ?? MockClient((_) async => http.Response('', 404)),
    emit: lines.add,
    emitError: errors.add,
    pollInterval: const Duration(seconds: 5),
    // A poll loop with no stop is a hang, not a slow test: an hour of
    // fake time means the deadline check stopped working, so fail the
    // test instead of looping forever.
    sleep:
        sleep ??
        (duration) async {
          clock = clock.add(duration);
          if (clock.difference(DateTime(2026)).inHours >= 1) {
            throw StateError('the poll never stopped');
          }
        },
    now: () => clock,
  );

  String output() => lines.join('\n');

  test('a non-git root is a usage error (2), not a step failure (1)', () async {
    final nonGit = Directory.systemTemp.createTempSync('zuraffa_ci_nogit_');
    addTearDown(() => nonGit.deleteSync(recursive: true));
    final command = PublishCheck(
      root: nonGit.path,
      gitProcess: (executable, arguments, directory) async =>
          ProcessResult(0, 128, '', 'fatal: not a git repository'),
      runProcess: fakeRun,
      client: MockClient((_) async => http.Response('', 404)),
      emit: lines.add,
      pollInterval: const Duration(seconds: 5),
      sleep: (duration) async {},
      now: () => clock,
    );

    final code = await command.checkAll(
      packages: [(name: 'demo', version: '1.0.0')],
    );

    expect(code, 2);
    expect(output(), contains('is not a git checkout'));
    expect(calls, isEmpty, reason: 'no publish step may run without a repo');
  });

  test('the default error sink is stderr.writeln', () {
    // The CLI (lib/src/cli.dart) constructs PublishCheck without emitError and
    // relies on this default, so a regression to stdout.writeln would mix
    // --progress diagnostics into the report on stdout.
    final command = PublishCheck(root: root.path);
    expect(command.emitError, equals(stderr.writeln));
  });

  test('progress narrates the wait for a version to go live', () async {
    final client = MockClient((_) async => http.Response('not found', 404));

    final code = await check(client: client).run(<String>[
      '--package',
      'demo',
      '--version',
      '1.0.0',
      '--wait-live',
      '--wait-seconds',
      '10',
      '--progress',
      'plain',
    ]);

    expect(code, 1);
    final progress = errors
        .where((line) => line.startsWith('[publish-check]'))
        .toList();
    expect(progress, isNotEmpty);
    expect(
      progress.any(
        (line) => line.contains('wait: demo') && line.contains('1.0.0'),
      ),
      isTrue,
      reason: 'the wait opens with the phase it is in:\n${output()}',
    );
    expect(
      progress.any((line) => line.contains('waiting for demo 1.0.0')),
      isTrue,
      reason: output(),
    );
    expect(progress.last, startsWith('[publish-check] summary:'));
    // The contract: progress never reaches the normal report sink.
    expect(
      lines.where((line) => line.startsWith('[publish-check]')),
      isEmpty,
      reason: 'plain progress must not reach emit (stdout)',
    );
  });

  test('progress json writes JSON events to emitError and not emit', () async {
    final client = MockClient((_) async => http.Response('not found', 404));

    final code = await check(client: client).run(<String>[
      '--package',
      'demo',
      '--version',
      '1.0.0',
      '--wait-live',
      '--wait-seconds',
      '10',
      '--progress',
      'json',
    ]);

    expect(code, 1);
    expect(errors, isNotEmpty, reason: 'the json progress sink must fire');
    for (final line in errors) {
      final decoded = jsonDecode(line);
      expect(decoded, isA<Map<String, Object?>>());
      expect(decoded['operation'], 'publish-check');
      expect(<String>['start', 'progress', 'end'], contains(decoded['event']));
    }
    expect(
      lines.where((line) => line.trimLeft().startsWith('{')),
      isEmpty,
      reason: 'json progress must not reach emit (stdout)',
    );
    expect(
      lines.where((line) => line.startsWith('[publish-check]')),
      isEmpty,
      reason: 'no progress may reach emit (stdout)',
    );
  });

  group('clean worktree dry-run', () {
    test('runs dart pub publish --dry-run in a clean worktree', () async {
      expect(
        await check().run(<String>['--package', 'demo', '--version', '1.0.0']),
        0,
      );

      expect(calls, hasLength(1));
      expect(calls.single.sublist(0, 3), <String>['dart', 'pub', 'publish']);
      expect(calls.single, contains('--dry-run'));
      final worktree = calls.single.last.substring(1);
      expect(worktree, isNot(root.path));
      expect(
        sawPubspecInWorktree,
        isTrue,
        reason:
            'the dry run must see a checked-out pubspec, not the '
            'caller\'s working tree',
      );
    });

    test('a workspace member is dry-run in its own directory', () async {
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
version: 1.0.0
workspace:
  - packages/a
''');
      final member = File(p.join(root.path, 'packages', 'a', 'pubspec.yaml'));
      member.parent.createSync(recursive: true);
      member.writeAsStringSync('name: a\nversion: 1.0.0\n');
      Process.runSync('git', <String>['-C', root.path, 'add', '-A']);
      Process.runSync('git', <String>['-C', root.path, 'commit', '-qm', 'ws']);

      expect(
        await check().run(<String>['--package', 'a', '--version', '1.0.0']),
        0,
      );

      expect(calls.single.last, endsWith(p.join('packages', 'a')));
    });

    test('a failed worktree removal prunes stale metadata', () async {
      final gitCalls = <List<String>>[];
      Future<ProcessResult> gitFake(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        gitCalls.add(arguments);
        if (arguments.length >= 2 &&
            arguments[0] == 'worktree' &&
            arguments[1] == 'remove') {
          return ProcessResult(0, 1, '', 'remove failed');
        }
        return Process.run(executable, arguments, workingDirectory: directory);
      }

      expect(
        await check(gitProcess: gitFake)
            .run(<String>['--package', 'demo', '--version', '1.0.0']),
        0,
      );
      expect(
        gitCalls.any(
          (call) =>
              call.length >= 2 && call[0] == 'worktree' && call[1] == 'prune',
        ),
        isTrue,
      );
      expect(output(), contains('pruning'));
    });

    test('uncommitted drift is reported and nothing runs', () async {
      File(p.join(root.path, 'scratch.dart')).writeAsStringSync('// wip\n');

      expect(
        await check().run(<String>['--package', 'demo', '--version', '1.0.0']),
        1,
      );
      expect(output(), contains('scratch.dart'));
      expect(calls, isEmpty);
    });

    test('the pubspec version must be the version asked for', () async {
      expect(
        await check().run(<String>['--package', 'demo', '--version', '2.0.0']),
        1,
      );
      expect(output(), contains('2.0.0'));
      expect(output(), contains('1.0.0'));
      expect(calls, isEmpty);
    });

    test('the pubspec name must be the package asked for', () async {
      expect(
        await check().run(<String>['--package', 'other', '--version', '1.0.0']),
        1,
      );
      expect(output(), contains('other'));
      expect(calls, isEmpty);
    });

    test('a failing dry-run fails the check', () async {
      expect(
        await check(exitCode: 1)
            .run(<String>['--package', 'demo', '--version', '1.0.0']),
        1,
      );
      expect(output(), contains('Package validation found'));
    });

    test('missing flags are usage errors', () async {
      expect(await check().run(<String>[]), 2);
      expect(await check().run(<String>['--package', 'demo']), 2);
      expect(
        await check().run(<String>[
          '--package',
          'demo',
          '--version',
          'not-a-version',
        ]),
        2,
      );
      expect(calls, isEmpty);
    });
  });

  group('wait-live', () {
    test('polls until the version is live and resolvable', () async {
      var packageCalls = 0;
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/packages/demo') {
          packageCalls += 1;
          if (packageCalls < 2) return http.Response('not found', 404);
          return http.Response(
            jsonEncode(<String, Object>{
              'name': 'demo',
              'latest': <String, Object>{'version': '1.0.0'},
              'versions': <Object>[
                <String, Object>{'version': '1.0.0'},
              ],
            }),
            200,
          );
        }
        if (path == '/api/packages/demo/versions/1.0.0') {
          return http.Response('{"version":"1.0.0"}', 200);
        }
        return http.Response('unexpected $path', 500);
      });

      expect(
        await check(client: client).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-live',
        ]),
        0,
      );
      expect(packageCalls, 2);
      expect(output(), contains('live'));
    });

    test('times out when the version never appears', () async {
      var attempts = 0;
      final client = MockClient((_) async {
        attempts += 1;
        return http.Response('not found', 404);
      });

      expect(
        await check(client: client).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-live',
          '--wait-seconds',
          '10',
        ]),
        1,
      );
      expect(attempts, greaterThanOrEqualTo(2));
      expect(
        output(),
        contains(
          'publish-check: timed out after 10s waiting for '
          'demo 1.0.0 on https://pub.dev',
        ),
      );
    });

    test('a listed but different version is not live', () async {
      var versionDocs = 0;
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/packages/demo') {
          return http.Response(
            jsonEncode(<String, Object>{
              'name': 'demo',
              'versions': <Object>[
                <String, Object>{'version': '0.9.0'},
              ],
            }),
            200,
          );
        }
        if (path == '/api/packages/demo/versions/1.0.0') {
          versionDocs += 1;
          return http.Response('{}', 200);
        }
        return http.Response('unexpected $path', 500);
      });

      expect(
        await check(client: client).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-live',
          '--wait-seconds',
          '10',
        ]),
        1,
      );
      // The listing names another version: a truthy entry must not count as
      // this version, so its document is never fetched.
      expect(versionDocs, 0);
    });

    test('--help prints the usage', () async {
      expect(await check().run(<String>['--help']), 0);
      expect(
        output(),
        contains(
          'Usage: zci publish-check --package <name[@version]> [--package …] [options]',
        ),
      );
      expect(
        output(),
        contains(
          'Runs `dart pub publish --dry-run` in a clean git worktree '
          'at HEAD',
        ),
      );
    });

    test('without --wait-live pub.dev is never polled', () async {
      var attempts = 0;
      final client = MockClient((_) async {
        attempts += 1;
        return http.Response('', 200);
      });

      expect(
        await check(client: client).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-seconds',
          '10',
        ]),
        0,
      );
      expect(attempts, 0);
    });

    test('an injected client is left open for its owner', () async {
      final client = MockClient((_) async => http.Response('', 404));

      expect(
        await check(client: client).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-live',
          '--wait-seconds',
          '1',
        ]),
        1,
      );
      // Still usable: closing a caller-owned client is not this class's job.
      expect(
        await client.get(Uri.https('pub.dev', '/x')),
        isA<http.Response>(),
      );
    });

    test('a bad --wait-seconds is a usage error', () async {
      expect(
        await check().run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--wait-live',
          '--wait-seconds',
          '0',
        ]),
        2,
      );
    });
  });

  group('check-consumer', () {
    test('materializes a throwaway consumer with local dependency_overrides '
        'and runs pub get + analyze --fatal-infos', () async {
      String? capturedPubspec;
      String? capturedProbe;
      Future<ProcessResult> recorder(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        calls.add(<String>[executable, ...arguments, '@$directory']);
        if (arguments.length >= 2 &&
            arguments[0] == 'pub' &&
            arguments[1] == 'get') {
          capturedPubspec = File(p.join(directory, 'pubspec.yaml'))
              .readAsStringSync();
        }
        if (arguments.isNotEmpty && arguments[0] == 'analyze') {
          capturedProbe = File(p.join(directory, 'lib', 'probe.dart'))
              .readAsStringSync();
        }
        return ProcessResult(calls.length, 0, 'OK', '');
      }

      expect(
        await check(runProcess: recorder).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--check-consumer',
          'zuraffa_core',
        ]),
        0,
      );

      expect(calls, hasLength(3));
      expect(calls[0].sublist(0, 4), <String>[
        'dart',
        'pub',
        'publish',
        '--dry-run',
      ]);
      expect(calls[1].sublist(0, 3), <String>['dart', 'pub', 'get']);
      expect(calls[2].sublist(0, 3), <String>[
        'dart',
        'analyze',
        '--fatal-infos',
      ]);
      expect(capturedPubspec, contains('zuraffa_core: any'));
      expect(capturedPubspec, contains('dependency_overrides:'));
      expect(capturedPubspec, contains('demo:'));
      expect(
        capturedProbe,
        contains("export 'package:zuraffa_core/zuraffa_core.dart';"),
      );
      expect(
        output(),
        contains(
          'publish-check: consumer zuraffa_core clean against '
          'demo 1.0.0',
        ),
      );
    });

    test('fails when consumer dart pub get exits non-zero', () async {
      Future<ProcessResult> failPubGet(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        calls.add(<String>[executable, ...arguments]);
        if (arguments.length >= 2 &&
            arguments[0] == 'pub' &&
            arguments[1] == 'get') {
          return ProcessResult(1, 65, '', 'version solving failed');
        }
        return ProcessResult(0, 0, '', '');
      }

      expect(
        await check(runProcess: failPubGet).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--check-consumer',
          'zuraffa_core',
        ]),
        1,
      );
      expect(calls, hasLength(2));
      expect(
        output(),
        contains(
          'publish-check: consumer zuraffa_core pub get failed '
          '(exit 65)',
        ),
      );
    });

    test('fails when consumer dart analyze exits non-zero', () async {
      Future<ProcessResult> failAnalyze(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        calls.add(<String>[executable, ...arguments]);
        if (arguments.isNotEmpty && arguments[0] == 'analyze') {
          return ProcessResult(1, 3, '', 'missing concrete implementation');
        }
        return ProcessResult(0, 0, '', '');
      }

      expect(
        await check(runProcess: failAnalyze).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--check-consumer',
          'zuraffa_core',
        ]),
        1,
      );
      expect(calls, hasLength(3));
      expect(
        output(),
        contains(
          'publish-check: consumer zuraffa_core failed analyze '
          'against demo 1.0.0 (exit 3)',
        ),
      );
    });

    test(
      'rejects an invalid --check-consumer package name with exit 2',
      () async {
        expect(
          await check().run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--check-consumer',
            '../bad-pkg',
          ]),
          2,
        );
        expect(calls, isEmpty);
      },
    );
  });

  group('multi-package, registry and consumer shape', () {
    void commit(String message) {
      for (final arguments in <List<String>>[
        <String>['add', '-A'],
        <String>['commit', '-qm', message],
      ]) {
        Process.runSync('git', <String>['-C', root.path, ...arguments]);
      }
    }

    test(
      '--registry polls the named registry and strips a trailing slash',
      () async {
        final requested = <Uri>[];
        final client = MockClient((request) async {
          requested.add(request.url);
          if (request.url.path == '/api/packages/demo') {
            return http.Response(
              jsonEncode(<String, Object>{
                'name': 'demo',
                'versions': <Object>[
                  <String, Object>{'version': '1.0.0'},
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/api/packages/demo/versions/1.0.0') {
            return http.Response('{}', 200);
          }
          return http.Response('not found', 404);
        });

        expect(
          await check(client: client).run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--wait-live',
            '--registry',
            'https://pub.zuzu.dev/',
          ]),
          0,
        );
        expect(requested, isNotEmpty);
        expect(requested.every((url) => url.host == 'pub.zuzu.dev'), isTrue);
        expect(output(), contains('live on https://pub.zuzu.dev'));
      },
    );

    test(
      '--enforce-lockfile resolves the clean worktree before the dry run',
      () async {
        expect(
          await check().run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--enforce-lockfile',
          ]),
          0,
        );
        expect(calls, hasLength(2));
        expect(calls.first.sublist(0, 4), <String>[
          'dart',
          'pub',
          'get',
          '--enforce-lockfile',
        ]);
        expect(calls.last.sublist(0, 3), <String>['dart', 'pub', 'publish']);
      },
    );

    test('a Flutter package resolves with flutter pub get', () async {
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
version: 1.0.0
description: A demo package.
dependencies:
  flutter:
    sdk: flutter
''');
      commit('flutter');

      expect(
        await check().run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--enforce-lockfile',
        ]),
        0,
      );
      expect(calls.first.sublist(0, 4), <String>[
        'flutter',
        'pub',
        'get',
        '--enforce-lockfile',
      ]);
    });

    test('a failed --enforce-lockfile stops before the dry run', () async {
      Future<ProcessResult> failLock(
        String executable,
        List<String> arguments,
        String directory,
      ) async {
        calls.add(<String>[executable, ...arguments]);
        return ProcessResult(0, 1, '', 'the lockfile is out of date');
      }

      expect(
        await check(runProcess: failLock).run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--enforce-lockfile',
        ]),
        1,
      );
      expect(calls, hasLength(1));
      expect(output(), contains('--enforce-lockfile failed for demo'));
    });

    test(
      'several packages are verified in workspace topological order',
      () async {
        File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
version: 1.0.0
description: A demo package.
workspace:
  - packages/a
  - packages/b
''');
        for (final entry in <String, String>{
          'packages/a/pubspec.yaml': 'name: a\nversion: 1.0.0\n',
          'packages/b/pubspec.yaml':
              'name: b\nversion: 1.0.0\ndependencies:\n  a: ^1.0.0\n',
        }.entries) {
          File(p.join(root.path, entry.key))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync(entry.value);
        }
        commit('workspace');

        expect(
          await check().run(<String>[
            '--package',
            'b@1.0.0',
            '--package',
            'a@1.0.0',
          ]),
          0,
        );
        final dryRuns = calls
            .where(
              (call) =>
                  call.length > 2 && call[1] == 'pub' && call[2] == 'publish',
            )
            .map((call) => p.basename(call.last.substring(1)))
            .toList();
        expect(dryRuns, <String>['a', 'b']);
      },
    );

    test('a bad registry URL is a usage error', () async {
      expect(
        await check().run(<String>[
          '--package',
          'demo',
          '--version',
          '1.0.0',
          '--registry',
          'pub.dev',
        ]),
        2,
      );
      expect(calls, isEmpty);
    });

    test('a package entry without a version is a usage error', () async {
      expect(await check().run(<String>['--package', 'demo']), 2);
      expect(calls, isEmpty);
    });

    test(
      'resolves the consumer\'s real entrypoints and runs flutter analyze',
      () async {
        String? capturedProbe;
        Future<ProcessResult> recorder(
          String executable,
          List<String> arguments,
          String directory,
        ) async {
          calls.add(<String>[executable, ...arguments, '@$directory']);
          if (arguments.length >= 2 &&
              arguments[0] == 'pub' &&
              arguments[1] == 'get') {
            final packageRoot = Directory(p.join(root.path, 'vendure_root'))
              ..createSync(recursive: true);
            Directory(p.join(packageRoot.path, 'lib'))
                .createSync(recursive: true);
            for (final file in <String>[
              'vendure.dart',
              'widgets.dart',
              'widgets.g.dart',
              'other.zorphy.dart',
            ]) {
              File(p.join(packageRoot.path, 'lib', file)).writeAsStringSync('');
            }
            // Neither a generated file nor a directory named `*.dart` is an
            // entrypoint a consumer may import.
            File(p.join(packageRoot.path, 'lib', 'generated.g.dart'))
                .writeAsStringSync('');
            File(p.join(packageRoot.path, 'lib', 'generated.zorphy.dart'))
                .writeAsStringSync('');
            Directory(p.join(packageRoot.path, 'lib', 'folder.dart'))
                .createSync();
            // A directory whose name ends in .dart: not a source, so it must
            // never become an export.
            Directory(p.join(packageRoot.path, 'lib', 'nested.dart'))
                .createSync();
            File(p.join(packageRoot.path, 'pubspec.yaml')).writeAsStringSync('''
name: vendure
version: 1.0.0
dependencies:
  flutter:
    sdk: flutter
''');
            Directory(p.join(directory, '.dart_tool'))
                .createSync(recursive: true);
            File(
              p.join(directory, '.dart_tool', 'package_config.json'),
            ).writeAsStringSync(
              jsonEncode(<String, Object>{
                'configVersion': 2,
                'packages': <Object>[
                  // Another package first: the consumer's own entry is found
                  // by name, never by position.
                  <String, Object>{
                    'name': 'other',
                    'rootUri': Directory(p.join(root.path, 'other_root')).uri
                        .toString(),
                    'packageUri': 'lib/',
                  },
                  <String, Object>{
                    'name': 'vendure',
                    'rootUri': packageRoot.uri.toString(),
                    'packageUri': 'lib/',
                  },
                ],
              }),
            );
          }
          if (arguments.isNotEmpty && arguments[0] == 'analyze') {
            capturedProbe = File(p.join(directory, 'lib', 'probe.dart'))
                .readAsStringSync();
          }
          return ProcessResult(calls.length, 0, 'OK', '');
        }

        expect(
          await check(runProcess: recorder).run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--check-consumer',
            'vendure',
          ]),
          0,
        );
        expect(calls.last.sublist(0, 3), <String>[
          'flutter',
          'analyze',
          '--fatal-infos',
        ]);
        expect(
          capturedProbe,
          contains("export 'package:vendure/vendure.dart';"),
        );
        expect(
          capturedProbe,
          contains("export 'package:vendure/widgets.dart';"),
        );
        expect(capturedProbe, isNot(contains('nested.dart')));
        expect(capturedProbe, isNot(contains('.g.dart')));
        expect(capturedProbe, isNot(contains('.zorphy.dart')));
        expect(capturedProbe, isNot(contains('folder.dart')));
      },
    );

    test(
      'retries pub get with flutter when the consumer pulls in the SDK',
      () async {
        Future<ProcessResult> needsFlutter(
          String executable,
          List<String> arguments,
          String directory,
        ) async {
          calls.add(<String>[executable, ...arguments]);
          if (arguments.length >= 2 &&
              arguments[0] == 'pub' &&
              arguments[1] == 'get' &&
              executable == 'dart') {
            return ProcessResult(
              1,
              1,
              '',
              "because it depends on flutter from sdk",
            );
          }
          return ProcessResult(0, 0, '', '');
        }

        expect(
          await check(runProcess: needsFlutter).run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--check-consumer',
            'zuraffa_core',
          ]),
          0,
        );
        expect(calls[1].sublist(0, 3), <String>['dart', 'pub', 'get']);
        expect(calls[2].sublist(0, 3), <String>['flutter', 'pub', 'get']);
        expect(calls.last.sublist(0, 3), <String>[
          'flutter',
          'analyze',
          '--fatal-infos',
        ]);
      },
    );
  });

  group('CLI surface (subprocess)', () {
    Future<ProcessResult> runCli(List<String> arguments) => Process.run(
      Platform.resolvedExecutable,
      <String>['run', 'bin/local_ci.dart', ...arguments],
    );

    test(
      'a malformed argument prints parser usage, not Instance of ArgParser',
      () async {
        final result = await runCli(<String>['publish-check', '--bogus-flag']);
        final err = result.stderr.toString();

        expect(result.exitCode, 2);
        expect(err, isNot(contains("Instance of 'ArgParser'")));
        expect(err, contains('--package'));
      },
    );
  });

  group('transient registry errors are retried until live (issue 319)', () {
    Future<int> runWithFlaky(Object firstError) async {
      var attempts = 0;
      final client = MockClient((request) async {
        attempts += 1;
        if (attempts == 1) throw firstError;
        if (request.url.path == '/api/packages/demo') {
          return http.Response(
            jsonEncode(<String, Object>{
              'name': 'demo',
              'versions': <Object>[
                <String, Object>{'version': '1.0.0'},
              ],
            }),
            200,
          );
        }
        return http.Response('{"version":"1.0.0"}', 200);
      });

      final code = await check(client: client).run(<String>[
        '--package',
        'demo',
        '--version',
        '1.0.0',
        '--wait-live',
        '--wait-seconds',
        '10',
      ]);
      expect(attempts, greaterThanOrEqualTo(2));
      expect(output(), contains('is live'));
      return code;
    }

    test('TimeoutException on the first attempt retries and exits 0', () async {
      expect(await runWithFlaky(TimeoutException('stalled registry')), 0);
    });

    test('SocketException on the first attempt retries and exits 0', () async {
      expect(await runWithFlaky(SocketException('stalled socket')), 0);
    });

    test(
      'a registry that stalls past the deadline exits 1 without hanging',
      () async {
        final client = MockClient(
          (request) => Completer<http.Response>().future, // never completes
        );
        final command = PublishCheck(
          root: root.path,
          runProcess: fakeRun,
          client: client,
          emit: lines.add,
          pollInterval: const Duration(seconds: 1),
          sleep: (duration) async {
            clock = clock.add(duration);
            if (clock.difference(DateTime(2026)).inHours >= 1) {
              throw StateError('the poll never stopped');
            }
          },
          now: () => clock,
        );
        final stopwatch = Stopwatch()..start();
        final code = await command
            .run(<String>[
              '--package',
              'demo',
              '--version',
              '1.0.0',
              '--wait-live',
              '--wait-seconds',
              '2',
            ])
            .timeout(const Duration(seconds: 8));
        stopwatch.stop();
        expect(code, 1, reason: 'must exit 1 at the deadline, not hang');
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 6)));
        expect(output(), contains('timed out after 2s'));
      },
    );
  });

  group('per-request budget cannot overshoot --wait-seconds (PR #363)', () {
    test('a fast first GET followed by a stalling second GET exits at '
        '--wait-seconds, not past it', () async {
      // The first GET consumes budget (simulated by advancing the fake
      // clock), so the second GET must be budgeted on the remaining
      // deadline instead of a value captured before the first GET.
      var fakeClock = DateTime(2026, 1, 1);
      var firstListingDone = false;
      final client = MockClient((request) async {
        if (request.url.path == '/api/packages/demo') {
          if (!firstListingDone) {
            firstListingDone = true;
            fakeClock = fakeClock.add(const Duration(seconds: 6));
          }
          return http.Response(
            jsonEncode(<String, Object>{
              'name': 'demo',
              'versions': <Object>[
                <String, Object>{'version': '1.0.0'},
              ],
            }),
            200,
          );
        }
        return Completer<http.Response>().future; // stalls: version doc
      });
      final command = PublishCheck(
        root: root.path,
        runProcess: fakeRun,
        client: client,
        emit: lines.add,
        pollInterval: const Duration(seconds: 3),
        sleep: (duration) async {
          fakeClock = fakeClock.add(duration);
        },
        now: () => fakeClock,
      );
      final stopwatch = Stopwatch()..start();
      final code = await command
          .run(<String>[
            '--package',
            'demo',
            '--version',
            '1.0.0',
            '--wait-live',
            '--wait-seconds',
            '8',
          ])
          .timeout(const Duration(seconds: 20));
      stopwatch.stop();
      expect(code, 1, reason: 'must exit 1 at the deadline');
      // The stalling second GET is budgeted on the ~2s left when it starts
      // (8s - 6s consumed by the first GET), so the poll exits at the
      // deadline. The old code reused the 8s budget captured before the
      // first GET and the poll ran ~6s past it.
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 5)),
        reason: 'the poll must not run past --wait-seconds',
      );
      expect(output(), contains('timed out after 8s'));
    });
  });
}
