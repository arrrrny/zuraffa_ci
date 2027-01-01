import 'package:test/test.dart';
import 'package:zuraffa_ci/src/proof/exit_protocol.dart';

void main() {
  group('ExitProtocol', () {
    test('the protocol names map one-to-one onto the pinned codes', () {
      expect(ExitProtocol.names, <int, String>{
        0: 'pass',
        1: 'fail',
        3: 'skew',
        4: 'conflict',
      });
      // Code 2 is the usage-error code of the CLI wrapper, not a zfa verdict,
      // so it is deliberately outside the ratified set.
      expect(ExitProtocol.names, isNot(contains(2)));
    });

    test('name returns unknown outside the pinned set', () {
      for (final code in <int>[-1, 2, 5, 127, 130]) {
        expect(ExitProtocol.name(code), 'unknown', reason: 'exit $code');
      }
    });

    test('failsJob is true for every code but pass', () {
      expect(ExitProtocol.failsJob(ExitProtocol.pass), isFalse);
      for (final code in <int>[
        ExitProtocol.fail,
        ExitProtocol.skew,
        ExitProtocol.conflict,
        -1,
        2,
        127,
        130,
      ]) {
        expect(ExitProtocol.failsJob(code), isTrue, reason: 'exit $code');
      }
    });
  });
}
