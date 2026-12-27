import 'dart:io';

import 'src/harness.dart';
import 'src/req_01_06.dart';
import 'src/req_07_12.dart';
import 'src/req_13_18.dart';

Future<void> main() async {
  final harness = ExampleHarness();
  final repoRoot = resolveRepoRoot();
  stdout.writeln('zuraffa_ci example verification (root: $repoRoot)');
  stdout.writeln('');

  final clis = await CompiledClis.compile(repoRoot);
  try {
    await runReq01To06(harness, repoRoot);
    await runReq07To12(harness, clis);
    await runReq13To18(harness, repoRoot, clis);
  } finally {
    clis.dispose();
  }

  if (!harness.printSummary()) {
    exitCode = 1;
  }
}
