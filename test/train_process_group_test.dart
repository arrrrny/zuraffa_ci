import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/train_runner.dart';

/// True while [pid] still exists (a zombie still exists for `kill -0`).
bool _alive(int pid) =>
    Process.runSync('kill', <String>['-0', '$pid']).exitCode == 0;

/// True once [predicate] holds, polling every [interval] up to [timeout].
Future<bool> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 20),
  Duration interval = const Duration(milliseconds: 100),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    if (predicate()) return true;
    await Future<void>.delayed(interval);
  }
  return predicate();
}

void main() {
  group('train step process group', () {
    test(
      'a train script deadline kills the whole group, grandchildren included',
      () async {
        if (Platform.isWindows) {
          // POSIX step scripts; the Windows path runs ungrouped and is covered
          // by the primitive's own test.
          return;
        }
        final dir = Directory.systemTemp.createTempSync('zci_train_pg_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final sleepPidFile = p.join(dir.path, 'sleep.pid');
        final scriptPath = p.join(dir.path, 'step.sh');
        File(scriptPath).writeAsStringSync(
          '#!/bin/bash\n'
          'sleep 60 &\n'
          'echo \$! > "\$1"\n'
          'wait\n',
        );
        Process.runSync('chmod', <String>['+x', scriptPath]);
        final log = File(p.join(dir.path, 'log'));

        // A 3s deadline on a script that backgrounds a `sleep` and waits: the
        // deadline must take the whole group (the script AND the sleep) down,
        // which is only possible if the step was spawned into its own group.
        final io = LocalTrainIo(scriptTimeout: const Duration(seconds: 3));
        final code = await io.runScript(dir.path, 'step.sh', <String>[
          sleepPidFile,
        ], log.path);

        expect(code, 124, reason: 'the deadline fires (exit 124)');
        final sleepPid = int.parse(
          File(sleepPidFile).readAsStringSync().trim(),
        );
        expect(
          await _waitFor(() => !_alive(sleepPid)),
          isTrue,
          reason:
              'the grandchild sleep must be killed with the group '
              '(still alive: ${_alive(sleepPid)})',
        );
      },
      tags: <String>['unix'],
    );

    test(
      'a train script that finishes in time exits with its own code',
      () async {
        if (Platform.isWindows) {
          return;
        }
        final dir = Directory.systemTemp.createTempSync('zci_train_pg_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final scriptPath = p.join(dir.path, 'quick.sh');
        File(scriptPath).writeAsStringSync('#!/bin/bash\nexit 0\n');
        Process.runSync('chmod', <String>['+x', scriptPath]);
        final log = File(p.join(dir.path, 'log'));

        final io = LocalTrainIo(scriptTimeout: const Duration(seconds: 30));
        final code = await io.runScript(
          dir.path,
          'quick.sh',
          <String>[],
          log.path,
        );
        expect(code, 0);
      },
    );
  });
}
