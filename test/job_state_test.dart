import 'package:test/test.dart';
import 'package:zuraffa_ci/src/runner/job_state.dart';

void main() {
  group('parseKeyValues', () {
    test('reads KEY=VALUE lines, keeping the value verbatim', () {
      expect(parseKeyValues('A=1\nB=x=y\n\n'), <String, String>{
        'A': '1',
        'B': 'x=y',
      });
    });

    test('reads the heredoc form to its delimiter', () {
      expect(
        parseKeyValues('A<<EOF\nline 1\nline 2\nEOF\nB=2\n'),
        <String, String>{'A': 'line 1\nline 2', 'B': '2'},
      );
    });

    test('an unterminated heredoc takes the rest of the file', () {
      expect(parseKeyValues('A<<END\ntail\n'), <String, String>{'A': 'tail'});
    });

    test('ignores a line with no key before the equals sign', () {
      expect(parseKeyValues('=no key\nA=1\n'), <String, String>{'A': '1'});
    });
  });

  group('formatStepDuration', () {
    test('names seconds below a minute', () {
      expect(formatStepDuration(1.25), '1.3s');
    });

    test('names whole minutes and their remainder', () {
      expect(formatStepDuration(65), '1m5s');
      expect(formatStepDuration(120), '2m0s');
    });
  });
}
