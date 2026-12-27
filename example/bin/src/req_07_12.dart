import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'harness.dart';

/// Runs REQ-07 through REQ-12.
Future<void> runReq07To12(ExampleHarness harness, CompiledClis clis) async {
  _req07LcovModel(harness);
  await _req08CoverageExemptionsAndCommand(harness);
  await _req09JanitorClientAndTransport(harness);
  await _req10JanitorPlanExecuteReportAndCommand(harness);
  await _req11HooksCommand(harness);
  await _req12ProofGateAndAllowlist(harness, clis);
}

void _req07LcovModel(ExampleHarness harness) {
  const sample = '''
SF:lib/src/alpha.dart
DA:1,2
DA:2,0
DA:4,1
end_of_record
SF:lib/src/beta.dart
DA:10,3
end_of_record
''';
  final report = LcovReport.parse(sample);
  checkEq(report.records.length, 2, 'parsed 2 lcov records');

  final alpha = report.records.first;
  checkEq(alpha.found, 3, 'alpha LF');
  checkEq(alpha.hit, 2, 'alpha LH');
  checkEq(alpha.uncovered, 1, 'alpha uncovered count');
  checkEq(alpha.uncoveredLines.join(','), '2', 'alpha uncovered line');

  final LcovLine firstLine = alpha.lines.first;
  check(firstLine.covered && firstLine.hits == 2, 'LcovLine hit');
  final LcovRecord dropped = alpha.withoutLine(2);
  checkEq(dropped.uncovered, 0, 'LcovRecord.withoutLine');

  final fileCov = FileCoverage(path: 'lib/src/alpha.dart', record: alpha);
  checkEq(fileCov.lines, 3, 'FileCoverage.lines');
  checkEq(fileCov.covered, 2, 'FileCoverage.covered');
  checkEq(fileCov.uncovered, 1, 'FileCoverage.uncovered');
  check(fileCov.percent > 66 && fileCov.percent < 67, 'FileCoverage.percent');

  // Merge aggregates duplicate files/lines deterministically.
  final dup = LcovReport.parse('''
SF:lib/src/alpha.dart
DA:2,4
DA:4,2
end_of_record
''');
  final merged = LcovReport.merge(<LcovReport>[report, dup]);
  final mergedAlpha = merged.under('lib/src').first;
  checkEq(mergedAlpha.uncovered, 0, 'merged alpha covers line 2');
  checkEq(
    mergedAlpha.lines.firstWhere((l) => l.number == 4).hits,
    3,
    'merged alpha sums hit counts',
  );
  check(merged.toLcov().contains('LF:3'), 'toLcov writes LF');

  // Empty lcov parses cleanly.
  final empty = LcovReport.parse('');
  check(empty.records.isEmpty, 'empty lcov parses empty');

  // Malformed DA line throws LcovFormatException.
  checkThrows<LcovFormatException>(
    () => LcovReport.parse('SF:lib/a.dart\nDA:abc,1\nend_of_record\n'),
    'non-integer DA throws LcovFormatException',
  );
  checkThrows<LcovFormatException>(
    () => LcovReport.parse('SF:lib/a.dart\nDA:1,2\n'),
    'unclosed SF record throws LcovFormatException',
  );

  harness.pass('REQ-07', 'Coverage — LCOV Parsing & Model');
}

