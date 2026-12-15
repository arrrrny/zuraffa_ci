import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The `zci` name, for `dart run zuraffa_ci:zci <command>`.
///
/// `pubspec.yaml` also maps the globally-activated `zci` command to
/// `bin/local_ci.dart`; both entrypoints call the same dispatcher, so the
/// subcommands cannot drift between the two ways of reaching them.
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
