import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The `zci` name, for `dart run zuraffa_ci:zci <command>`.
///
/// `pubspec.yaml` also maps the globally-activated `zci` command to
/// `bin/local_ci.dart`; both entrypoints call the same dispatcher, so the
/// subcommands cannot drift between the two ways of reaching them.
Future<void> main(List<String> arguments) async {
  exitCode = await runLocalCi(arguments);
}