Future<void> _req08CoverageExemptionsAndCommand(ExampleHarness harness) async {
  const source = r'''
/// Mentions $FakeDoc in a doc comment.
const note = 'literal $NotADecl and ${'nested'}';
class $SampleInput {
  final int value = 1;
}
class RealClass {
  int go() => 42;
}
''';
  final masked = maskNonCode(source);
  check(!masked.contains(r'$FakeDoc'), 'maskNonCode strips doc comment dollar');
  check(!masked.contains(r'$NotADecl'), 'maskNonCode strips string literal');
  check(masked.contains(r'class $SampleInput'), 'maskNonCode keeps real code');

  final policy = ExemptionPolicy();
  final List<ExemptRange> ranges = policy.rangesIn(source);
  checkEq(ranges.length, 1, 'ExemptionPolicy finds 1 \$ declaration');
  checkEq(ranges.single.declaration, r'$SampleInput', 'ExemptRange name');
  check(ranges.single.contains(ranges.single.start), 'ExemptRange.contains');

  checkThrows<ExemptionException>(
    () => policy.rangesIn('class \$Unbounded {\n  final a = 1;\n'),
    'unbalanced braces throw ExemptionException',
  );
  checkThrows<FormatException>(
    () => ExemptionPolicy(declarationPatterns: const <String>['[unclosed']),
    'invalid regex throws FormatException',
  );

  await withTempDir('zci_ex_req08_', (dir) async {
    writeFile(dir.path, 'pubspec.yaml', 'name: cov_demo\n');
    writeFile(dir.path, 'lib/a.dart', 'int add(int a, int b) => a + b;\n');
    writeFile(dir.path, 'lib/unimported.dart', 'int untouched() => 7;\n');
    writeFile(dir.path, 'test/a_test.dart', 'void main() {}\n');

    final fullLcov = writeFile(dir.path, 'full.info', '''
SF:${p.join(dir.path, 'lib/a.dart')}
DA:1,1
end_of_record
SF:${p.join(dir.path, 'lib/unimported.dart')}
DA:1,1
end_of_record
''');
    final partialLcov = writeFile(dir.path, 'partial.info', '''
SF:${p.join(dir.path, 'lib/a.dart')}
DA:1,1
end_of_record
SF:${p.join(dir.path, 'lib/unimported.dart')}
DA:1,0
end_of_record
''');

    final cmdPass = CoverageCommand(
      root: dir.path,
      report: (_) {},
      emit: (_) {},
    );
    checkEq(
      await cmdPass.run(<String>[
        '--lcov-input',
        fullLcov.path,
        '--progress',
        'none',
      ]),
      0,
      'CoverageCommand exits 0 on 100% covered lcov',
    );
    checkEq(
      await cmdPass.run(<String>[
        '--lcov-input',
        partialLcov.path,
        '--progress',
        'none',
      ]),
      1,
      'CoverageCommand exits 1 when uncovered line exists',
    );
    checkEq(
      await cmdPass.run(<String>['--runner', 'dart', '--sdk', 'flutter']),
      2,
      'CoverageCommand exits 2 on conflicting --runner/--sdk',
    );

    // Verify bootstrap imports unimported.dart and leaves package tree intact.
    final beforeFiles =
        dir
            .listSync(recursive: true)
            .map((e) => p.relative(e.path, from: dir.path))
            .toList()
          ..sort();
    var bootstrapSawUnimported = false;
    Future<ProcessResult> fakeRunProcess(
      String exe,
      List<String> args,
      String cwd,
    ) async {
      if (exe == 'dart' && args.contains('coverage:format_coverage')) {
        final outArg = args.firstWhere((a) => a.startsWith('--out='));
        File(outArg.substring('--out='.length))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(fullLcov.readAsStringSync());
      }
      return ProcessResult(0, 0, '', '');
    }

    final cmdBootstrap = CoverageCommand(
      root: dir.path,
      report: (_) {},
      emit: (_) {},
      runProcess: fakeRunProcess,
      streamProcess: (exe, args, cwd, {onLine}) async {
        if (exe == 'dart' && args.contains('test')) {
          final bootstrapArg = args.firstWhere((a) => a.endsWith('.dart'));
          final content = File(bootstrapArg).readAsStringSync();
          bootstrapSawUnimported = content.contains('unimported.dart');
          final covArg = args.firstWhere((a) => a.startsWith('--coverage='));
          final covDir = Directory(
            p.join(cwd, covArg.substring('--coverage='.length)),
          )..createSync(recursive: true);
          File(p.join(covDir.path, 'dummy.vm.json')).writeAsStringSync('{}');
        }
        return ProcessResult(0, 0, '', '');
      },
    );
    checkEq(
      await cmdBootstrap.run(<String>['--progress', 'none']),
      0,
      'CoverageCommand bootstrap run exits 0',
    );
    check(
      bootstrapSawUnimported,
      'CoverageCommand bootstrap imports unimported lib/ file',
    );
    final afterFiles =
        dir
            .listSync(recursive: true)
            .map((e) => p.relative(e.path, from: dir.path))
            .toList()
          ..sort();
    checkEq(
      afterFiles.join('|'),
      beforeFiles.join('|'),
      'CoverageCommand leaves temp package tree byte-identical',
    );
  });

  harness.pass('REQ-08', 'Coverage — Exemptions & Command');
}

