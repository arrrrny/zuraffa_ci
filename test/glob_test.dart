import 'package:test/test.dart';
import 'package:zuraffa_ci/src/glob.dart';

void main() {
  test('a star does not cross a slash, a double star does', () {
    expect(matchesGlob('packages/*', 'packages/ui'), isTrue);
    expect(matchesGlob('packages/*', 'packages/ui/kit'), isFalse);
    expect(matchesGlob('packages/**', 'packages/ui/kit'), isTrue);
  });

  test('a leading double star may match no directory at all', () {
    // GitHub's minimatch shape: `**/pubspec.lock` matches the root file too.
    expect(matchesGlob('**/pubspec.lock', 'pubspec.lock'), isTrue);
    expect(matchesGlob('**/pubspec.lock', 'sub/pubspec.lock'), isTrue);
    expect(matchesGlob('a/**/b', 'a/b'), isTrue);
    expect(matchesGlob('a/**/b', 'a/x/y/b'), isTrue);
  });

  test('a question mark matches one non-slash character', () {
    expect(matchesGlob('ui?kit', 'ui_kit'), isTrue);
    expect(matchesGlob('ui?kit', 'ui/kit'), isFalse);
  });

  test('the pattern is anchored at both ends', () {
    expect(matchesGlob('core', 'core_extra'), isFalse);
    expect(matchesGlob('core', 'xcore'), isFalse);
  });

  test('regex metacharacters in the pattern are literal', () {
    expect(matchesGlob('a.b', 'a.b'), isTrue);
    expect(matchesGlob('a.b', 'axb'), isFalse);
    expect(matchesGlob('(x)', '(x)'), isTrue);
  });
}
