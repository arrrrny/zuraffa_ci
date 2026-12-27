import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'harness.dart';

/// Runs REQ-13 through REQ-18.
Future<void> runReq13To18(
  ExampleHarness harness,
  String repoRoot,
  CompiledClis clis,
) async {
  await _req13ManifestAndFileLength(harness);
  await _req14PublishCheckAndInit(harness);
  await _req15WorkspaceAndAppGate(harness);
  await _req16ApiGolden(harness);
  await _req17DispatcherAndClis(harness, repoRoot, clis);
  await _req18ApiSummaryCli(harness, clis);
}

Future<void> _req13ManifestAndFileLength(ExampleHarness harness) async {
  // 1. Clean kernel fixture + untracked pubspec_overrides.yaml ignored.
  await withTempDir('zci_ex_req13_ok_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', '''
name: clean_pkg
version: 1.0.0
environment:
  sdk: ^3.14.0
''');
    writeFile(dir.path, 'lib/clean_pkg.dart', 'int ok() => 1;\n');
    initGitRepo(dir.path);
    // Untracked local overrides must be ignored by ManifestCheck.
    writeFile(dir.path, 'pubspec_overrides.yaml', '''
dependency_overrides:
  some_local:
    path: ../some_local
''');
    final checkClean = ManifestCheck(root: dir.path, emit: (_) {});
    try {
      checkEq(
        checkClean.check('kernel').length,
        0,
        'clean kernel ignores untracked pubspec_overrides.yaml',
      );
      // Track the overrides file -> now ManifestCheck must flag it.
      runOkSync('git', <String>[
        'add',
        'pubspec_overrides.yaml',
      ], cwd: dir.path);
      final trackedViolations = checkClean.check('kernel');
      check(
        trackedViolations.any(
          (v) => v.message.contains('dependency_overrides'),
        ),
        'tracked pubspec_overrides.yaml flagged',
      );
    } finally {
      checkClean.close();
    }
  });

  // 2. Dual-host drift + reverse-registry leakage + ecosystem-dart offline registry.
  await withTempDir('zci_ex_req13_reg_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', '''
name: zuraffa_demo
version: 1.0.0
publish_to: https://pub.zuzu.dev
environment:
  sdk: ^3.14.0
dependencies:
  private_only: ^1.0.0
''');
    writeFile(dir.path, 'registry.yaml', '- private_only\n');
    final checkReg = ManifestCheck(root: dir.path, emit: (_) {});
    try {
      final List<ManifestViolation> drift = checkReg.check(
        'ecosystem-dart',
        pubZuzuDevPackages: const <String>{'private_only'},
      );
      check(
        drift.any((v) => v.message.contains('dual-host-drift')),
        'dual-host-drift caught on pub.dev-only package',
      );
      checkEq(
        await checkReg.run(<String>[
          '--profile',
          'ecosystem-dart',
          '--registry',
          'registry.yaml',
        ]),
        1,
        'ManifestCheck --registry exits 1 on violation',
      );
    } finally {
      checkReg.close();
    }

    // Reverse-registry leakage: pub.dev package depending on pub.zuzu.dev package.
    writeFile(dir.path, 'pubspec.yaml', '''
name: public_demo
version: 1.0.0
environment:
  sdk: ^3.14.0
dependencies:
  private_only: ^1.0.0
''');
    final checkLeak = ManifestCheck(root: dir.path, emit: (_) {});
    try {
      final violations = checkLeak.check(
        'ecosystem-dart',
        pubZuzuDevPackages: const <String>{'private_only'},
      );
      check(
        violations.any((v) => v.message.contains('reverse-registry-leakage')),
        'reverse-registry-leakage caught',
      );
    } finally {
      checkLeak.close();
    }
  });

  // 3. Legacy v7 dep in app profile.
  await withTempDir('zci_ex_req13_app_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', '''
name: demo_app
version: 1.0.0
environment:
  sdk: ^3.14.0
dependencies:
  get_it: ^8.0.0
''');
    final checkApp = ManifestCheck(root: dir.path, emit: (_) {});
    try {
      final violations = checkApp.check('app');
      check(
        violations.any((v) => v.message.contains('get_it')),
        'app profile catches legacy v7 get_it dependency',
      );
    } finally {
      checkApp.close();
    }
  });

  // 4. Missing endorsement in federated-plugin profile.
  await withTempDir('zci_ex_req13_fed_', (dir) async {
    writeFile(dir.path, 'packages/my_plug/pubspec.yaml', '''
name: my_plug
version: 1.0.0
flutter:
  plugin:
    platforms:
      ios:
        default_package: my_plug_ios
''');
    writeFile(dir.path, 'packages/my_plug_ios/pubspec.yaml', '''
name: my_plug_ios
version: 1.0.0
''');
    writeFile(dir.path, 'packages/my_plug_android/pubspec.yaml', '''
name: my_plug_android
version: 1.0.0
''');
    final checkFed = ManifestCheck(root: dir.path, emit: (_) {});
    try {
      final violations = checkFed.check('federated-plugin');
      check(
        violations.any((v) => v.message.contains('not endorsed')),
        'federated-plugin catches unendorsed platform package',
      );
    } finally {
      checkFed.close();
    }
  });

  // 5. FileLengthCheck: POSIX wc -l, exclusions, ratchet allowlist, fail-closed.
  await withTempDir('zci_ex_req13_len_', (dir) async {
    // Exactly 5 visual lines, 4 newlines (no trailing newline) -> wc -l == 4.
    writeFile(dir.path, 'lib/exact.dart', 'a\nb\nc\nd\ne');
    // Generated file over limit must be excluded.
    writeFile(dir.path, 'lib/gen.zorphy.dart', 'x\n' * 20);
    writeFile(dir.path, 'lib/gen.g.dart', 'y\n' * 20);
    // Over ceiling (not allowlisted).
    writeFile(dir.path, 'lib/too_long.dart', 'z\n' * 6);
    // Shrunk allowlist entry (now 3 lines <= max 4).
    writeFile(dir.path, 'lib/shrunk.dart', 's\n' * 3);
    // Over-baseline allowlist entry (now 7 lines > baseline 5).
    writeFile(dir.path, 'lib/grew.dart', 'g\n' * 7);
    // Clean allowlist entry (now 5 lines <= baseline 6).
    writeFile(dir.path, 'lib/within.dart', 'w\n' * 5);

    writeFile(dir.path, 'allowlist.txt', '''
lib/gone.dart 10
lib/shrunk.dart 8
lib/grew.dart 5
lib/within.dart 6
''');

    final linesOut = <String>[];
    final checker = FileLengthCheck(root: dir.path, emit: linesOut.add);
    final exit = await checker.run(<String>[
      '--max-lines',
      '4',
      '--allowlist',
      'allowlist.txt',
      '--format',
      'json',
    ]);
    checkEq(exit, 1, 'FileLengthCheck exits 1 with issues');
    final decoded = jsonDecode(linesOut.join('\n')) as Map<Object?, Object?>;
    final issues = (decoded['issues'] as List<Object?>)
        .cast<Map<Object?, Object?>>();
    final kinds = issues.map((i) => i['kind']).toSet();
    check(kinds.contains('exceeded'), 'reported exceeded');
    check(kinds.contains('allowlist-stale'), 'reported allowlist-stale');
    check(kinds.contains('allowlist-shrunk'), 'reported allowlist-shrunk');
    check(
      kinds.contains('allowlist-over-baseline'),
      'reported allowlist-over-baseline',
    );
    check(
      !issues.any((i) => i['path'] == 'lib/exact.dart'),
      'POSIX wc -l counts 4 newlines on 5-visual-line file (within ceiling 4)',
    );
    check(
      !issues.any((i) => i['path'] == 'lib/within.dart'),
      'clean allowlist entry produced no issue',
    );

    // Exercise public model classes explicitly.
    final sampleIssue = FileLengthIssue(
      path: 'lib/a.dart',
      kind: FileLengthKind.exceeded,
      lines: 10,
      limit: 4,
    );
    final sampleReport = FileLengthReport(
      maxLines: 4,
      roots: const <String>['lib'],
      scanned: const <String>['lib/a.dart'],
      excluded: const <String>['lib/gen.g.dart'],
      issues: <FileLengthIssue>[sampleIssue],
    );
    check(!sampleReport.ok, 'FileLengthReport.ok false when issues non-empty');

    // Invalid --max-lines 0 exits 2.
    checkEq(
      await checker.run(<String>['--max-lines', '0']),
      2,
      'FileLengthCheck --max-lines 0 exits 2',
    );
  });

  // Zero non-excluded .dart files fails closed (exit 2).
  await withTempDir('zci_ex_req13_empty_', (dir) async {
    writeFile(dir.path, 'lib/only.g.dart', 'int x = 1;\n');
    final checker = FileLengthCheck(root: dir.path, emit: (_) {});
    checkEq(
      await checker.run(const <String>[]),
      2,
      'FileLengthCheck zero non-excluded files exits 2',
    );
  });

  harness.pass('REQ-13', 'Manifest Check & File Length Check');
}