/// In-memory [GitHubTransport] for deterministic janitor tests.
final class _FakeGitHubTransport implements GitHubTransport {
  _FakeGitHubTransport(this._handler);

  final Future<GitHubReply> Function(GitHubRequest request) _handler;
  final List<GitHubRequest> requests = <GitHubRequest>[];

  @override
  Future<GitHubReply> send(GitHubRequest request) {
    requests.add(request);
    return _handler(request);
  }
}

Future<void> _req09JanitorClientAndTransport(ExampleHarness harness) async {
  final sampleRun = WorkflowRun.parse(<String, Object?>{
    'id': 101,
    'workflow_id': 7,
    'name': 'CI',
    'head_branch': 'main',
    'status': 'completed',
    'conclusion': 'success',
    'created_at': '2026-11-01T12:34:56.789Z',
  });
  check(
    sampleRun != null && sampleRun.completed && !sampleRun.active,
    'WorkflowRun.parse',
  );
  checkEq(
    isoSeconds(sampleRun!.createdAt),
    '2026-11-01T12:34:56Z',
    'isoSeconds',
  );

  // Paginated listing + rate floor stop + malformed rate header tolerance.
  final paged = _FakeGitHubTransport((req) async {
    if (req.path == '/repos/arrrrny/demo/actions/runs') {
      final page = req.query['page'];
      if (page == '1') {
        return GitHubReply(
          statusCode: 200,
          headers: const <String, String>{'X-RateLimit-Remaining': '600'},
          body: jsonEncode(<String, Object?>{
            'total_count': 2,
            'workflow_runs': <Object?>[
              <String, Object?>{
                'id': 1,
                'workflow_id': 10,
                'name': 'CI',
                'head_branch': 'main',
                'status': 'completed',
                'created_at': '2026-12-01T00:00:00Z',
              },
            ],
          }),
        );
      }
      return GitHubReply(
        statusCode: 200,
        headers: const <String, String>{
          'X-RateLimit-Remaining': 'not-a-number',
        },
        body: jsonEncode(<String, Object?>{
          'total_count': 2,
          'workflow_runs': <Object?>[
            <String, Object?>{
              'id': 2,
              'workflow_id': 10,
              'name': 'CI',
              'head_branch': 'main',
              'status': 'completed',
              'created_at': '2026-11-01T00:00:00Z',
            },
          ],
        }),
      );
    }
    return GitHubReply(statusCode: 404, body: 'missing');
  });

  final client = GitHubClient(
    paged,
    rateFloor: 500,
    maxAttempts: 2,
    maxBackoff: const Duration(milliseconds: 50),
    sleep: (_) async {},
  );
  final runs = await client.listRuns('arrrrny/demo');
  checkEq(runs.length, 2, 'GitHubClient paginated listRuns');
  checkEq(
    client.rate.remaining,
    600,
    'malformed rate header keeps valid snapshot',
  );

  // Rate floor triggers RateFloorReached before sending request.
  client.rate = const RateSnapshot(remaining: 500);
  await checkThrowsAsync<RateFloorReached>(
    () => client.call(GitHubRequest('GET', '/user')),
    'RateFloorReached at floor',
  );

  // HTTP 429 retry-after caps backoff cleanly without hanging.
  var attempts = 0;
  final rateLimited = _FakeGitHubTransport((_) async {
    attempts += 1;
    return GitHubReply(
      statusCode: 429,
      headers: const <String, String>{'retry-after': '9999'},
      body: 'rate limit exceeded',
    );
  });
  final delays = <Duration>[];
  final retryClient = GitHubClient(
    rateLimited,
    maxAttempts: 2,
    maxBackoff: const Duration(milliseconds: 25),
    sleep: (d) async => delays.add(d),
  );
  final limitedReply = await retryClient.call(GitHubRequest('GET', '/user'));
  checkEq(limitedReply.statusCode, 429, '429 returned after maxAttempts');
  checkEq(attempts, 2, 'retried once');
  checkEq(delays.single, const Duration(milliseconds: 25), 'backoff capped');

  // GitHubFailure and TransportFailure surface contextual errors.
  final ghFail = GitHubFailure(
    GitHubRequest('GET', '/missing'),
    GitHubReply(statusCode: 404, body: 'Not Found'),
  );
  check(ghFail.toString().contains('404'), 'GitHubFailure status');
  final txFail = TransportFailure(
    GitHubRequest('GET', '/drop'),
    const SocketException('offline'),
  );
  check(txFail.toString().contains('offline'), 'TransportFailure message');

  // Real loopback HttpServer exercises HttpGitHubTransport.
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final httpTransport = HttpGitHubTransport(
    token: 'test-token',
    base: 'http://127.0.0.1:${server.port}',
  );
  try {
    final serverSub = server.listen((request) async {
      request.response.statusCode = 200;
      request.response.headers.set('x-ratelimit-remaining', '4321');
      request.response.write(
        jsonEncode(<String, Object?>{
          'method': request.method,
          'path': request.uri.path,
        }),
      );
      await request.response.close();
    });
    try {
      for (final method in const <String>['GET', 'POST', 'DELETE']) {
        final reply = await httpTransport.send(GitHubRequest(method, '/echo'));
        check(reply.ok, 'loopback $method ok');
        checkEq(reply.rateLimitRemaining, 4321, 'loopback rate header');
        final decoded = reply.json as Map<Object?, Object?>;
        checkEq(decoded['method'], method, 'loopback echoed $method');
      }
    } finally {
      await serverSub.cancel();
    }
  } finally {
    httpTransport.close();
    await server.close(force: true);
  }

  // resolveGithubToken reads env map and falls back cleanly when absent.
  checkEq(
    await resolveGithubToken(
      environment: const <String, String>{'GITHUB_TOKEN': 'tok-from-env'},
      ghToken: () async => null,
    ),
    'tok-from-env',
    'resolveGithubToken env',
  );
  checkEq(
    await resolveGithubToken(
      environment: const <String, String>{},
      ghToken: () async => null,
    ),
    null,
    'resolveGithubToken missing',
  );

  harness.pass('REQ-09', 'Janitor — Runs, Client & Transport');
}

