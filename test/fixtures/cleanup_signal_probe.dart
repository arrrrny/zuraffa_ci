// Child-process probe for `cleanup_test.dart`: installs the signal handlers
// twice and reports how many aborts one real SIGINT produced.
//
// It must run as its own process: a SIGINT delivered inside the `dart test`
// process also reaches the test runner, which tears the test down.
import 'dart:async';
import 'dart:io';

import 'package:zuraffa_ci/src/cleanup.dart';

Future<void> main() async {
  final registry = CleanupRegistry();
  var aborts = 0;
  registry.installSignalHandlers(onAbort: (_) => aborts++);
  registry.installSignalHandlers(onAbort: (_) => aborts++);

  Process.killPid(pid, ProcessSignal.sigint);
  for (var attempt = 0; attempt < 100 && aborts == 0; attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  stdout.writeln('aborts=$aborts');
  await registry.disposeSignalHandlers();
  exit(0);
}
