import 'package:test/test.dart';
import 'package:zuraffa_ci/src/paths.dart';

void main() {
  group('inside', () {
    test('accepts the root itself', () {
      expect(inside('/a/b', '/a/b'), isTrue);
    });

    test('accepts a descendant', () {
      expect(inside('/a/b', '/a/b/c/d.dart'), isTrue);
    });

    test('rejects a sibling and a parent', () {
      expect(inside('/a/b', '/a/bc'), isFalse);
      expect(inside('/a/b', '/a'), isFalse);
    });

    test('normalises before comparing', () {
      expect(inside('/a/b/', '/a/b/../b/c'), isTrue);
      expect(inside('/a/b', '/a/b/../c'), isFalse);
    });
  });
}