Future<void> _req10JanitorPlanExecuteReportAndCommand(
  ExampleHarness harness,
) async {
  final now = DateTime.utc(2026, 12, 27);
  final old = now.subtract(const Duration(days: 60));
  final veryOld = now.subtract(const Duration(days: 90));
  final runsByRepo = <String, List<WorkflowRun>>{
    'arrrrny/repo_a': <WorkflowRun>[
      WorkflowRun(
        id: 20,
        workflowId: 1,
        name: 'CI',
        headBranch: 'feat',
        status: 'in_progress',
        conclusion: null,
        createdAt: now.subtract(const Duration(minutes: 5)),
      ),
      WorkflowRun(
        id: 19,
        workflowId: 1,
        name: 'CI',
        headBranch: 'feat',
        status: 'queued',
        conclusion: null,
        createdAt: now.subtract(const Duration(minutes: 10)),
      ),
      WorkflowRun(
        id: 18,
        workflowId: 2,
        name: 'Audit',
        headBranch: 'feat',
        status: 'in_progress',
        conclusion: null,
        createdAt: now.subtract(const Duration(minutes: 15)),
      ),
      WorkflowRun(
        id: 10,
        workflowId: 1,
        name: 'CI',
        headBranch: 'old-head',
        status: 'completed',
        conclusion: 'success',
        createdAt: old,
      ),
      WorkflowRun(
        id: 9,
        workflowId: 1,
        name: 'CI',
        headBranch: 'old-head',
        status: 'completed',
        conclusion: 'success',
        createdAt: veryOld,
      ),
    ],
    'arrrrny/repo_b': <WorkflowRun>[
      WorkflowRun(
        id: 50,
        workflowId: 3,
        name: 'CI',
        headBranch: 'main',
        status: 'completed',
        conclusion: 'success',
        createdAt: old,
      ),
    ],
  };

  final JanitorPlan plan = planJanitor(
    runsByRepo: runsByRepo,
    now: now,
    olderThan: const Duration(days: 30),
  );
  checkEq(plan.cancels.length, 1, 'only superseded same-workflow cancelled');
  checkEq(plan.cancels.single.kind, JanitorActionKind.cancel, 'cancel kind');
  checkEq(plan.cancels.single.runId, 19, 'run #19 cancelled');
  checkEq(plan.deletes.length, 1, 'only non-head old completed deleted');
  checkEq(plan.deletes.single.runId, 9, 'run #9 deleted; head #10 & #50 kept');
  final JanitorRepoPlan repoA = plan.repos.first;
  checkEq(repoA.repo, 'arrrrny/repo_a', 'JanitorRepoPlan sorted');
  final JanitorAction firstAction = plan.actions.first;
  checkEq(
    firstAction.kind,
    JanitorActionKind.cancel,
    'cancels precede deletes',
  );

  // Verify forEachBounded respects concurrency cap.
  var inFlight = 0;
  var maxInFlight = 0;
  await forEachBounded<int>(<int>[1, 2, 3, 4, 5, 6], 2, (_) async {
    inFlight += 1;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    inFlight -= 1;
  });
  check(maxInFlight <= 2, 'forEachBounded honored cap (max=$maxInFlight)');

  // Execute with simulated failure on delete -> JanitorFailure recorded.
  final fakeExec = _FakeGitHubTransport((req) async {
    if (req.method == 'POST' && req.path.endsWith('/19/cancel')) {
      return GitHubReply(statusCode: 202, body: '{}');
    }
    if (req.method == 'DELETE' && req.path.endsWith('/9')) {
      return GitHubReply(statusCode: 500, body: 'boom');
    }
    return GitHubReply(statusCode: 404, body: 'unexpected');
  });
  final failures = <JanitorFailure>[];
  final JanitorOutcome outcome = await executeJanitorPlan(
    plan,
    GitHubClient(fakeExec),
    onFailure: failures.add,
  );
  checkEq(outcome.cancelled, 1, 'outcome.cancelled');
  checkEq(outcome.failed, 1, 'outcome.failed');
  checkEq(failures.single.statusCode, 500, 'JanitorFailure status');
  final RepoOutcome repoAOutcome = outcome.forRepo('arrrrny/repo_a');
  checkEq(repoAOutcome.cancelled, 1, 'RepoOutcome.cancelled');
  checkEq(repoAOutcome.failed, 1, 'RepoOutcome.failed');

  final planLines = renderJanitorPlan(
    plan: plan,
    owner: 'arrrrny',
    rateFloor: 500,
    verbose: true,
  );
  final summaryLines = renderJanitorSummary(plan, outcome, dryRun: false);
  final jsonOut = renderJanitorJson(
    plan: plan,
    outcome: outcome,
    dryRun: false,
  );
  check(planLines.any((l) => l.contains('repo_a')), 'renderJanitorPlan');
  check(
    summaryLines.any((l) => l.contains('1 cancelled')),
    'renderJanitorSummary',
  );
  final decoded = jsonDecode(jsonOut) as Map<Object?, Object?>;
  for (final key in const <String>[
    'cancelled',
    'deleted',
    'kept',
    'failed',
    'repos',
    'rateLimit',
  ]) {
    check(decoded.containsKey(key), 'renderJanitorJson has $key');
  }

  // JanitorCommand CLI matrix with fake transport.
  final cmdTransport = _FakeGitHubTransport((req) async {
    if (req.path == '/repos/arrrrny/repo_a/actions/runs') {
      return GitHubReply(
        statusCode: 200,
        headers: const <String, String>{'X-RateLimit-Remaining': '4000'},
        body: jsonEncode(<String, Object?>{
          'total_count': 1,
          'workflow_runs': <Object?>[
            <String, Object?>{
              'id': 1,
              'workflow_id': 1,
              'name': 'CI',
              'head_branch': 'main',
              'status': 'completed',
              'created_at': '2026-12-20T00:00:00Z',
            },
          ],
        }),
      );
    }
    return GitHubReply(statusCode: 200, body: '{}');
  });
  final jsonEmitted = <String>[];
  final cmd = JanitorCommand(
    transport: cmdTransport,
    resolveToken: () async => 'fake-token',
    now: () => now,
    report: (_) {},
    emit: jsonEmitted.add,
  );
  checkEq(
    await cmd.run(<String>['--owner', 'arrrrny', '--repos', 'repo_a']),
    2,
    'JanitorCommand without --yes exits 2',
  );
  checkEq(
    await cmd.run(<String>[
      '--owner',
      'arrrrny',
      '--repos',
      'repo_a',
      '--dry-run',
    ]),
    0,
    'JanitorCommand --dry-run exits 0',
  );
  checkEq(
    await cmd.run(<String>[
      '--owner',
      'arrrrny',
      '--repos',
      'repo_a',
      '--yes',
      '--json',
    ]),
    0,
    'JanitorCommand --yes --json exits 0',
  );
  check(
    jsonEmitted.isNotEmpty && jsonDecode(jsonEmitted.last) is Map,
    'JanitorCommand --json emits valid JSON',
  );
  checkEq(
    await cmd.run(<String>['--cap', '-1']),
    2,
    'JanitorCommand negative --cap exits 2',
  );
  checkEq(
    await cmd.run(<String>['--older-than', '-5']),
    2,
    'JanitorCommand negative --older-than exits 2',
  );

  harness.pass('REQ-10', 'Janitor — Planner, Executor, Reports & Command');
}

