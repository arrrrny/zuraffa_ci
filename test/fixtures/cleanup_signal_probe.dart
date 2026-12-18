// Child-process probe for `cleanup_test.dart`: drives the signal handlers in
// their own process (a SIGINT delivered inside `dart test` also reaches the
// runner, which tears the test down) and reports what it observed.
//
// `observe` (default): installs the handlers twice, delivers one SIGINT, then
// reinstalls and delivers a second one. The abort disposes the handlers it ran,
// so the reinstall takes effect and the second signal reaches the new callback
// (`first=1 second=1`); without that dispose the reinstall is a no-op and the
// original callback counts the second signal (`first=2 second=0`).
//
// `exit <sigint|sigterm>`: installs the handlers with no abort override and
// delivers the signal, so the process must exit `128 + signal`.
import 'dart:async';
import 'dart:io';

import 'package:zuraffa_ci/src/cleanup.dart';

Future<void> main(List<String> arguments) async {
  final mode = arguments.isEmpty ? 'observe' : arguments.first;
  final registry = CleanupRegistry();
  if (mode == 'exit') {
    final sigterm = arguments.length > 1 && arguments[1] == 'sigterm';
    registry.installSignalHandlers();
    Process.killPid(
      pid,
      sigterm ? ProcessSignal.sigterm : ProcessSignal.sigint,
    );
    await Future<void>.delayed(const Duration(seconds: 5));
    stdout.writeln('still alive: the handler did not exit');
    exit(7);
  }

  var first = 0;
  var second = 0;
  final codes = <int>[];
  registry.installSignalHandlers(
    onAbort: (code) {
      first++;
      codes.add(code);
    },
  );
  registry.installSignalHandlers(onAbort: (_) => second += 100);

  Process.killPid(pid, ProcessSignal.sigint);
  for (var attempt = 0; attempt < 100 && first == 0; attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  // The abort disposes the handlers without awaiting; give it its turn before
  // observing whether the reinstall below takes effect.
  await Future<void>.delayed(const Duration(milliseconds: 300));

  registry.installSignalHandlers(onAbort: (_) => second++);
  Process.killPid(pid, ProcessSignal.sigint);
  for (var attempt = 0; attempt < 100 && second == 0; attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  stdout.writeln('first=$first second=$second codes=${codes.join(',')}');
  await registry.disposeSignalHandlers();
  exit(0);
}