Future<void> _req14PublishCheckAndInit(ExampleHarness harness) async {
  // 1. PublishCheck against loopback HTTP registry.
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var mode = 'live';
  final sub = server.listen((request) async {
    final path = request.uri.path;
    if (mode == 'error') {
      request.response.statusCode = 500;
      request.response.write('server error');
    } else if (mode == 'missing') {
      request.response.statusCode = 404;
      request.response.write('not found');
    } else if (path == '/api/packages/pub_demo') {
      request.response.statusCode = 200;
      request.response.write(
        jsonEncode(<String, Object?>{
          'versions': <Object?>[
            <String, Object?>{'version': '1.0.0'},
          ],
        }),
      );
    } else if (path == '/api/packages/pub_demo/versions/1.0.0') {
      request.response.statusCode = 200;
      request.response.write(jsonEncode(<String, Object?>{'version': '1.0.0'}));
    } else {
      request.response.statusCode = 404;
    }
    await request.response.close();
  });
  try {
    final registryUrl = 'http://127.0.0.1:${server.port}';
    await withTempDir('zci_ex_req14_pub_', (dir) async {
      writeFile(
        dir.path,
        'pubspec.yaml',
        'name: pub_demo\nversion: 1.0.0\nenvironment:\n  sdk: ^3.14.0\n',
      );
      initGitRepo(dir.path);

      final client = http.Client();
      try {
        final checker = PublishCheck(
          root: dir.path,
          client: client,
          pollInterval: const Duration(milliseconds: 20),
          runProcess: (_, _, _) async => ProcessResult(0, 0, 'clean\n', ''),
          emit: (_) {},
        );
        mode = 'live';
        checkEq(
          await checker.check(
            package: 'pub_demo',
            version: '1.0.0',
            waitLive: true,
            waitSeconds: 1,
            registry: registryUrl,
          ),
          0,
          'PublishCheck passes when version live on loopback registry',
        );
        mode = 'missing';
        checkEq(
          await checker.check(
            package: 'pub_demo',
            version: '1.0.0',
            waitLive: true,
            waitSeconds: 1,
            registry: registryUrl,
          ),
          1,
          'PublishCheck fails on 404 missing version',
        );
        mode = 'error';
        checkEq(
          await checker.check(
            package: 'pub_demo',
            version: '1.0.0',
            waitLive: true,
            waitSeconds: 1,
            registry: registryUrl,
          ),
          1,
          'PublishCheck fails on HTTP 500 error',
        );
      } finally {
        client.close();
      }
    });
  } finally {
    await sub.cancel();
    await server.close(force: true);
  }

  // 2. ZciInit scaffolding contracts.
  const sha = '0123456789abcdef0123456789abcdef01234567';
  await withTempDir('zci_ex_req14_init_', (dir) async {
    final mutCalls = <List<String>>[];
    final init = ZciInit(
      root: dir.path,
      environment: const <String, String>{},
      emit: (_) {},
      emitError: (_) {},
      runProcess: (exe, args, cwd) async {
        mutCalls.add(<String>[exe, ...args]);
        return ProcessResult(0, 0, '', '');
      },
    );

    // Refused without --ref.
    checkEq(
      await init.run(<String>['--profile', 'kernel']),
      2,
      'ZciInit refuses without --ref',
    );
    // Refused with --mutation and no --mutation-ref (writes nothing).
    checkEq(
      await init.run(<String>[
        '--profile',
        'kernel',
        '--ref',
        sha,
        '--mutation',
      ]),
      2,
      'ZciInit refuses --mutation without --mutation-ref',
    );
    check(dir.listSync().isEmpty, 'failed --mutation wrote zero files');

    // --dry-run writes zero files.
    checkEq(
      await init.run(<String>[
        '--profile',
        'kernel',
        '--ref',
        sha,
        '--dry-run',
      ]),
      0,
      'ZciInit --dry-run exits 0',
    );
    check(dir.listSync().isEmpty, 'ZciInit --dry-run wrote zero files');

    // Write kernel + mutation callers.
    checkEq(
      await init.run(<String>[
        '--profile',
        'kernel',
        '--ref',
        sha,
        '--mutation',
        '--mutation-ref',
        sha,
      ]),
      0,
      'ZciInit kernel --mutation exits 0',
    );
    final ciYml = File(p.join(dir.path, '.github/workflows/ci.yml'))
        .readAsStringSync();
    check(ciYml.contains('pull_request:'), 'ci.yml has pull_request trigger');
    check(ciYml.contains('push:'), 'ci.yml has push trigger');
    check(
      ciYml.contains('cancel-in-progress: true'),
      'ci.yml uses cancel-in-progress: true',
    );
    check(
      File(p.join(dir.path, 'scripts/local_ci.sh')).existsSync() &&
          File(p.join(dir.path, 'scripts/zci_engine.sh')).existsSync() &&
          File(p.join(dir.path, 'hooks/pre_commit.sh')).existsSync(),
      'ZciInit scaffolded scripts and hooks',
    );
    checkEq(mutCalls.length, 1, 'ZciInit invoked zmutation_gate init once');

    // Refuses overwrite without --force.
    checkEq(
      await init.run(<String>['--profile', 'app', '--ref', sha]),
      2,
      'ZciInit refuses overwrite without --force',
    );
    // Allows overwrite with --force.
    checkEq(
      await init.run(<String>['--profile', 'app', '--ref', sha, '--force']),
      0,
      'ZciInit --force overwrites for app profile',
    );
    final appYml = File(p.join(dir.path, '.github/workflows/ci.yml'))
        .readAsStringSync();
    check(
      appYml.contains('reusable-zuraffa-app.yml@$sha'),
      'app profile pins reusable-zuraffa-app.yml',
    );
  });

  harness.pass('REQ-14', 'Publish Check & Init Scaffolding');
}

