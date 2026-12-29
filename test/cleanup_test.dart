import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';

void main() {
  test('callbacks run newest first', () async {
    final registry = CleanupRegistry();
    final order = <String>[];
    registry.register(() => order.add('first'));
    registry.register(() => order.add('second'));

    await registry.runCleanup();

    expect(order, <String>['second', 'first']);
  });

  test('an asynchronous callback is awaited before cleanup returns', () async {
    final registry = CleanupRegistry();
    var done = false;
    registry.register(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      done = true;
    });

    await registry.runCleanup();

    expect(done, isTrue);
  });

  test('a failing callback does not stop the rest', () async {
    final registry = CleanupRegistry();
    final ran = <String>[];
    registry.register(() => ran.add('older'));
    registry.register(() => throw StateError('locked'));
    registry.register(() => ran.add('newer'));

    await registry.runCleanup();

    expect(ran, <String>['newer', 'older']);
  });

  test('unregister removes only that callback', () async {
    final registry = CleanupRegistry();
    final ran = <String>[];
    void keep() => ran.add('keep');
    void drop() => ran.add('drop');
    registry
      ..register(keep)
      ..register(drop)
      ..unregister(drop);

    await registry.runCleanup();

    expect(ran, <String>['keep']);
  });

  test('a callback runs once: the list is cleared after cleanup', () async {
    final registry = CleanupRegistry();
    var runs = 0;
    registry.register(() => runs++);

    await registry.runCleanup();
    await registry.runCleanup();

    expect(runs, 1);
    expect(registry.hasCallbacks, isFalse);
  });

  test('installing twice keeps one handler pair', () async {
    // SIGINT is delivered in a child process: inside the test process it also
    // reaches the test runner, which tears the test down. One handler pair
    // counts a single SIGINT once; two pairs would print aborts=2.
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'test/fixtures/cleanup_signal_probe.dart',
    ]);

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('first=1'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'an abort disposes the handlers it ran, so a reinstall takes effect',
    () async {
      final result = await Process.run(Platform.resolvedExecutable, <String>[
        'run',
        'test/fixtures/cleanup_signal_probe.dart',
      ]);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('second=1'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('an abort is told the conventional 128 + signal code', () async {
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'test/fixtures/cleanup_signal_probe.dart',
    ]);

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('codes=130'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the default abort exits with the signal code', () async {
    Future<int> exitCode(String signal) async {
      final result = await Process.run(Platform.resolvedExecutable, <String>[
        'run',
        'test/fixtures/cleanup_signal_probe.dart',
        'exit',
        signal,
      ]);
      expect(result.stdout, isNot(contains('still alive')));
      return result.exitCode;
    }

    expect(await exitCode('sigint'), 130);
    if (Platform.isWindows) {
      // SIGTERM cannot be watched on Windows, so there is no handler to
      // observe there: inconclusive on that platform, covered where the
      // signal exists.
      return;
    }
    expect(await exitCode('sigterm'), 143);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a second signal during async cleanup does not abort early: onAbort fires once, after cleanup', () async {
    // Signals must reach a process of their own (a SIGINT in-process would
    // tear down the test runner), so the child program is generated here and
    // run next to this package's config, keeping the change to this file.
    final dir = await Directory.systemTemp.createTemp('zuraffa_ci_reent_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final fixture = File('${dir.path}/reentrant_probe.dart');
    await fixture.writeAsString(_reentrantProbeSource);

    final process = await Process.start(Platform.resolvedExecutable, [
      '--packages=.dart_tool/package_config.json',
      fixture.path,
    ]);
    final lines = <String>[];
    final errLines = <String>[];
    final stdoutSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(errLines.add);

    // The child installs its handlers, then announces ready: never signal it
    // before it is listening, or the default action kills it silently.
    await _waitForLine(
      lines,
      'ready',
      const Duration(seconds: 10),
      diagnostics: errLines,
    );

    // First signal: the abort starts and blocks in the gated cleanup.
    process.kill(ProcessSignal.sigint);
    await _waitForLine(
      lines,
      'blocked',
      const Duration(seconds: 10),
      diagnostics: errLines,
    );

    // Second signal while the first abort is still awaiting cleanup: it must
    // not run onAbort/exit early.
    // SIGTERM has no handler on Windows (the SignalException from
    // sigterm.watch() is swallowed), so the re-entrancy window is only
    // observable where that signal exists — guarded the same way as the
    // sibling test above; the single-abort path still runs there.
    if (!Platform.isWindows) {
      process.kill(ProcessSignal.sigterm);
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }

    // Release the gate: the first cleanup finishes, then onAbort runs once.
    try {
      process.stdin.write('release\n');
      unawaited(process.stdin.close());
    } catch (_) {
      // The child may already be gone: the bug exits it on the second signal.
    }

    String buildLog() => <String>[
      ...lines,
      if (errLines.isNotEmpty) ...['-- stderr --', ...errLines],
    ].join('\n');

    final exitCode = await process.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () =>
          throw StateError('child did not exit within 20s; log:\n$buildLog()'),
    );
    // Settle so the stdout listener delivers the final lines; the subscription
    // is cancelled after the delay so an abrupt child exit can't stall it.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await stdoutSub.cancel();

    final log = buildLog();
    final aborts = lines.where((line) => line.startsWith('abort=')).toList();
    expect(exitCode, 130, reason: log);
    expect(aborts, <String>['abort=130'], reason: log);
    expect(
      lines.indexOf('callback-done'),
      lessThan(lines.indexOf('abort=130')),
      reason: log,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// Child program generated by the re-entrant test above: the cleanup callback
/// blocks on a gate until the parent releases it, which is the window where a
/// second signal must not abort early. Exits with the abort code, like the
/// default handler, so the test can assert the process outcome.
const _reentrantProbeSource = '''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:zuraffa_ci/src/cleanup.dart';

Future<void> main() async {
  final registry = CleanupRegistry();
  final gate = Completer<void>();
  registry.register(() async {
    stdout.writeln('blocked');
    stdout.flush();
    await gate.future;
    stdout.writeln('callback-done');
    stdout.flush();
  });
  registry.installSignalHandlers(
    onAbort: (code) {
      stdout.writeln('abort=\$code');
      stdout.flush();
      exit(code);
    },
  );
  stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
    if (line.trim() == 'release') gate.complete();
  });
  stdout.writeln('ready');
  stdout.flush();
  await gate.future;
  // Safety net only: the fixed code exits 130 from onAbort before this.
  await Future<void>.delayed(const Duration(seconds: 30));
  exit(3);
}
''';

/// Resolves when [line] appears in [lines], failing after [timeout].
Future<void> _waitForLine(
  List<String> lines,
  String line,
  Duration timeout, {
  List<String> diagnostics = const [],
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!lines.contains(line)) {
    if (DateTime.now().isAfter(deadline)) {
      fail(
        'timed out waiting for "$line"; '
        'saw: ${[...lines, ...diagnostics].join(' | ')}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}
