import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await runLocalCi(arguments);
}