Future<void> _req15WorkspaceAndAppGate(ExampleHarness harness) async {
  // Reference StreamingProcessStep typedef explicitly.
  Future<ProcessResult> streamingProbeImpl(
    String exe,
    List<String> args,
    String cwd, {
    void Function(String line)? onLine,
  }) async => ProcessResult(0, 0, '', '');
  final StreamingProcessStep streamingProbe = streamingProbeImpl;
  checkEq(
    (await streamingProbe('true', const <String>[], '.')).exitCode,
    0,
    'StreamingProcessStep',
  );

  await withTempDir('zci_ex_req15_', (dir) async {
    writeFile(
      dir.path,
      'pubspec.yaml',
      'name: ws_root\nworkspace:\n  - packages/pkg_a\n  - packages/pkg_b\n',
    );
    writeFile(
      dir.path,
      'packages/pkg_a/pubspec.yaml',
      'name: pkg_a\nenvironment:\n  sdk: ^3.14.0\n',
    );
    writeFile(dir.path, 'packages/pkg_b/pubspec.yaml', '''
name: pkg_b
environment:
  sdk: ^3.14.0
dependencies:
  pkg_a: ^1.0.0
''');

    final recorded = <String>[];
    var failPkg = '';
    Future<ProcessResult> fakeStepImpl(
      String exe,
      List<String> args,
      String cwd,
    ) async {
      recorded.add('${p.basename(cwd)}:$exe ${args.join(' ')}');
      if (failPkg.isNotEmpty && p.basename(cwd) == failPkg) {
        return ProcessResult(0, 9, '', 'step boom');
      }
      return ProcessResult(0, 0, '', '');
    }

    final ProcessStep fakeStep = fakeStepImpl;
    final ws = WorkspaceCommand(
      root: dir.path,
      runProcess: fakeStep,
      makeCacheDir: () => dir,
      emit: (_) {},
      emitError: (_) {},
    );
    final List<WorkspacePackage> found = ws.discover();
    check(
      found.any((pkg) => pkg.name == 'pkg_a') &&
          found.any((pkg) => pkg.name == 'pkg_b'),
      'WorkspaceCommand discovers packages/*',
    );
    final ordered = ws.topologicalOrder(found);
    check(
      ordered.indexWhere((pkg) => pkg.name == 'pkg_a') <
          ordered.indexWhere((pkg) => pkg.name == 'pkg_b'),
      'topologicalOrder places pkg_a before pkg_b',
    );

    for (final op in const <String>[
      'format',
      'analyze',
      'test',
      'all',
      'pub-get',
    ]) {
      recorded.clear();
      checkEq(
        await ws.run(<String>[op, '--packages', 'pkg_*', '--progress', 'none']),
        0,
        'workspace $op exits 0',
      );
      check(
        recorded.any((line) => line.startsWith('pkg_a:')) &&
            recorded.any((line) => line.startsWith('pkg_b:')),
        'workspace $op visited both packages',
      );
    }

    failPkg = 'pkg_b';
    checkEq(
      await ws.run(<String>[
        'test',
        '--packages',
        'pkg_*',
        '--progress',
        'none',
      ]),
      9,
      'workspace propagates non-zero exit code',
    );
    checkEq(
      await ws.run(<String>['test', '--packages', 'does_not_exist']),
      2,
      'workspace matching zero packages exits 2',
    );

    // AppGate verification + explicit AppGateStep reference.
    final sampleStep = AppGateStep(
      id: 'custom',
      description: 'demo',
      run: () async => 0,
    );
    checkEq(await sampleStep.run(), 0, 'AppGateStep runs');

    final ranSteps = <String>[];
    String? failAt;
    final gate = AppGate(
      root: dir.path,
      makeCacheDir: () => dir,
      emit: (_) {},
      emitError: (_) {},
      runProcess: (exe, args, cwd) async {
        final key = '$exe ${args.join(' ')}';
        ranSteps.add(key);
        final fail = failAt;
        if (fail != null && key.contains(fail)) {
          return ProcessResult(0, 1, '', 'boom');
        }
        return ProcessResult(0, 0, '', '');
      },
      runManifest: (_) async {
        ranSteps.add('manifest');
        return 0;
      },
      runCoverage: (_) async {
        ranSteps.add('coverage');
        return 0;
      },
    );
    checkEq(
      await gate.run(<String>['--skip', 'mutation', '--progress', 'none']),
      0,
      'AppGate passes with --skip mutation',
    );
    check(
      !ranSteps.any((s) => s.contains('zmutation_gate')),
      '--skip mutation prevented mutation step',
    );

    ranSteps.clear();
    failAt = 'analyze';
    checkEq(
      await gate.run(<String>['--progress', 'none']),
      1,
      'AppGate fails on analyze failure',
    );
    check(!ranSteps.contains('manifest'), 'AppGate halted after first failure');

    checkEq(
      await gate.run(<String>['--skip', 'no-such-step']),
      2,
      'AppGate rejects unknown --skip step',
    );
  });

  harness.pass('REQ-15', 'Workspace Orchestration & App Gate');
}

