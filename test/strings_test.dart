import 'package:test/test.dart';
import 'package:zuraffa_ci/src/strings.dart';

void main() {
  group('firstLine', () {
    test('returns the first non-empty line, trimmed', () {
      expect(firstLine('  hello  \nsecond'), 'hello');
      expect(firstLine('\n\n  first real  \nnext'), 'first real');
    });

    test('truncates with an ellipsis past the limit', () {
      expect(firstLine('abcdefghij', maxLength: 5), 'abcde…');
      expect(firstLine('abcde', maxLength: 5), 'abcde');
    });

    test('names an empty body instead of returning empty', () {
      expect(firstLine('   \n\n'), 'no body');
      expect(firstLine('   \n\n', empty: 'none'), 'none');
    });
  });

  group('splitAll', () {
    test('flattens repeatable comma-separated values', () {
      expect(splitAll(<String>['a,b', 'c']), <String>{'a', 'b', 'c'});
    });

    test('drops blank entries and trims the rest', () {
      expect(splitAll(<String>[' a , ,b ', '']), <String>{'a', 'b'});
    });

    test('an empty list is an empty set', () {
      expect(splitAll(const <String>[]), isEmpty);
    });
  });
}
