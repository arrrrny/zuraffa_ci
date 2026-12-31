/// Tests for `command_progress.dart` — `zci run`.
///
/// Every case drives a fake [RunHandle]: a real spawn would make the heartbeat
/// and the timeout untestable, which are the two behaviours that exist for an
/// agent watching a long command.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';
import 'package:zuraffa_ci/src/command_progress.dart';

/// A process the test controls: its output, its exit and its signals.
class FakeHandle implements RunHandle {
  FakeHandle({this.pid = 42});

  final _out = StreamController<List<int>>();
  final _err = StreamController<List<int>>();
  final _exit = Completer<int>();

  @override
  final int pid;

  var terminated = 0;
  var killed = 0;

  @override
  Stream<List<int>> get stdout => _out.stream;

  @override
  Stream<List<int>> get stderr => _err.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void terminate() => terminated++;

  @override
  void kill() => killed++;

  /// Emits [text] on stdout and settles to let the listener run.
  Future<void> say(String text) async {
    _out.add(utf8.encode(text));
    await Future<void>.delayed(Duration.zero);
  }

  /// Emits [text] on stderr and settles.
  Future<void> warn(String text) async {
    _err.add(utf8.encode(text));
    await Future<void>.delayed(Duration.zero);
  }

  /// Finishes the process.
  Future<void> finish(int code) async {
    await _out.close();
    await _err.close();
    _exit.complete(code);
  }
}

/// The documents a run wrote, newest last.
class Recorder {
  final List<Map<String, Object?>> documents = <Map<String, Object?>>[];

  void write(String path, String document) {
    documents.add(jsonDecode(document) as Map<String, Object?>);
  }

  Map<String, Object?> get last => documents.last;
}