Future<void> _req16ApiGolden(ExampleHarness harness) async {
  const goldenA = '''
environment:
  sdk: ^3.14.0
dependencies:
  meta: ^1.15.0
library demo;
class Greeter (^3.9.1) {
  String hi();
}
''';
  const goldenB = '''
environment:
  sdk: ^3.15.0
dependencies:
  meta: ^1.16.0
library demo;
class Greeter (^3.10.0) {
  String hi();
}
''';
  const goldenRenamed = '''
environment:
  sdk: ^3.14.0
dependencies:
  meta: ^1.15.0
library demo;
class Welcomer (^3.9.1) {
  String hi();
}
''';

  final normA = normalizeApiGolden(goldenA);
  final normB = normalizeApiGolden(goldenB);
  checkEq(
    apiGoldenDiff(normA, normB).length,
    0,
    'normalized diff ignores version churn',
  );
  check(
    apiGoldenDiff(goldenA, goldenB).isNotEmpty,
    'strict diff flags version churn',
  );
  final renamedDiff = apiGoldenDiff(normA, normalizeApiGolden(goldenRenamed));
  check(
    renamedDiff.any((l) => l.startsWith('- class Greeter')) &&
        renamedDiff.any((l) => l.startsWith('+ class Welcomer')),
    'apiGoldenDiff isolates renamed declaration',
  );
  checkEq(
    normalizeApiGolden('library plain;\nint value();\n'),
    'library plain;\nint value();\n',
    'normalizeApiGolden preserves golden without environment block',
  );

  await withTempDir('zci_ex_req16_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', 'name: golden_demo\n');
    var emittedFresh = goldenB;
    final cmd = ApiGoldenCommand(
      root: dir.path,
      report: (_) {},
      runProcess: (exe, args, cwd) async {
        if (args.contains('--write')) {
          writeFile(dir.path, 'api.txt', goldenA);
          return ProcessResult(0, 0, '', '');
        }
        final outIdx = args.indexOf('--output');
        File(args[outIdx + 1]).writeAsStringSync(emittedFresh);
        return ProcessResult(0, 0, '', '');
      },
    );
    checkEq(await cmd.run(<String>['write']), 0, 'api-golden write');
    checkEq(await cmd.run(<String>['check']), 0, 'api-golden normalized check');
    checkEq(
      await cmd.run(<String>['check', '--strict']),
      1,
      'api-golden --strict flags version drift',
    );
    emittedFresh = goldenRenamed;
    checkEq(
      await cmd.run(<String>['check']),
      1,
      'api-golden check flags renamed symbol',
    );
    checkEq(
      await cmd.run(<String>['check', '--allow-non-public-types']),
      2,
      'api-golden rejects --allow-non-public-types',
    );
  });

  harness.pass('REQ-16', 'API Golden Diff & Normalization');
}

