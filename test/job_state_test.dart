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

    test('a heredoc after another line resumes after its delimiter', () {
      expect(
        parseKeyValues('A=1\nB<<EOF\nline 1\nline 2\nEOF\nC=2\n'),
        <String, String>{'A': '1', 'B': 'line 1\nline 2', 'C': '2'},
      );
    });

    test('ignores a line with no key before the equals sign', () {
      expect(parseKeyValues('=no key\nA=1\n'), <String, String>{'A': '1'});
    });

    test('a heredoc key may use any identifier character', () {
      for (final key in <String>['B1', 'b1', 'aB', 'ab', 'a1', 'A_9', '_x']) {
        expect(parseKeyValues('$key<<EOF\nv\nEOF\n'), <String, String>{
          key: 'v',
        }, reason: 'key $key');
      }
    });

    test('a heredoc key may use a hyphen', () {
      expect(parseKeyValues('my-key<<EOF\nhello\nEOF'), <String, String>{
        'my-key': 'hello',
      });
    });

    test('a hyphenated heredoc key parses with the value verbatim', () {
      expect(
        parseKeyValues('build-id<<DELIM\nsha-abc\nDELIM\n'),
        <String, String>{'build-id': 'sha-abc'},
      );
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

    test(
      'rounds the total before splitting minutes: 119.6 is 2m0s not 1m60s',
      () {
        expect(formatStepDuration(1.25), '1.3s');
        expect(formatStepDuration(65), '1m5s');
        expect(formatStepDuration(119.6), '2m0s');
        expect(formatStepDuration(120), '2m0s');
      },
    );
  });
}
