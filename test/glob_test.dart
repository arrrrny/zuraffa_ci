import 'package:test/test.dart';
import 'package:zuraffa_ci/src/glob.dart';

void main() {
  group('globToRegExp', () {
    test('is anchored at both ends', () {
      expect(globToRegExp('a').hasMatch('a'), isTrue);
      expect(globToRegExp('a').hasMatch('ab'), isFalse);
      expect(globToRegExp('a').hasMatch('ba'), isFalse);
    });

    test('* stays inside one path segment', () {
      expect(globToRegExp('a/*').hasMatch('a/b'), isTrue);
      expect(globToRegExp('a/*').hasMatch('a/b/c'), isFalse);
      expect(globToRegExp('a/*').hasMatch('a/'), isTrue);
    });

    test('? is exactly one character and never a slash', () {
      expect(globToRegExp('a/?').hasMatch('a/x'), isTrue);
      expect(globToRegExp('a/?').hasMatch('a//'), isFalse);
      expect(globToRegExp('a/?').hasMatch('a/xy'), isFalse);
      expect(globToRegExp('a/?').hasMatch('a/x/y'), isFalse);
    });

    test('** crosses every segment', () {
      expect(globToRegExp('a/**').hasMatch('a/b/c/d'), isTrue);
      expect(globToRegExp('ab**c').hasMatch('abXYZc'), isTrue);
    });

    test('**/ also matches zero directories', () {
      // The standard glob reading, and the one the coverage exemption
      // `src/**/*.g.dart` needs: `src/a.g.dart` is in the tree.
      expect(globToRegExp('src/**/*.dart').hasMatch('src/a.dart'), isTrue);
      expect(
        globToRegExp('src/**/*.dart').hasMatch('src/deep/nested/a.dart'),
        isTrue,
      );
      expect(globToRegExp('src/**/*.dart').hasMatch('src/a.txt'), isFalse);
    });

    test('regex metacharacters in the pattern are literal', () {
      final pattern = globToRegExp('a.b+c(d)');
      expect(pattern.hasMatch('a.b+c(d)'), isTrue);
      expect(pattern.hasMatch('axb+c(d)'), isFalse);
    });

    test('an empty pattern matches only the empty string', () {
      expect(globToRegExp('').hasMatch(''), isTrue);
      expect(globToRegExp('').hasMatch('a'), isFalse);
    });
  });

  group('matchesGlob', () {
    test('is globToRegExp applied to the value', () {
      expect(matchesGlob('packages/*', 'packages/ui'), isTrue);
      expect(matchesGlob('packages/*', 'packages/ui/kit'), isFalse);
      expect(matchesGlob('**/pubspec.lock', 'pubspec.lock'), isTrue);
      expect(matchesGlob('core', 'core_extra'), isFalse);
    });
  });
}
