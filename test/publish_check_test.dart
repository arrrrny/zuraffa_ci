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
  late DateTime clock;
  late bool sawPubspecInWorktree;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_publish_');
    calls = <List<String>>[];
    lines = <String>[];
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
        await check(
          gitProcess: gitFake,
        ).run(<String>['--package', 'demo', '--version', '1.0.0']),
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
        await check(
          exitCode: 1,
        ).run(<String>['--package', 'demo', '--version', '1.0.0']),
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
          'demo 1.0.0 on pub.dev',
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
          'Usage: zci publish-check --package <name> --version <semver>',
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
          capturedPubspec = File(
            p.join(directory, 'pubspec.yaml'),
          ).readAsStringSync();
          capturedProbe = File(
            p.join(directory, 'lib', 'probe.dart'),
          ).readAsStringSync();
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
}
