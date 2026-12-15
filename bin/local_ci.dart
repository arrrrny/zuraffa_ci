import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

Future<void> main(List<String> arguments) async {
  // A signal terminates the process without unwinding `finally` blocks:
  // the handler removes worktrees, temp trees and step process groups first.
  final cleanup = CleanupRegistry.instance;
  cleanup.installSignalHandlers();
  try {
    exitCode = await runLocalCi(arguments);
  } finally {
    // A live signal subscription keeps the event loop alive: without this the
    // CLI would never exit after a normal run.
    await cleanup.disposeSignalHandlers();
  }
}