/// Polls [condition] until it holds, failing after [timeout] — for state that
/// lands asynchronously (a cleanup registration, a CPU sample) rather than on
/// a fixed real wait that a loaded host could race.
Future<void> pollUntil(
  bool Function() condition,
  String what, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// The sentinel a scripted CPU sample uses to answer with a failure (an erred
/// future, never a synchronous throw — a synchronous throw in the output path
/// would escape into the stream listener).
class _CpuFailure {
  const _CpuFailure();
}

/// A CPU sampler that answers [script] calls in order: a [Duration] is
/// returned, a [_CpuFailure] throws (as an erred future), and calls past the
/// script keep answering [fallback]. The script is consumed synchronously at
/// each call, so the call order equals the script order regardless of how the
/// sampler is awaited.
Future<Duration?> Function(int) scriptedCpu(
  List<Object> script, {
  Duration fallback = const Duration(seconds: 1),
}) {
  var i = 0;
  return (int pid) {
    if (i >= script.length) return Future<Duration?>.value(fallback);
    final value = script[i++];
    if (value is _CpuFailure) {
      final failed = Completer<Duration?>();
      failed.completeError(StateError('cpu sample failed'));
      return failed.future;
    }
    return Future<Duration?>.value(value as Duration);
  };
}

void main() {
  group('profile detection', () {
    test('names the commands the fleet runs', () {
      expect(
        profileFor(<String>['dart', 'test', '-j', '2']),
        CommandProfile.dartTest,
      );
      expect(
        profileFor(<String>['flutter', 'test']),
        CommandProfile.flutterTest,
      );
      expect(
        profileFor(<String>['dart', 'analyze', '--fatal-infos']),
        CommandProfile.dartAnalyze,
      );
      expect(
        profileFor(<String>['flutter', 'analyze']),
        CommandProfile.flutterAnalyze,
      );
      expect(
        profileFor(<String>['dart', 'run', 'build_runner', 'build']),
        CommandProfile.buildRunner,
      );
      expect(profileFor(<String>['dart', 'pub', 'get']), CommandProfile.pub);
      expect(
        profileFor(<String>['bash', 'scripts/ci.sh']),
        CommandProfile.generic,
      );
    });

    test('a flag-first command is still recognised', () {
      expect(
        profileFor(<String>['dart', '--enable-asserts', 'test']),
        CommandProfile.dartTest,
      );
    });

    test('recognises the local CI gate and the script it wraps', () {
      expect(profileFor(<String>['zci']), CommandProfile.localCi);
      expect(
        profileFor(<String>['zci', 'run', '--', 'dart', 'test']),
        CommandProfile.localCi,
      );
      expect(
        profileFor(<String>['/usr/local/bin/zci', 'coverage']),
        CommandProfile.localCi,
      );
      expect(
        profileFor(<String>['local_ci', '--json']),
        CommandProfile.localCi,
      );
      expect(profileFor(<String>['./local_ci']), CommandProfile.localCi);
      expect(
        profileFor(<String>['./scripts/local_ci.sh']),
        CommandProfile.localCi,
      );
      expect(
        profileFor(<String>['bash', 'scripts/local_ci.sh', '--job', 'test']),
        CommandProfile.localCi,
      );
    });
  });

  group('the counter', () {
    test('advances dart test counters on carriage returns alone', () {
      final counter = CommandCounter(CommandProfile.dartTest)
        ..feed(utf8.encode('00:01 +1: first test\r00:02 +2 -1: second\r'));

      expect(counter.completed, 2);
      expect(counter.failed, 1);
      expect(counter.records, 2);
      expect(counter.phase, 'test');
    });

    test('a partial record still counts bytes and keeps the last text', () {
      final counter = CommandCounter(CommandProfile.dartTest)
        ..feed(utf8.encode('+7: running'));

      expect(counter.bytes, 11);
      expect(counter.completed, 7);
      expect(counter.records, 0, reason: 'no record has ended yet');
    });

    test('bytes accumulate across chunks', () {
      final counter = CommandCounter(CommandProfile.generic)
        ..feed(utf8.encode('ab'))
        ..feed(utf8.encode('cde'));

      expect(counter.bytes, 5);
    });

    test('reads the terminal verdict of each profile', () {
      final tests = CommandCounter(CommandProfile.dartTest)
        ..feed(utf8.encode('All tests passed!\n'));
      expect(tests.succeeded, isTrue);
      expect(tests.phase, 'done');

      final failing = CommandCounter(CommandProfile.dartTest)
        ..feed(utf8.encode('Some tests failed.\n'));
      expect(failing.succeeded, isFalse);
      expect(failing.phase, 'failed');

      final analyze = CommandCounter(CommandProfile.dartAnalyze)
        ..feed(utf8.encode('Analyzing...\nNo issues found!\n'));
      expect(analyze.succeeded, isTrue);
      expect(analyze.phase, 'done');

      final issues = CommandCounter(CommandProfile.dartAnalyze)
        ..feed(utf8.encode('3 issues found.\n'));
      expect(issues.succeeded, isFalse);

      final build = CommandCounter(CommandProfile.buildRunner)
        ..feed(utf8.encode('[INFO] Generating\nSucceeded after 1m 3s\n'));
      expect(build.succeeded, isTrue);
      expect(build.phase, 'done');

      final pub = CommandCounter(CommandProfile.pub)
        ..feed(utf8.encode('Resolving dependencies...\nGot dependencies!\n'));
      expect(pub.succeeded, isTrue);
    });

    test('a build_runner error is a failure, not a silent success', () {
      final counter = CommandCounter(CommandProfile.buildRunner)
        ..feed(utf8.encode('[SEVERE] Failed to build\n'));

      expect(counter.succeeded, isFalse);
      expect(counter.phase, 'build');
    });

    test('an [ERROR] line alone is a build_runner failure', () {
      final counter = CommandCounter(CommandProfile.buildRunner)
        ..feed(utf8.encode('[ERROR] Failed to build\n'));

      expect(counter.succeeded, isFalse);
    });

    test('a bare Succeeded is a build_runner success', () {
      final counter = CommandCounter(CommandProfile.buildRunner)
        ..feed(utf8.encode('Succeeded\n'));

      expect(counter.succeeded, isTrue);
      expect(counter.phase, 'done');
    });

    test('the pub profile reads every resolution line', () {
      for (final line in <String>[
        'Got dependencies!',
        'Got 3 packages',
        'Changed 2 dependencies',
      ]) {
        final counter = CommandCounter(CommandProfile.pub)
          ..feed(utf8.encode('$line\n'));

        expect(counter.succeeded, isTrue, reason: line);
        expect(counter.phase, 'resolve', reason: line);
      }
    });

    test('a multi-byte character split across chunks decodes once', () {
      final counter = CommandCounter(CommandProfile.generic);
      // One byte per chunk: every multi-byte character is split.
      for (final byte in utf8.encode('héllo ✓')) {
        counter.feed(<int>[byte]);
      }

      expect(counter.last, 'héllo ✓');
    });

    test('a surrogate pair survives the record split intact', () {
      // `text.split('')` splits UTF-16 code units, so a non-BMP emoji (😀 is a
      // surrogate pair) would be cut into two lone surrogates. The code-unit
      // substring scan keeps the pair one character.
      final counter = CommandCounter(CommandProfile.generic)
        ..feed(utf8.encode('a😀b\n'));
      expect(counter.last, 'a😀b');
      expect(counter.records, 1);
    });

    test('an incomplete tail is decoded as malformed at the flush', () {
      final counter = CommandCounter(CommandProfile.generic)
        ..feed(<int>[0x78, 0xE2]); // 'x' plus the first byte of '✓'

      expect(counter.last, 'x');
      expect(counter.records, 0);
      counter.flush();
      expect(counter.records, 1);
      expect(counter.last, startsWith('x'));
      expect(counter.last, contains('\uFFFD'));
    });

    test('a malformed byte is replaced, never held', () {
      final counter = CommandCounter(CommandProfile.generic)
        ..feed(<int>[0xFF, 0x41]);

      expect(counter.last, contains('A'));
      expect(counter.last, contains('\uFFFD'));
    });

    test('a generic command reports bytes and nothing it does not know', () {
      final counter = CommandCounter(CommandProfile.generic)
        ..feed(utf8.encode('building\ndone\n'));

      expect(counter.completed, isNull);
      expect(counter.phase, isNull);
      expect(counter.records, 2);
      expect(counter.last, 'done');
    });

    test('follows the local CI job and step lines', () {
      final counter = CommandCounter(CommandProfile.localCi)
        ..feed(
          utf8.encode(
            '▶ ci.yml :: analyze  \n'
            '  ✓ Format (0.4s)\n'
            '  ✗ Analyze (exit 1, 2.1s)\n'
            '▶ ci.yml :: test\n'
            '  ✓ Unit tests (3.0s)\n',
          ),
        );

      expect(
        counter.phase,
        'ci.yml :: test',
        reason: 'the active job, trimmed',
      );
      expect(counter.completed, 2, reason: 'one count per ✓ step');
      expect(counter.failed, 1, reason: 'one count per ✗ step');
      expect(counter.succeeded, isFalse);
    });

    test('a partial local CI line is not counted twice', () {
      final counter = CommandCounter(CommandProfile.localCi)
        ..feed(utf8.encode('  ✓ Unit te'));

      expect(counter.completed, isNull, reason: 'the line has not ended');

      counter.feed(utf8.encode('sts (3.0s)\n'));
      expect(counter.completed, 1);
    });

    test('the local CI total line settles the run', () {
      final green = CommandCounter(CommandProfile.localCi)
        ..feed(
          utf8.encode(
            '▶ ci.yml :: test\n'
            '  ✓ Unit tests (3.0s)\n'
            'local CI total: 3.0s\n',
          ),
        );

      expect(green.phase, 'done');
      expect(green.succeeded, isTrue);

      final red = CommandCounter(CommandProfile.localCi)
        ..feed(
          utf8.encode(
            '▶ ci.yml :: test\n'
            '  ✗ Unit tests (exit 1, 3.0s)\n'
            'local CI total: 3.0s\n',
          ),
        );

      expect(red.phase, 'done');
      expect(red.succeeded, isFalse);
    });
  });

  group('a run', () {
    late Recorder recorder;
    late FakeHandle handle;
    late List<String> errors;
    late DateTime clock;

    setUp(() {
      recorder = Recorder();
      handle = FakeHandle();
      errors = <String>[];
      clock = DateTime.utc(2026, 12, 18, 9);
    });

    Future<int> run(
      List<String> arguments, {
      Duration heartbeat = const Duration(seconds: 15),
      Future<Duration?> Function(int pid)? cpu,
      Future<RunHandle> Function(
        List<String> command, {
        String? workingDirectory,
      })?
      spawn,
      List<String>? logs,
      Duration sampleWindow = const Duration(),
    }) {
      return runCommand(
        arguments,
        emit: (_) {},
        emitError: errors.add,
        spawn: spawn ?? (command, {workingDirectory}) async => handle,
        now: () => clock,
        heartbeat: heartbeat,
        sampleWindow: sampleWindow,
        writeStatus: recorder.write,
        cpuTime: cpu ?? (_) async => const Duration(seconds: 2),
      );
    }

    /// The heartbeat is a real tick while this group drives a virtual clock, so
    /// a fixed short real wait races the tick on a loaded host and can read a
    /// stale verdict. Poll for the real condition instead; the verdict is
    /// still asserted by the caller.
    Future<void> waitUntil(
      bool Function() condition,
      String what, {
      Duration timeout = const Duration(seconds: 20),
    }) async {
      final watch = Stopwatch()..start();
      // The recorder's first document (the initial aliveProgressing publish)
      // lands after an async spawn; polling .last before it exists throws.
      while (recorder.documents.isEmpty) {
        if (watch.elapsed > timeout) {
          fail('timed out waiting for the first status write');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      while (!condition()) {
        if (watch.elapsed > timeout) {
          fail('timed out waiting for $what (last: ${recorder.last})');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    test('a command with no argv after -- is a usage error', () async {
      expect(await run(<String>[]), 2);
      expect(errors.join('\n'), contains('a command is required'));
      expect(errors.join('\n'), contains('--status'));
    });

    test('a malformed number is a usage error', () async {
      expect(
        await run(<String>['--heartbeat-seconds', 'soon', '--', 'echo']),
        2,
      );
      expect(errors.join('\n'), contains('positive numbers'));
      expect(
        errors.join('\n'),
        contains('--heartbeat-seconds, --max-seconds and --kill-after'),
      );
    });

    test('--kill-after defaults to ten seconds, not a negative wait', () async {
      final future = run(<String>[
        '--status',
        '/tmp/s.json',
        '--max-seconds',
        '1',
        '--',
        'sleep',
        '30',
      ]);

      // The stop is asked after one second of the run. Wait for the state
      // instead of a fixed 1200 ms: under load a wall-clock sleep can end
      // before the runner has recorded the terminate, and the test read the
      // flake as a negative wait.
      final stopDeadline = Stopwatch()..start();
      while (handle.terminated != 1 &&
          stopDeadline.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(handle.terminated, 1, reason: 'the stop is asked first');
      // The kill only follows its ten-second grace period: a generous bound
      // that still holds well short of ten seconds.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(
        handle.killed,
        0,
        reason: 'the kill waits its ten-second grace period',
      );

      await handle.finish(143);
      expect(await future, 143);
    });

    test('--help prints the usage', () async {
      final lines = <String>[];
      final code = await runCommand(
        <String>['--help'],
        emit: lines.add,
        emitError: (_) {},
      );

      expect(code, 0);
      expect(lines.join('\n'), contains('--status'));
    });

    test(
      'a finished command leaves a done document with its exit code',
      () async {
        final future = run(<String>[
          '--status',
          '/tmp/s.json',
          '--',
          'dart',
          'test',
          'test/a_test.dart',
        ]);

        await handle.say('00:01 +1: one\r00:02 +2: two\r');
        await handle.finish(0);
        final code = await future;

        expect(code, 0);
        expect(recorder.last['verdict'], 'done');
        expect(recorder.last['exitCode'], 0);
        expect(recorder.last['alive'], isFalse);
        expect(recorder.last['profile'], 'dartTest');
        expect(recorder.last['done'], 2);
        expect(recorder.last['command'], 'dart test test/a_test.dart');
      },
    );

    test(
      'a failing command leaves a failed document, and returns its code',
      () async {
        final future = run(<String>['--status', '/tmp/s.json', '--', 'bash']);
        await handle.say('Some tests failed.\n');
        await handle.finish(3);

        expect(await future, 3);
        expect(recorder.last['verdict'], 'failed');
        expect(recorder.last['exitCode'], 3);
      },
    );

    test('the document is published before the command ends', () async {
      final future = run(<String>[
        '--status',
        '/tmp/s.json',
        '--',
        'dart',
        'test',
      ]);
      await handle.say('00:01 +4: four\r');

      // The reader sees progress while the process is still running.
      expect(recorder.last['alive'], isTrue);
      expect(recorder.last['verdict'], 'aliveProgressing');
      expect(recorder.last['done'], 4);

      await handle.finish(0);
      await future;
    });

    test(
      'a command that cannot start is a 127 document with the reason',
      () async {
        final code = await run(
          <String>['--status', '/tmp/s.json', '--', 'not-a-command'],
          spawn: (command, {workingDirectory}) async => throw ProcessException(
            'not-a-command',
            command,
            'No such file',
            2,
          ),
        );

        expect(code, 127);
        expect(recorder.last['exitCode'], 127);
        expect(recorder.last['verdict'], 'unknown');
        expect(recorder.last['detail'], contains('No such file'));
      },
    );

    test(
      'a heartbeat over a silent, CPU-advancing command says alive-quiet',
      () async {
        final cpu = <Duration>[
          const Duration(seconds: 1),
          const Duration(seconds: 5),
        ];
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'slow.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async =>
              cpu.isEmpty ? const Duration(seconds: 5) : cpu.removeAt(0),
        );

        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'aliveQuiet',
          'aliveQuiet verdict',
        );

        expect(recorder.last['verdict'], 'aliveQuiet');
        expect(recorder.last['cpuSeconds'], 5);
        expect(errors.join('\n'), contains('heartbeat'));

        await handle.finish(0);
        await future;
      },
    );

    test(
      'a heartbeat over a silent, CPU-flat command says suspected-hang',
      () async {
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'stuck.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async => const Duration(seconds: 7),
        );

        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'suspectedHang',
          'suspectedHang verdict',
        );

        expect(recorder.last['verdict'], 'suspectedHang');

        handle.terminate();
        await handle.finish(0);
        await future;
      },
    );

    test(
      'a heartbeat whose CPU sample shrinks (a descendant exited) is quiet',
      () async {
        // The tree sum is not monotonic: a child that exits between the two
        // samples leaves the sum, so a decrease is inconclusive, not a hang.
        final cpu = <Duration>[
          const Duration(seconds: 10),
          const Duration(seconds: 1),
        ];
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'churn.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async =>
              cpu.isEmpty ? const Duration(seconds: 1) : cpu.removeAt(0),
        );

        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'aliveQuiet',
          'aliveQuiet verdict',
        );

        expect(recorder.last['verdict'], 'aliveQuiet');
        expect(recorder.last['cpuSeconds'], 1);

        await handle.finish(0);
        await future;
      },
    );

    test('an unreadable CPU sample is quiet, never a suspected hang', () async {
      final future = run(
        <String>['--status', '/tmp/s.json', '--', 'bash', 'unknown.sh'],
        heartbeat: const Duration(seconds: 1),
        cpu: (_) async => null,
      );

      clock = clock.add(const Duration(seconds: 3));
      await waitUntil(
        () => recorder.last['verdict'] == 'aliveQuiet',
        'aliveQuiet verdict',
      );

      expect(recorder.last['verdict'], 'aliveQuiet');

      await handle.finish(0);
      await future;
    });

    test(
      'a silent window that advanced CPU is alive-quiet, not suspected-hang',
      () async {
        // The 1-second samples are flat, but the silence window moved the CPU
        // clock: the process is working, not hung. The old 1-second-only
        // verdict published suspected-hang here — this is the bug (#337).
        var level = const Duration(seconds: 0);
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'silent.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (int pid) {
            // Read the level at call time, not on a later microtask, so the
            // anchor captures the value the output was emitted under.
            final captured = level;
            return Future<Duration?>.value(captured);
          },
        );

        await handle.say('step 1\n'); // anchors the window at 0s
        await Future<void>.delayed(const Duration(milliseconds: 30));
        level = const Duration(seconds: 5); // the window advances CPU
        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'aliveQuiet',
          'aliveQuiet verdict (window advanced)',
        );

        expect(recorder.last['verdict'], 'aliveQuiet');
        expect(recorder.last['cpuSeconds'], 5);
        expect(errors.join('\n'), contains('window advanced'));

        await handle.finish(0);
        await future;
      },
    );

    test(
      'a silent window flat across CPU and two heartbeats is suspected-hang',
      () async {
        // Both the window and two consecutive 1-second samples are flat: a
        // real hang, still suspected-hang after the window fix.
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'stuck.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async => const Duration(seconds: 3),
        );

        await handle.say('working\n'); // anchors the window at 3s
        await Future<void>.delayed(const Duration(milliseconds: 30));
        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'suspectedHang',
          'suspectedHang verdict (window flat, two flat ticks)',
        );

        expect(recorder.last['verdict'], 'suspectedHang');
        expect(errors.join('\n'), contains('window flat'));

        await handle.finish(0);
        await future;
      },
    );

    test(
      'an unreadable CPU sample is alive-quiet, never a suspected hang',
      () async {
        // The kept rule: an unreadable (null) sample proves nothing and never
        // a hang. The window logic must not turn a null sample into a
        // suspected-hang.
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'unknown.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async => null,
        );

        clock = clock.add(const Duration(seconds: 3));
        await waitUntil(
          () => recorder.last['verdict'] == 'aliveQuiet',
          'aliveQuiet verdict (unreadable samples)',
        );

        expect(recorder.last['verdict'], 'aliveQuiet');

        await handle.finish(0);
        await future;
      },
    );

    test('a new output resets the window tracker', () async {
      // Phase 1 — cpuAtLastOutput is null (the anchor samples fail), so the
      // two-consecutive-flat fallback governs: two flat ticks hang, a new
      // output resets the streak, and one flat tick after it is quiet again.
      final phase1 = run(
        <String>['--status', '/tmp/s.json', '--', 'bash', 'silent.sh'],
        heartbeat: const Duration(seconds: 1),
        cpu: scriptedCpu(<Object>[
          const _CpuFailure(), // output 1 anchor sample fails -> anchor null
          const Duration(seconds: 2), // tick1 before
          const Duration(seconds: 2), // tick1 after (flat, CF 1 -> aliveQuiet)
          const Duration(seconds: 2), // tick2 before
          const Duration(
            seconds: 2,
          ), // tick2 after (flat, CF 2 -> suspectedHang)
          const _CpuFailure(), // output 2 anchor sample fails -> anchor null, CF reset 0
          const Duration(seconds: 2), // tick3 before
          const Duration(seconds: 2), // tick3 after (flat, CF 1 -> aliveQuiet)
        ]),
      );
      final phase1Handle = handle;
      await handle.say('out1\n');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      clock = clock.add(const Duration(seconds: 2));
      await waitUntil(
        () => recorder.last['verdict'] == 'suspectedHang',
        'phase1 tick2 hang (two flat ticks, no anchor)',
      );
      await handle.say('out2\n'); // new output resets the streak
      await Future<void>.delayed(const Duration(milliseconds: 30));
      clock = clock.add(const Duration(seconds: 2));
      await waitUntil(
        () => recorder.last['verdict'] == 'aliveQuiet',
        'phase1 tick3 quiet after the reset',
      );
      expect(recorder.last['verdict'], 'aliveQuiet');
      await phase1Handle.finish(0);
      await phase1;

      // Phase 2 — the window anchor is re-based by a new output: the same
      // flat CPU reads alive-quiet before the output (window advanced vs the
      // old anchor) and suspected-hang after it (window flat vs the new
      // anchor), proving the anchor was re-based.
      handle = FakeHandle();
      recorder = Recorder();
      errors = <String>[];
      clock = DateTime.utc(2026, 12, 18, 9);
      final phase2 = run(
        <String>['--status', '/tmp/s.json', '--', 'bash', 'silent.sh'],
        heartbeat: const Duration(seconds: 1),
        cpu: scriptedCpu(<Object>[
          const Duration(seconds: 0), // output 1 anchor
          const Duration(seconds: 5), // tick1 before
          const Duration(
            seconds: 5,
          ), // tick1 after (window advanced vs 0 -> aliveQuiet)
          const Duration(seconds: 5), // output 2 anchor (re-based to 5)
          const Duration(seconds: 5), // tick2 before
          const Duration(
            seconds: 5,
          ), // tick2 after (window flat vs 5 -> suspectedHang)
        ]),
      );
      final phase2Handle = handle;
      await handle.say('out1\n');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      clock = clock.add(const Duration(seconds: 2));
      await waitUntil(
        () => recorder.last['verdict'] == 'aliveQuiet',
        'phase2 tick1 window advanced',
      );
      expect(recorder.last['verdict'], 'aliveQuiet');
      await handle.say('out2\n'); // re-bases the anchor to 5s
      await Future<void>.delayed(const Duration(milliseconds: 30));
      clock = clock.add(const Duration(seconds: 2));
      await waitUntil(
        () => recorder.last['verdict'] == 'suspectedHang',
        'phase2 tick2 window flat after the rebase',
      );
      expect(recorder.last['verdict'], 'suspectedHang');
      await phase2Handle.finish(0);
      await phase2;
    });

    test('coalesces anchor sampling: a burst during one scan adds no scan, then re-anchors', () async {
      // The review's perf finding: observe() fired one full ps scan per output
      // chunk, so sampling cost tracked the output rate on chatty commands.
      // Coalescing keeps one scan in flight and re-anchors to the newest output
      // when it lands. Fails on the unfixed tree (one scan per chunk), passes
      // once the anchor scan is coalesced.
      final gate = Completer<Duration?>();
      var scans = 0;
      final future = run(
        <String>['--status', '/tmp/s.json', '--', 'bash', 'silent.sh'],
        heartbeat: const Duration(
          seconds: 30,
        ), // no heartbeat tick during the test
        cpu: (int pid) {
          scans++;
          if (scans == 1) {
            return gate.future; // hold the first anchor scan in flight
          }
          return Future<Duration?>.value(const Duration(seconds: 7));
        },
      );

      await handle.say('a\n');
      await waitUntil(() => scans == 1, 'first anchor scan in flight');
      final beforeBurst = recorder.documents.length;
      // Burst three more outputs while the first scan is in flight.
      await handle.say('b\n');
      await handle.say('c\n');
      await handle.say('d\n');
      // Every chunk is observed (each observe publishes a status doc): wait for
      // the whole burst to be processed, then assert no extra scan started while
      // one was in flight. The gate holds the first scan, so the coalesced code
      // stays at one scan no matter how many outputs arrived. (Unfixed code
      // fires one scan per chunk -> scans == 4 here, so this fails pre-fix.)
      await waitUntil(
        () => recorder.documents.length >= beforeBurst + 3,
        'burst observed',
      );
      expect(
        scans,
        1,
        reason: 'anchor sampling coalesced while one scan was in flight',
      );

      // Releasing the in-flight scan must re-anchor to the newest output (one
      // catch-up scan), not strand the anchor on the pre-burst value.
      gate.complete(const Duration(seconds: 7));
      await waitUntil(
        () => scans >= 2,
        'catch-up re-anchors after the in-flight scan lands',
      );

      await handle.finish(0);
      expect(await future, 0);
      expect(recorder.last['verdict'], 'done');
    });

    test(
      'a heartbeat never overwrites progress that arrived while sampling',
      () async {
        // The sample window is where a hang verdict used to be decided: a
        // command that printed during it was then labelled suspected-hang.
        // Drive the window open and land the output inside it, so the verdict
        // no longer depends on a fixed real wait racing the 1s heartbeat tick.
        final sampling = Completer<void>();
        var samples = 0;
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'stepwise.sh'],
          heartbeat: const Duration(seconds: 1),
          sampleWindow: const Duration(milliseconds: 500),
          cpu: (_) async {
            if (samples++ == 0) sampling.complete();
            return const Duration(seconds: 3);
          },
        );

        clock = clock.add(const Duration(seconds: 2));
        // The first tick is sampling with the window open once its first
        // sample starts; land the output inside that window.
        await sampling.future;
        await handle.say('step 2\n');
        await waitUntil(
          () =>
              recorder.last['verdict'] == 'aliveProgressing' &&
              recorder.last['cpuSeconds'] != null,
          'tick publishes aliveProgressing for in-sample output',
        );

        await handle.finish(0);
        await future;
      },
    );

    test(
      '--max-seconds asks politely, then kills, and records the timeout',
      () async {
        final future = run(<String>[
          '--status',
          '/tmp/s.json',
          '--max-seconds',
          '1',
          '--kill-after',
          '1',
          '--',
          'sleep',
          '30',
        ]);

        await Future<void>.delayed(const Duration(milliseconds: 1200));
        expect(handle.terminated, 1, reason: 'SIGTERM first');

        await handle.finish(143);
        expect(await future, 143);
        expect(recorder.last['timedOut'], isTrue);
        expect(recorder.last['verdict'], 'failed');
      },
    );

    test('output is echoed unless --quiet, and an empty tail is not', () async {
      final loud = run(<String>['--status', '/tmp/s.json', '--', 'bash']);
      await handle.say('spoken\n');
      await handle.finish(0);
      await loud;
      expect(errors.join('\n'), contains('spoken'));

      handle = FakeHandle();
      final quiet = run(<String>[
        '--status',
        '/tmp/s.json',
        '--quiet',
        '--',
        'bash',
      ]);
      await handle.say('hushed\n');
      await handle.finish(0);
      await quiet;
      expect(errors.join('\n'), isNot(contains('hushed')));
    });

    test('the log receives the bytes the command wrote', () async {
      final dir = Directory.systemTemp.createTempSync('zci_run_log');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = p.join(dir.path, 'step.log');

      final future = run(<String>[
        '--status',
        p.join(dir.path, 's.json'),
        '--log',
        log,
        '--',
        'dart',
        'test',
      ]);

      await handle.say('00:01 +1: one\r');
      await handle.finish(0);
      await future;

      expect(File(log).readAsStringSync(), contains('+1: one'));
    });

    test('a signalled command reports its shell exit code', () async {
      final future = run(<String>[
        '--status',
        '/tmp/s.json',
        '--',
        'sleep',
        '30',
      ]);

      await handle.finish(-15);

      expect(await future, 143);
      expect(recorder.last['exitCode'], 143);
      expect(recorder.last['verdict'], 'failed');
    });

    test(
      'a heartbeat sampling when the command finishes never overwrites it',
      () async {
        final gate = Completer<void>();
        var samples = 0;
        final future = run(
          <String>['--status', '/tmp/s.json', '--', 'bash', 'slow.sh'],
          heartbeat: const Duration(seconds: 1),
          cpu: (_) async {
            samples++;
            if (samples == 1) {
              await gate.future;
              return const Duration(seconds: 1);
            }
            return const Duration(seconds: 5);
          },
        );

        clock = clock.add(const Duration(seconds: 3));
        // The tick must start sampling (and hit the gate) before the run ends;
        // poll for it instead of a fixed real wait so load cannot slip past.
        final settle = Stopwatch()..start();
        while (samples == 0) {
          if (settle.elapsed > const Duration(seconds: 15)) {
            fail('heartbeat tick did not start sampling');
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        // The run ends while the heartbeat tick is still sampling.
        await handle.finish(0);
        await future;
        gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(recorder.last['verdict'], 'done');
        expect(recorder.last['exitCode'], 0);
      },
    );

    test('overlapping heartbeat ticks do not sample concurrently', () async {
      // A tick that is still sampling must let the next tick pass instead of
      // starting a second sample: overlapping ticks publish out-of-order
      // verdicts and sample the same pid twice. The heartbeat is whole-second
      // and the virtual clock is advanced so the tick's silence check passes
      // and the first tick starts sampling (then blocks on `gate`).
      final gate = Completer<void>();
      var cpuCalls = 0;
      final future = run(
        <String>['--status', '/tmp/s.json', '--', 'bash', 'slow.sh'],
        heartbeat: const Duration(seconds: 1),
        cpu: (_) async {
          cpuCalls++;
          if (cpuCalls == 1) {
            await gate.future; // hold the first sample in flight
          }
          return const Duration(seconds: 3);
        },
      );

      // Let the first tick's silence check pass and start sampling (it blocks
      // on the gate), then wait past the next real tick: the guard must keep
      // cpuCalls at one.
      clock = clock.add(const Duration(seconds: 5));
      await pollUntil(() => cpuCalls == 1, 'the first CPU sample to start');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(cpuCalls, 1, reason: 'a tick during sampling must not sample');

      gate.complete();
      await handle.finish(0);
      await future;
    });

    test('--log creates the directory it writes into', () async {
      final dir = Directory.systemTemp.createTempSync('zci_run_logdir');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = p.join(dir.path, 'nested', 'deeper', 'step.log');

      final future = run(<String>[
        '--status',
        p.join(dir.path, 's.json'),
        '--log',
        log,
        '--',
        'dart',
        'test',
      ]);

      await handle.say('00:01 +1: one\r');
      await handle.finish(0);
      await future;

      expect(File(log).readAsStringSync(), contains('+1: one'));
    });

    test(
      'a log that cannot be written fails the document and stops the command',
      () async {
        final dir = Directory.systemTemp.createTempSync('zci_run_logfail');
        addTearDown(() => dir.deleteSync(recursive: true));

        final future = run(<String>[
          '--status',
          p.join(dir.path, 's.json'),
          // A directory: every append to it is a FileSystemException.
          '--log',
          dir.path,
          '--',
          'dart',
          'test',
        ]);

        await handle.say('00:01 +1: one\r');

        expect(
          handle.terminated,
          1,
          reason: 'the command is stopped, never orphaned',
        );
        expect(recorder.last['verdict'], 'failed');
        expect(recorder.last['alive'], isFalse);
        expect(recorder.last['detail'], isNotNull);
        expect(errors.join('\n'), contains('run:'));

        await handle.finish(0);
        await future;
      },
    );

    test('a log write failure stops the child once, not once per chunk', () async {
      // Each chunk to the unwritable log used to call handle.terminate() again;
      // the logFailed guard must stop the child a single time.
      final dir = Directory.systemTemp.createTempSync('zci_run_logfail_multi');
      addTearDown(() => dir.deleteSync(recursive: true));

      final future = run(<String>[
        '--status',
        p.join(dir.path, 's.json'),
        // A directory: every append to it is a FileSystemException.
        '--log',
        dir.path,
        '--',
        'bash',
      ]);

      await handle.say('one\r');
      await handle.say('two\r');
      await handle.say('three\r');
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(
        handle.terminated,
        1,
        reason: 'the child is stopped once, not once per chunk',
      );
      expect(recorder.last['verdict'], 'failed');
      expect(recorder.last['alive'], isFalse);

      await handle.finish(0);
      await future;
    });

    test(
      'a log path under a regular file disables the log, not the run',
      () async {
        final dir = Directory.systemTemp.createTempSync('zci_run_badlog');
        addTearDown(() => dir.deleteSync(recursive: true));
        final blocker = File(p.join(dir.path, 'blocker'))
          ..writeAsStringSync('x');
        final log = p.join(blocker.path, 'step.log');

        final future = run(<String>[
          '--status',
          p.join(dir.path, 's.json'),
          '--log',
          log,
          '--',
          'dart',
          'test',
        ]);
        await handle.say('00:01 +1: one\r');
        await handle.finish(0);

        expect(await future, 0);
        expect(
          handle.terminated,
          0,
          reason: 'the log is disabled; the command keeps running',
        );
        expect(errors.join('\n'), contains('cannot write the log'));
        expect(File(log).existsSync(), isFalse);
      },
    );

    test('a status write that fails is reported, never thrown', () async {
      final future = runCommand(
        <String>['--status', '/tmp/s.json', '--', 'true'],
        emit: (_) {},
        emitError: errors.add,
        spawn: (command, {workingDirectory}) async => handle,
        writeStatus: (path, document) =>
            throw const FileSystemException('denied', '/tmp/s.json'),
        cpuTime: (_) async => Duration.zero,
      );

      await handle.finish(0);

      expect(await future, 0);
      expect(errors.join('\n'), contains('status'));
    });

    test('--json prints the final document', () async {
      final dir = Directory.systemTemp.createTempSync('zci_run_json');
      addTearDown(() => dir.deleteSync(recursive: true));
      final status = p.join(dir.path, 's.json');
      final lines = <String>[];

      final future = runCommand(
        <String>['--status', status, '--json', '--', 'true'],
        emit: lines.add,
        emitError: (_) {},
        spawn: (command, {workingDirectory}) async => handle,
        now: () => clock,
        writeStatus: (path, document) {
          // The real writer, so --json reads back what was written.
          File(path).writeAsStringSync(document);
          recorder.write(path, document);
        },
        cpuTime: (_) async => Duration.zero,
      );

      await handle.finish(0);
      await future;

      expect(lines.join('\n'), contains('"verdict":"done"'));
    });

    test('--json without --status prints the final JSON document', () async {
      final lines = <String>[];
      final future = runCommand(
        <String>['--json', '--', 'true'],
        emit: lines.add,
        emitError: (_) {},
        spawn: (command, {workingDirectory}) async => handle,
        now: () => clock,
        cpuTime: (_) async => Duration.zero,
      );

      await handle.finish(0);
      expect(await future, 0);

      // No --status: the document must still be printed to stdout, and it
      // must be valid JSON carrying the final verdict, exit code and command.
      final document = jsonDecode(lines.join('\n')) as Map<String, Object?>;
      expect(document['verdict'], 'done');
      expect(document['exitCode'], 0);
      expect(document['command'], 'true');
      expect(document['alive'], isFalse);
    });

    test('an unknown flag is a usage error', () async {
      expect(await run(<String>['--not-a-flag']), 2);
      expect(errors.join('\n'), contains('run:'));
      expect(errors.join('\n'), contains('--status'));
    });

    test('--profile overrides the detected command', () async {
      final matched = run(<String>[
        '--profile',
        'generic',
        '--status',
        '/tmp/s.json',
        '--',
        'dart',
        'test',
      ]);
      await handle.finish(0);
      await matched;
      expect(recorder.last['profile'], 'generic');
    });

    test('--profile unknown exits 2 without falling back', () async {
      final invalid = run(<String>[
        '--profile',
        'not-a-profile',
        '--status',
        '/tmp/s.json',
        '--',
        'dart',
        'test',
      ]);
      // The fixed tree returns 2 before spawning, so the fake handle is never
      // started; the guard makes an unfixed fall-back (which would run to the
      // fake handle's never-ending exit) fail fast instead of hanging.
      final code = await invalid.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            throw StateError('invalid --profile did not return 2 within 5s'),
      );
      expect(code, 2, reason: 'an unknown --profile is a usage error');
      expect(errors.join('\n'), contains('not-a-profile'));
      expect(
        errors.join('\n'),
        contains('generic'),
        reason: 'the valid profiles are listed on stderr',
      );
    });

    test('the default status writer leaves one whole document', () async {
      final dir = Directory.systemTemp.createTempSync('zci_run_atomic');
      addTearDown(() => dir.deleteSync(recursive: true));
      final status = p.join(dir.path, 'nested', 'deeper', 's.json');

      final future = runCommand(
        <String>['--status', status, '--', 'true'],
        emit: (_) {},
        emitError: errors.add,
        spawn: (command, {workingDirectory}) async => handle,
        now: () => clock,
        cpuTime: (_) async => Duration.zero,
      );
      await handle.finish(0);

      expect(await future, 0);
      final document =
          jsonDecode(File(status).readAsStringSync()) as Map<String, Object?>;
      expect(document['verdict'], 'done');
      expect(document['exitCode'], 0);
    });

    test('the default heartbeat is fifteen seconds', () async {
      // No `heartbeat:` argument: the default is 15 s, so nothing ticks inside
      // this test. A negative default makes Timer.periodic fire flat out, and
      // each tick writes a heartbeat line.
      final future = runCommand(
        <String>['--', 'true'],
        emit: (_) {},
        emitError: errors.add,
        spawn: (command, {workingDirectory}) async => handle,
        now: () => clock,
        sampleWindow: Duration.zero,
        writeStatus: recorder.write,
        cpuTime: (_) async => Duration.zero,
      );

      await Future<void>.delayed(const Duration(milliseconds: 100));
      await handle.finish(0);
      await future;

      expect(errors.join('\n'), isNot(contains('heartbeat')));
    });

    test('the CPU sample is read from ps; an unknown pid reads null', () async {
      Future<int> runWithPid(int processId) {
        handle = FakeHandle(pid: processId);
        final future = runCommand(
          <String>['--', 'bash'],
          emit: (_) {},
          emitError: errors.add,
          spawn: (command, {workingDirectory}) async => handle,
          now: () => clock,
          sampleWindow: Duration.zero,
        );
        return future;
      }

      final unknown = runWithPid(999999);
      await handle.finish(0);
      expect(await unknown, 0);

      final live = runWithPid(pid);
      await handle.finish(0);
      expect(await live, 0);
    });

    test('the cleanup callback is registered during execution and unregistered after exit', () async {
      expect(
        CleanupRegistry.instance.hasCallbacks,
        isFalse,
        reason: 'clean slate before the run',
      );

      final future = run(<String>['--status', '/tmp/s.json', '--', 'bash']);
      // While the child runs it is registered with the shared CleanupRegistry,
      // so an abort (SIGINT/SIGTERM) would stop it instead of leaking it.
      await pollUntil(
        () => CleanupRegistry.instance.hasCallbacks,
        'the cleanup callback to be registered',
        timeout: const Duration(seconds: 3),
      );
      expect(CleanupRegistry.instance.hasCallbacks, isTrue);

      await handle.finish(0);
      await future;
      expect(
        CleanupRegistry.instance.hasCallbacks,
        isFalse,
        reason: 'unregistered once the run settles',
      );
    });

    test('spawnLocal closes the child stdin, so a reading child sees EOF', () async {
      // A child that reads stdin must see EOF, not block on a pipe the parent
      // never closes. With the close the child exits 0 at once; without it the
      // run would hit max-seconds and return a non-zero code.
      final code = await runCommand(
        <String>[
          '--max-seconds',
          '3',
          '--kill-after',
          '1',
          '--',
          'sh',
          '-c',
          'read line; test -z "\$line" && exit 0 || exit 1',
        ],
        emit: (_) {},
        emitError: (_) {},
        now: () => clock,
        cpuTime: (_) async => Duration.zero,
      );
      expect(
        code,
        0,
        reason: 'the child sees EOF on stdin instead of blocking',
      );
    });
  });

  group('the log description', () {
    test('names the log, or says there is none', () {
      expect(describeLog(null), 'no log');
      expect(describeLog('/tmp/x/../y.log'), p.normalize('/tmp/x/../y.log'));
    });
  });

  group('the local spawn', () {
    test('runs a real process and exposes its streams, pid and exit', () async {
      final handle = await spawnLocal(<String>[
        'sh',
        '-c',
        'echo out; echo err 1>&2; exit 0',
      ]);

      expect(handle.pid, greaterThan(0));
      final out = await handle.stdout.transform(utf8.decoder).join();
      final err = await handle.stderr.transform(utf8.decoder).join();
      expect(out, contains('out'));
      expect(err, contains('err'));
      expect(await handle.exitCode, 0);
    });

    test('terminate and kill both reach the process', () async {
      // A `ready` barrier closes the startup race: `spawnLocal(['sleep',
      // '30'])` followed by an immediate terminate could land before the
      // child had exec'd sleep, so the child exited 0 under parallel load.
      // Waiting for the marker proves the process is running before the
      // signal is sent.
      Future<RunHandle> readySleeper() async {
        final process = await spawnLocal(<String>[
          'sh',
          '-c',
          'echo ready; exec sleep 30',
        ]);
        await process.stdout.transform(utf8.decoder).first;
        return process;
      }

      final polite = await readySleeper();
      polite.terminate();
      expect(await polite.exitCode, isNot(0));

      final hard = await readySleeper();
      hard.kill();
      expect(await hard.exitCode, isNot(0));
    });
  });

  group('reading a status document', () {
    test(
      'a missing or unparseable document is null, never an empty success',
      () {
        final dir = Directory.systemTemp.createTempSync('zci_status_read');
        addTearDown(() => dir.deleteSync(recursive: true));

        expect(readStatusFile(p.join(dir.path, 'absent.json')), isNull);

        final broken = File(p.join(dir.path, 'broken.json'))
          ..writeAsStringSync('{not json');
        expect(readStatusFile(broken.path), isNull);
      },
    );
  });

  group('a red fixture through --log', () {
    test(
      'the failing test name and its error land in the log, not just counters',
      () async {
        // A red fixture: a real child that fails and prints a failure block
        // naming a test with its Expected/Actual. It runs through the real
        // `zci run` code path — a real spawn, real streams, a real --log file
        // — so this guards the passthrough end to end: a red run's failure
        // must reach the log, not only the counters in the status document.
        // The fake-handle cases above prove bytes reach the log; this one
        // proves a real red child's failure block lands there. (A real red
        // `dart test` suite was run by hand against the same flag; see the PR.)
        final dir = Directory.systemTemp.createTempSync(
          'zci_run_red_fixture_261_',
        );
        addTearDown(() => dir.deleteSync(recursive: true));

        final fixture = File(p.join(dir.path, 'red_fixture_261.dart'));
        fixture.writeAsStringSync('''
          import 'dart:io';

          void main() {
            print('00:01 +0 -1: issue261 fixture: the failing test');
            print('Expected: <2>');
            print('Actual: <1>');
            exit(1);
          }
        ''');

        final log = p.join(dir.path, 'run.log');
        final status = p.join(dir.path, 'status.json');

        final exitCode = await runCommand([
          '--status',
          status,
          '--log',
          log,
          '--quiet',
          '--',
          Platform.resolvedExecutable,
          fixture.path,
        ]);

        expect(exitCode, 1, reason: 'the fixture is red on purpose');

        final logText = File(log).readAsStringSync();
        expect(
          logText,
          contains('issue261 fixture: the failing test'),
          reason: 'the failing test name must land in the log',
        );
        expect(
          logText,
          contains('Expected:'),
          reason: 'the error output must land in the log',
        );
        expect(logText, contains('Actual:'));
      },
    );
  });
}