Future<void> _req17DispatcherAndClis(
  ExampleHarness harness,
  String repoRoot,
  CompiledClis clis,
) async {
  // Programmatic runLocalCi checks.
  checkEq(await runLocalCi(const <String>['version']), 0, 'runLocalCi version');
  checkEq(
    await runLocalCi(const <String>['version', '--satisfies', '^1.0.0']),
    0,
    'runLocalCi version --satisfies ^1.0.0',
  );
  checkEq(
    await runLocalCi(const <String>['version', '--satisfies', '^99.0.0']),
    1,
    'runLocalCi version --satisfies ^99.0.0',
  );

  // Confirm pubspec executable mapping matches bin/zci.dart & bin/local_ci.dart.
  final pubspec = loadYaml(
    File(p.join(repoRoot, 'pubspec.yaml')).readAsStringSync(),
  ) as YamlMap;
  final executables = pubspec['executables'] as YamlMap;
  checkEq(executables['zci'], 'local_ci', 'pubspec zci executable mapping');
  checkEq(executables['local_ci'], 'local_ci', 'pubspec local_ci mapping');

  final dartExe = Platform.resolvedExecutable;
  final zciBin = clis.zci;
  final localCiBin = clis.localCi;
  final runOs = Platform.operatingSystem == 'macos'
      ? 'macos-latest'
      : 'ubuntu-latest';
  const sha = '0123456789abcdef0123456789abcdef01234567';

  await withTempDir('zci_ex_req17_', (dir) async {
    writeFile(
      dir.path,
      'pubspec.yaml',
      'name: cli_fixture\nversion: 1.0.0\nenvironment:\n  sdk: ^3.14.0\n',
    );
    writeFile(dir.path, 'lib/cli_fixture.dart', 'int one() => 1;\n');
    writeFile(dir.path, '.github/workflows/ci.yml', '''
name: CI
on: [pull_request]
jobs:
  quick:
    runs-on: $runOs
    steps:
      - name: Check
        run: echo ok
''');
    initGitRepo(dir.path);

    // Both entrypoints share version output and exit codes.
    final zciVer = await Process.run(dartExe, <String>[
      zciBin,
      '--version',
    ], workingDirectory: dir.path).timeout(const Duration(seconds: 30));
    final localVer = await Process.run(dartExe, <String>[
      localCiBin,
      '--version',
    ], workingDirectory: dir.path).timeout(const Duration(seconds: 30));
    checkEq(zciVer.exitCode, 0, 'zci --version exit 0');
    checkEq(localVer.exitCode, 0, 'local_ci --version exit 0');
    checkEq(
      zciVer.stdout.toString().trim(),
      packageVersion,
      'zci --version matches packageVersion',
    );
    checkEq(
      localVer.stdout.toString().trim(),
      zciVer.stdout.toString().trim(),
      'zci and local_ci versions match',
    );

    // --list, --dry-run, --json
    final listRes = await Process.run(dartExe, <String>[
      zciBin,
      '--list',
    ], workingDirectory: dir.path);
    checkEq(listRes.exitCode, 0, 'zci --list exit 0');
    final dryRes = await Process.run(dartExe, <String>[
      zciBin,
      '--dry-run',
    ], workingDirectory: dir.path);
    checkEq(dryRes.exitCode, 0, 'zci --dry-run exit 0');
    // Probe whether `local_ci --json` keeps stdout pure JSON without --quiet.
    final rawJsonRes = await Process.run(dartExe, <String>[
      localCiBin,
      '--json',
    ], workingDirectory: dir.path);
    checkEq(rawJsonRes.exitCode, 0, 'local_ci --json exit 0');
    var jsonWorkaround = false;
    Map<Object?, Object?> jsonDoc;
    try {
      jsonDoc =
          jsonDecode(rawJsonRes.stdout.toString()) as Map<Object?, Object?>;
    } on FormatException {
      // WORKAROUND(arrrrny/zuraffa_ci#272): `local_ci --json` writes runner
      // narration to stdout unless `--quiet` is also passed (lib/src/cli.dart:403,414).
      jsonWorkaround = true;
      final quietJsonRes = await Process.run(dartExe, <String>[
        localCiBin,
        '--json',
        '--quiet',
      ], workingDirectory: dir.path);
      checkEq(quietJsonRes.exitCode, 0, 'local_ci --json --quiet exit 0');
      jsonDoc =
          jsonDecode(quietJsonRes.stdout.toString()) as Map<Object?, Object?>;
    }
    checkEq(jsonDoc['engine'], packageVersion, 'local_ci --json engine');
    checkEq(jsonDoc['passed'], true, 'local_ci --json passed');

    // Subcommands offline in fixture.
    checkEq(
      (await Process.run(dartExe, <String>[
        zciBin,
        'file-length-check',
      ], workingDirectory: dir.path)).exitCode,
      0,
      'zci file-length-check exit 0',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        zciBin,
        'manifest-check',
        '--profile',
        'ecosystem-dart',
      ], workingDirectory: dir.path)).exitCode,
      0,
      'zci manifest-check exit 0',
    );
    final initDryRes = await Process.run(dartExe, <String>[
      zciBin,
      'init',
      '--dry-run',
      '--dir',
      'scaffold_target',
      '--profile',
      'kernel',
      '--ref',
      sha,
    ], workingDirectory: dir.path);
    checkEq(
      initDryRes.exitCode,
      0,
      'zci init --dry-run exit 0 (stderr: ${initDryRes.stderr})',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        zciBin,
        'release-audit',
        '--root',
        dir.path,
        '--no-fetch',
      ], workingDirectory: dir.path)).exitCode,
      0,
      'zci release-audit --no-fetch exit 0',
    );

    // Invalid usage -> exit 2.
    checkEq(
      (await Process.run(dartExe, <String>[
        zciBin,
        '--definitely-unknown-flag',
      ], workingDirectory: dir.path)).exitCode,
      2,
      'zci unknown flag exit 2',
    );

    // ZCI_MIN_VERSION=99.0.0 refused with exit 2 and names activation remedy.
    final minVerRes = await Process.run(
      dartExe,
      <String>[zciBin, '--dry-run'],
      workingDirectory: dir.path,
      environment: const <String, String>{'ZCI_MIN_VERSION': '99.0.0'},
    );
    checkEq(minVerRes.exitCode, 2, 'ZCI_MIN_VERSION=99.0.0 exit 2');
    check(
      minVerRes.stderr.toString().contains('dart pub global activate'),
      'ZCI_MIN_VERSION stderr names activation remedy',
    );

    // Unrequested full-scope mutation workflow refused before running.
    writeFile(dir.path, '.github/workflows/full_mut.yml', '''
name: Mut
on: [pull_request]
jobs:
  mutate:
    runs-on: $runOs
    steps:
      - name: Full sweep
        run: dart run zuraffa_mutation_gate:zmutation_gate --run mutation-scope.xml
''');
    final refusedMut = await Process.run(dartExe, <String>[
      zciBin,
      '--workflow',
      'full_mut.yml',
    ], workingDirectory: dir.path);
    checkEq(refusedMut.exitCode, 2, 'full-scope mutation refused with exit 2');
    check(
      refusedMut.stderr.toString().contains('full-scope'),
      'full-scope refusal names reason',
    );

    // Real api-golden write/check invoked from repoRoot against temp package.
    writeFile(
      dir.path,
      '.dart_tool/package_config.json',
      jsonEncode(<String, Object?>{
        'configVersion': 2,
        'packages': <Object?>[
          <String, Object?>{
            'name': 'cli_fixture',
            'rootUri': '../',
            'packageUri': 'lib/',
            'languageVersion': '3.14',
          },
        ],
      }),
    );
    final rawGoldenWrite = await Process.run(dartExe, <String>[
      zciBin,
      'api-golden',
      'write',
      '--package-path',
      dir.path,
    ], workingDirectory: repoRoot);
    var goldenWorkaround = false;
    if (rawGoldenWrite.exitCode == 0) {
      checkEq(
        (await Process.run(dartExe, <String>[
          zciBin,
          'api-golden',
          'check',
          '--package-path',
          dir.path,
        ], workingDirectory: repoRoot)).exitCode,
        0,
        'zci api-golden check exit 0',
      );
    } else {
      // WORKAROUND(arrrrny/zuraffa_ci#273): ApiGoldenCommand invokes
      // `dart run api_summary` instead of the vendored `zuraffa_ci:api_summary`
      // executable (lib/src/api_golden.dart:174-181, 258-264).
      check(
        rawGoldenWrite.stdout.toString().contains('api_summary') ||
            rawGoldenWrite.stderr.toString().contains('api_summary'),
        'expected api_summary lookup failure, got: ${rawGoldenWrite.stdout}\n${rawGoldenWrite.stderr}',
      );
      goldenWorkaround = true;
      final goldenCmd = ApiGoldenCommand(
        root: repoRoot,
        report: (_) {},
        runProcess: (exe, args, cwd) {
          if (exe == 'dart' &&
              args.length >= 2 &&
              args[0] == 'run' &&
              args[1] == 'api_summary') {
            return Process.run(dartExe, <String>[
              clis.apiSummary,
              ...args.sublist(2),
            ], workingDirectory: cwd);
          }
          return Process.run(exe, args, workingDirectory: cwd);
        },
      );
      checkEq(
        await goldenCmd.run(<String>['write', '--package-path', dir.path]),
        0,
        'ApiGoldenCommand write via vendored api_summary',
      );
      checkEq(
        await goldenCmd.run(<String>['check', '--package-path', dir.path]),
        0,
        'ApiGoldenCommand check via vendored api_summary',
      );
    }
    final issues = <String>[
      if (jsonWorkaround) 'arrrrny/zuraffa_ci#272',
      if (goldenWorkaround) 'arrrrny/zuraffa_ci#273',
    ];
    if (issues.isNotEmpty) {
      harness.workaround(
        'REQ-17',
        'Dispatcher & CLI Subprocesses (local_ci --json needs --quiet; api-golden lookup)',
        issues.join(', '),
      );
    } else {
      harness.pass('REQ-17', 'Dispatcher & CLI Subprocesses (zci, local_ci)');
    }
  });
}

