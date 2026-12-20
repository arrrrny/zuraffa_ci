import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';

void main() {
  test('callbacks run newest first', () {
    final registry = CleanupRegistry();
    final order = <String>[];
    registry.register(() => order.add('first'));
    registry.register(() => order.add('second'));

    registry.runCleanup();

    expect(order, <String>['second', 'first']);
  });

  test('a failing callback does not stop the rest', () {
    final registry = CleanupRegistry();
    final ran = <String>[];
    registry.register(() => ran.add('older'));
    registry.register(() => throw StateError('locked'));
    registry.register(() => ran.add('newer'));

    registry.runCleanup();

    expect(ran, <String>['newer', 'older']);
  });

  test('unregister removes only that callback', () {
    final registry = CleanupRegistry();
    final ran = <String>[];
    void keep() => ran.add('keep');
    void drop() => ran.add('drop');
    registry
      ..register(keep)
      ..register(drop)
      ..unregister(drop);

    registry.runCleanup();

    expect(ran, <String>['keep']);
  });

  test('a callback runs once: the list is cleared after cleanup', () {
    final registry = CleanupRegistry();
    var runs = 0;
    registry.register(() => runs++);

    registry.runCleanup();
    registry.runCleanup();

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
  });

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
  );

  test('an abort is told the conventional 128 + signal code', () async {
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'run',
      'test/fixtures/cleanup_signal_probe.dart',
    ]);

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('codes=130'));
  });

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
  });
}