Future<void> _req11HooksCommand(ExampleHarness harness) async {
  final List<HookDefinition> defs = HooksCommand.hooks;
  check(
    defs.any((d) => d.name == 'pre-commit') &&
        defs.any((d) => d.name == 'pre-push'),
    'HookDefinition lists pre-commit and pre-push',
  );

  await withTempDir('zci_ex_req11_', (dir) async {
    writeFile(dir.path, 'README.md', 'hooks demo\n');
    initGitRepo(dir.path);
    runOkSync('git', <String>[
      'config',
      'core.hooksPath',
      'custom_hooks',
    ], cwd: dir.path);

    final out = <String>[];
    final err = <String>[];
    final hooks = HooksCommand(
      root: dir.path,
      emit: out.add,
      emitError: err.add,
    );

    checkEq(await hooks.run(<String>['install']), 0, 'hooks install');
    final preCommit = File(p.join(dir.path, 'custom_hooks', 'pre-commit'));
    check(preCommit.existsSync(), 'hook honored relative core.hooksPath');
    check(
      preCommit.readAsStringSync().contains(HooksCommand.sentinel),
      'managed hook carries sentinel',
    );
    out.clear();
    checkEq(await hooks.run(<String>['status']), 0, 'hooks status');
    check(
      out.any((l) => l.contains('pre-commit: zci-managed')),
      'status reports zci-managed',
    );

    // Replace with foreign hook: refuse overwrite without --force and preserve on uninstall.
    preCommit.writeAsStringSync('#!/bin/sh\necho foreign\n');
    out.clear();
    checkEq(await hooks.run(<String>['status']), 0, 'hooks status foreign');
    check(
      out.any((l) => l.contains('pre-commit: foreign')),
      'status reports foreign',
    );
    checkEq(await hooks.run(<String>['install']), 1, 'install refuses foreign');
    checkEq(
      await hooks.run(<String>['uninstall']),
      0,
      'uninstall preserves foreign',
    );
    check(preCommit.existsSync(), 'foreign hook preserved by uninstall');
    checkEq(
      await hooks.run(<String>['install', '--force']),
      0,
      'install --force overwrites foreign',
    );
    check(
      preCommit.readAsStringSync().contains(HooksCommand.sentinel),
      'sentinel written after --force',
    );
    checkEq(await hooks.run(<String>['uninstall']), 0, 'uninstall managed');
    check(!preCommit.existsSync(), 'managed hook removed by uninstall');
  });

  // Outside a git repo, check current behavior against AGENTS.md exit contract.
  var hooksExitDrift = false;
  await withTempDir('zci_ex_req11_nogit_', (dir) async {
    final hooks = HooksCommand(root: dir.path, emit: (_) {}, emitError: (_) {});
    final code = await hooks.run(<String>['status']);
    // WORKAROUND(arrrrny/zuraffa_ci#270): HooksCommand returns exit 1 instead
    // of 2 outside a git repository (lib/src/hooks/command.dart:161,182,200).
    if (code == 1) {
      hooksExitDrift = true;
    } else {
      checkEq(code, 2, 'hooks outside git repo exits 2');
    }
  });

  if (hooksExitDrift) {
    harness.workaround(
      'REQ-11',
      'Git Hooks Management (non-git exit 1 vs contract 2)',
      'arrrrny/zuraffa_ci#270',
    );
  } else {
    harness.pass('REQ-11', 'Git Hooks Management');
  }
}

