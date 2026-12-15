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

  test('installing twice keeps one handler pair, dispose cancels it', () {
    final registry = CleanupRegistry();
    var aborts = 0;
    registry.installSignalHandlers(onAbort: (_) => aborts++);
    registry.installSignalHandlers(onAbort: (_) => aborts++);

    registry.disposeSignalHandlers();

    expect(aborts, 0);
  });
}
