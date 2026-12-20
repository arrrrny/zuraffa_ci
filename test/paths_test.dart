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

  group('pubCacheBin', () {
    test('honors PUB_CACHE over the default location', () {
      expect(
        pubCacheBin(<String, String>{'PUB_CACHE': '/opt/pub'}),
        '/opt/pub/bin',
      );
    });

    test('falls back to \$HOME/.pub-cache', () {
      expect(
        pubCacheBin(<String, String>{'HOME': '/home/agent'}),
        '/home/agent/.pub-cache/bin',
      );
    });

    test('treats an empty PUB_CACHE as unset', () {
      expect(
        pubCacheBin(<String, String>{'PUB_CACHE': '', 'HOME': '/home/agent'}),
        '/home/agent/.pub-cache/bin',
      );
    });

    test('keeps the default relative when HOME is unset', () {
      expect(pubCacheBin(<String, String>{}), '.pub-cache/bin');
    });
  });
}