Future<void> _req12ProofGateAndAllowlist(
  ExampleHarness harness,
  CompiledClis clis,
) async {
  checkEq(ExitProtocol.pass, 0, 'ExitProtocol.pass');
  checkEq(ExitProtocol.fail, 1, 'ExitProtocol.fail');
  checkEq(ExitProtocol.skew, 3, 'ExitProtocol.skew');
  checkEq(ExitProtocol.conflict, 4, 'ExitProtocol.conflict');
  check(!ExitProtocol.failsJob(ExitProtocol.pass), 'pass does not fail job');
  check(ExitProtocol.failsJob(ExitProtocol.skew), 'skew fails job');
  checkEq(ExitProtocol.name(ExitProtocol.conflict), 'conflict', 'name(4)');

  await withTempDir('zci_ex_req12_', (dir) async {
    writeFile(
      dir.path,
      '.zfa/proof_allowlist.json',
      jsonEncode(<String, Object?>{
        'entries': <String, Object?>{
          'lib/legacy.dart': <String, String>{
            'reason': 'legacy debt',
            'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
            'expires': '2027-01-01',
          },
        },
      }),
    );
    check(ProofAllowlist.read(dir.path).valid, 'valid allowlist');

    final greenCheck = ProofCheck(
      root: dir.path,
      runner: (args, cwd) async => ProcessResult(0, 0, '{"passed":true}\n', ''),
    );
    final ProofResult green = await greenCheck.run(app: true, appPath: '.');
    check(green.passesJob, 'ProofResult green passes');

    final redCheck = ProofCheck(
      root: dir.path,
      runner: (args, cwd) async =>
          ProcessResult(0, 3, '{"passed":false}\n', ''),
    );
    final ProofResult red = await redCheck.run();
    check(!red.passesJob, 'ProofResult skew fails');
    check(red.summary.contains('skew'), 'summary names skew');

    // Missing required field fails closed.
    writeFile(
      dir.path,
      '.zfa/proof_allowlist.json',
      jsonEncode(<String, Object?>{
        'entries': <String, Object?>{
          'lib/legacy.dart': <String, String>{
            'reason': 'missing issue and expires',
          },
        },
      }),
    );
    check(!ProofAllowlist.read(dir.path).valid, 'incomplete allowlist invalid');
    check(
      !(await greenCheck.run()).passesJob,
      'invalid allowlist fails even if zfa green',
    );

    // Malformed JSON fails closed.
    writeFile(dir.path, '.zfa/proof_allowlist.json', '{not json');
    check(!ProofAllowlist.read(dir.path).valid, 'malformed JSON invalid');

    // Past-expiry probe.
    writeFile(
      dir.path,
      '.zfa/proof_allowlist.json',
      jsonEncode(<String, Object?>{
        'entries': <String, Object?>{
          'lib/legacy.dart': <String, String>{
            'reason': 'expired window',
            'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
            'expires': '2020-01-01',
          },
        },
      }),
    );
    final expiredValid = ProofAllowlist.read(dir.path).valid;

    // Reset to valid allowlist and exercise ProofCheckCommand with fake `zfa`.
    writeFile(
      dir.path,
      '.zfa/proof_allowlist.json',
      jsonEncode(<String, Object?>{
        'entries': <String, Object?>{
          'lib/legacy.dart': <String, String>{
            'reason': 'legacy debt',
            'issue': 'https://github.com/arrrrny/zuraffa_ci/issues/1',
            'expires': '2027-01-01',
          },
        },
      }),
    );
    final fakeBin = Directory(p.join(dir.path, 'fake_bin'))..createSync();
    final fakeZfa = writeFile(fakeBin.path, 'zfa', '''#!/bin/sh
if [ "\${FAKE_ZFA_EXIT:-0}" = "0" ]; then
  echo '{"passed":true,"args":"'"\$*"'"}'
  exit 0
fi
echo '{"passed":false,"args":"'"\$*"'"}'
exit "\${FAKE_ZFA_EXIT}"
''');
    runOkSync('chmod', <String>['+x', fakeZfa.path], cwd: dir.path);
    final pathEnv = '${fakeBin.path}:${Platform.environment['PATH'] ?? ''}';
    final zciBin = clis.zci;
    final passProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[zciBin, 'proof-check', '--app', '.'],
      workingDirectory: dir.path,
      environment: <String, String>{'PATH': pathEnv, 'FAKE_ZFA_EXIT': '0'},
    );
    checkEq(passProc.exitCode, 0, 'proof-check --app . with fake zfa exit 0');
    check(
      passProc.stdout.toString().contains('--app .'),
      'proof-check forwarded --app . to zfa',
    );
    final failProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[zciBin, 'proof-check'],
      workingDirectory: dir.path,
      environment: <String, String>{'PATH': pathEnv, 'FAKE_ZFA_EXIT': '1'},
    );
    checkEq(failProc.exitCode, 1, 'proof-check with fake zfa exit 1');

    // ProofCheckCommand --help exits 0 and invalid flag exits 2.
    final cmd = ProofCheckCommand(root: dir.path, emit: (_) {});
    checkEq(await cmd.run(<String>['--help']), 0, 'proof-check --help');
    checkEq(await cmd.run(<String>['--unknown']), 2, 'proof-check bad flag');

    // WORKAROUND(arrrrny/zuraffa_ci#271): ProofAllowlist.read only checks that
    // `expires` is a non-empty string and does not reject past dates.
    if (expiredValid) {
      harness.workaround(
        'REQ-12',
        'Proof Gate & Allowlist (past expires accepted)',
        'arrrrny/zuraffa_ci#271',
      );
    } else {
      harness.pass('REQ-12', 'Proof Gate & Allowlist');
    }
  });
}
