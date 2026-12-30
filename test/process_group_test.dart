import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// Pids currently in the process group [pgid], from `ps`.
///
/// Empty when the group is gone. A group member that exited but was not yet
/// reaped can linger as a zombie for a moment, so the callers poll.
List<int> _groupPids(int pgid) {
  final result = Process.runSync('ps', <String>['-o', 'pid=', '-g', '$pgid']);
  if (result.exitCode != 0) return const <int>[];
  return result.stdout
      .toString()
      .split(RegExp(r'\s+'))
      .where((line) => line.isNotEmpty)
      .map(int.tryParse)
      .whereType<int>()
      .toList();
}

/// True once [predicate] holds, polling every [interval] up to [timeout].
Future<bool> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 15),
  Duration interval = const Duration(milliseconds: 100),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    if (predicate()) return true;
    await Future<void>.delayed(interval);
  }
  return predicate();
}

/// True while [pid] still exists (a zombie still exists for `kill -0`).
bool _alive(int pid) =>
    Process.runSync('kill', <String>['-0', '$pid']).exitCode == 0;

void main() {
  group('spawnProcessGroup', () {
    test(
      'Unix: terminate() takes the whole group down, grandchildren included',
      () async {
        final handle = await spawnProcessGroup(
          'sh',
          <String>['-c', 'sleep 60 & wait'],
        );
        addTearDown(() async {
          final pgid = handle.pgid;
          if (pgid != null) {
            Process.runSync('kill', <String>['-KILL', '--', '-$pgid']);
          }
          await handle.process.exitCode;
        });

        expect(handle.pgid, isNotNull);
        // The group holds the shell and its `sleep` grandchild.
        expect(
          await _waitFor(() => _groupPids(handle.pgid!).length >= 2),
          isTrue,
          reason: 'the group should hold the shell and its sleep grandchild '
              '(was: ${_groupPids(handle.pgid!)})',
        );

        await handle.terminate();

        // The whole group, grandchildren included, is gone. Poll: a SIGKILLed
        // member can linger as a zombie until reaped.
        expect(
          await _waitFor(() => _groupPids(handle.pgid!).isEmpty),
          isTrue,
          reason: 'terminate() must leave no process in the group '
              '(still: ${_groupPids(handle.pgid!)})',
        );
      },
      tags: <String>['unix'],
    );

    test(
      'Unix: a negative control — killing the direct child only leaves the '
      'grandchild running, which is why the primitive signals the group',
      () async {
        final pidFile = '${Directory.systemTemp.path}/ng-${DateTime.now()
            .microsecondsSinceEpoch}';
        addTearDown(() {
          try {
            File(pidFile).deleteSync();
          } on FileSystemException {
            // Already gone.
          }
        });
        final process = await Process.start(
          'sh',
          <String>['-c', 'sleep 60 & echo \$! > "\$1"; wait', 'sh', pidFile],
        );
        addTearDown(() => process.kill(ProcessSignal.sigkill));

        // Wait for the grandchild to record itself, then kill ONLY the direct
        // child (sh). The sleep shares sh's process group but is not the
        // direct child, so a direct-kill must leave it running.
        final grandchildPid = await Future<int?>.delayed(
          const Duration(seconds: 10),
        ).then((_) {
          for (var attempt = 0; attempt < 50; attempt++) {
            final file = File(pidFile);
            if (file.existsSync()) {
              final pid = int.tryParse(file.readAsStringSync().trim());
              if (pid != null) return pid;
            }
          }
          return null;
        });
        expect(grandchildPid, isNotNull, reason: 'no grandchild pid recorded');
        expect(await _waitFor(() => _alive(grandchildPid!)), isTrue);

        process.kill(ProcessSignal.sigterm);
        await process.exitCode.timeout(const Duration(seconds: 10));

        // The direct child is gone; the grandchild, never signalled, lives.
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(
          await _waitFor(() => _alive(grandchildPid!)),
          isTrue,
          reason: 'a direct-kill must NOT reach the grandchild — the group '
              'has to be signalled as a unit',
        );
        Process.runSync('kill', <String>['-KILL', '--', '$grandchildPid']);
      },
      tags: <String>['unix'],
    );

    test(
      'Windows: the direct-PID fallback spawns ungrouped (pgid null) and '
      'terminate/kill act on the direct child',
      () async {
        if (!Platform.isWindows) {
          // windows-only: the direct-PID path cannot be exercised on POSIX.
          return;
        }
        final handle = await spawnProcessGroup(
          'cmd',
          <String>['/c', 'timeout', '/t', '30'],
        );
        expect(handle.pgid, isNull, reason: 'Windows runs ungrouped');
        addTearDown(() async {
          await handle.kill();
        });
        await handle.kill();
        await handle.process.exitCode.timeout(const Duration(seconds: 10));
      },
      tags: <String>['windows'],
    );
  });
}