Future<void> _req18ApiSummaryCli(
  ExampleHarness harness,
  CompiledClis clis,
) async {
  final dartExe = Platform.resolvedExecutable;
  final bin = clis.apiSummary;

  await withTempDir('zci_ex_req18_', (dir) async {
    writeFile(
      dir.path,
      'pubspec.yaml',
      'name: sample_api\nversion: 1.0.0\nenvironment:\n  sdk: ^3.14.0\n',
    );
    writeFile(
      dir.path,
      '.dart_tool/package_config.json',
      jsonEncode(<String, Object?>{
        'configVersion': 2,
        'packages': <Object?>[
          <String, Object?>{
            'name': 'sample_api',
            'rootUri': '../',
            'packageUri': 'lib/',
            'languageVersion': '3.14',
          },
        ],
      }),
    );
    const baseLib = '''
/// Public constant.
const String apiTag = 'v1';

/// Public class.
class Counter {
  int value = 0;
  void inc() {
    value += 1;
  }
}

/// Public function.
int doubleValue(int x) => x * 2;
''';
    writeFile(dir.path, 'lib/sample_api.dart', baseLib);

    // --help exits 0.
    final helpRes = await Process.run(dartExe, <String>[bin, '--help']);
    checkEq(helpRes.exitCode, 0, 'api_summary --help exit 0');
    check(
      helpRes.stdout.toString().contains('Usage: api_summary'),
      'api_summary --help prints usage',
    );

    // --write and --check.
    final writeRes = await Process.run(dartExe, <String>[
      bin,
      '-p',
      dir.path,
      '--write',
    ]);
    checkEq(writeRes.exitCode, 0, 'api_summary --write exit 0');
    check(
      File(p.join(dir.path, 'api.txt')).existsSync(),
      'api_summary --write created api.txt',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '-p',
        dir.path,
        '--check',
      ])).exitCode,
      0,
      'api_summary --check exit 0',
    );

    // Drift detection -> exit 1.
    writeFile(
      dir.path,
      'lib/sample_api.dart',
      '$baseLib\nvoid addedMethod() {}\n',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '-p',
        dir.path,
        '--check',
      ])).exitCode,
      1,
      'api_summary --check drift exit 1',
    );

    // Restore for format outputs.
    writeFile(dir.path, 'lib/sample_api.dart', baseLib);
    final jsonPath = p.join(dir.path, 'out/api.json');
    final yamlPath = p.join(dir.path, 'out/api.yaml');
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '-p',
        dir.path,
        '--format',
        'json',
        '--output',
        jsonPath,
      ])).exitCode,
      0,
      'api_summary --format json exit 0',
    );
    check(
      jsonDecode(File(jsonPath).readAsStringSync()) is Map,
      'api_summary json output is valid JSON object',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '-p',
        dir.path,
        '--format',
        'yaml',
        '--output',
        yamlPath,
      ])).exitCode,
      0,
      'api_summary --format yaml exit 0',
    );
    check(
      loadYaml(File(yamlPath).readAsStringSync()) is Map,
      'api_summary yaml output is valid YAML map',
    );

    // --omit-constant-values & --omit-dependency-constraints.
    final omitRes = await Process.run(dartExe, <String>[
      bin,
      '-p',
      dir.path,
      '--omit-constant-values',
      '--omit-dependency-constraints',
    ]);
    checkEq(omitRes.exitCode, 0, 'api_summary omit flags exit 0');
    check(
      !omitRes.stdout.toString().contains("'v1'"),
      '--omit-constant-values omitted constant value',
    );

    // Usage errors -> exit 64.
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '--write',
        '--check',
      ])).exitCode,
      64,
      'api_summary --write --check exit 64',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        'unexpected_positional',
      ])).exitCode,
      64,
      'api_summary positional arg exit 64',
    );
    checkEq(
      (await Process.run(dartExe, <String>[
        bin,
        '--allow-non-public-types',
      ])).exitCode,
      64,
      'api_summary --allow-non-public-types without --check exit 64',
    );
  });

  harness.pass('REQ-18', 'Vendored api_summary CLI Subprocess');
}
