import 'dart:convert';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/secrets.dart';

void main() {
  group('resolveSecrets', () {
    test('reads LOCAL_CI_SECRET_<NAME> from the environment', () {
      final secrets = resolveSecrets(<String, String>{
        'LOCAL_CI_SECRET_GH_TOKEN': 'ghp_example',
        'LOCAL_CI_SECRET_PUB_TOKEN': 'pub_example',
        'UNRELATED': 'ignored',
      });

      expect(secrets, <String, String>{
        'GH_TOKEN': 'ghp_example',
        'PUB_TOKEN': 'pub_example',
      });
    });

    test('reads LOCAL_CI_SECRETS as a JSON map', () {
      final secrets = resolveSecrets(<String, String>{
        'LOCAL_CI_SECRETS': jsonEncode(<String, String>{
          'GH_TOKEN': 'from-json',
          'DEPLOY_KEY': 'deploy',
        }),
      });

      expect(secrets['GH_TOKEN'], 'from-json');
      expect(secrets['DEPLOY_KEY'], 'deploy');
    });

    test('a LOCAL_CI_SECRET_ variable wins over the JSON map', () {
      final secrets = resolveSecrets(<String, String>{
        'LOCAL_CI_SECRETS': jsonEncode(<String, String>{'GH_TOKEN': 'json'}),
        'LOCAL_CI_SECRET_GH_TOKEN': 'direct',
      });

      expect(secrets['GH_TOKEN'], 'direct');
    });

    test('a malformed LOCAL_CI_SECRETS throws FormatException', () {
      expect(
        () => resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '{not json'}),
        throwsA(isA<FormatException>()),
      );
    });

    test('a non-object LOCAL_CI_SECRETS throws FormatException', () {
      expect(
        () => resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '["a"]'}),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '"x"'}),
        throwsA(isA<FormatException>()),
      );
    });

    test('an absent or empty LOCAL_CI_SECRETS resolves to nothing', () {
      expect(resolveSecrets(<String, String>{'PATH': '/bin'}), isEmpty);
      expect(
        resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '{}'}),
        isEmpty,
      );
      expect(
        resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '   '}),
        isEmpty,
      );
    });
  });

  group('SecretMasker', () {
    test('masks the raw value', () {
      final masker = SecretMasker(<String>['super-secret']);

      expect(masker.mask('token=super-secret done'), 'token=*** done');
    });

    test('masks the base64 and URL-encoded representations', () {
      const secret = 'multi line/secret';
      final masker = SecretMasker(<String>[secret]);

      for (final representation in <String>[
        base64.encode(utf8.encode(secret)),
        Uri.encodeComponent(secret),
      ]) {
        expect(
          masker.mask('value $representation end'),
          'value *** end',
          reason: '$representation must be masked too',
        );
      }
    });

    test('masks each non-empty line of a multi-line secret', () {
      final masker = SecretMasker(<String>['first-line\nsecond-line']);

      expect(masker.mask('saw first-line and second-line'), 'saw *** and ***');
    });

    test(
      'short values are not masked: a 3-char secret would hide too much',
      () {
        final masker = SecretMasker(<String>['abc', '']);

        expect(masker.hasSecrets, isFalse);
        expect(masker.mask('abc stays'), 'abc stays');
      },
    );

    test('the longest needle wins so overlapping secrets fully mask', () {
      final masker = SecretMasker(<String>['abcde', 'abc']);

      expect(masker.mask('x abcde y'), 'x *** y');
    });

    test('a short line of a multi-line secret is not masked', () {
      final masker = SecretMasker(<String>['ab\nlong-enough-line']);

      // `ab` cannot reconstruct the key, and masking every occurrence of it
      // would mangle unrelated output (`about` -> `***out`).
      expect(masker.needles, isNot(contains('ab')));
      expect(
        masker.mask('ab goes, long-enough-line goes'),
        'ab goes, *** goes',
      );
    });

    test('a line of a multi-line secret at the 4-char floor is kept', () {
      final masker = SecretMasker(<String>['abcd\nlong-enough-line']);

      expect(masker.needles, contains('abcd'));
      expect(masker.mask('x abcd y'), 'x *** y');
    });

    test('empty lines of a multi-line secret are not needles', () {
      final masker = SecretMasker(<String>['first\n\nsecond']);

      expect(masker.mask('first second'), '*** ***');
    });

    test('a needle exactly at the 4-char floor is kept', () {
      // `abcd` is its own raw shape at exactly four characters: a `>` floor
      // would drop it and leak the value.
      final masker = SecretMasker(<String>['abcd']);

      expect(masker.mask('x abcd y'), 'x *** y');
    });

    test('a padded secret below the floor is not masked', () {
      // The floor is on the secret itself, not its padded length: four
      // spaces around `a` cannot reconstruct the value, and masking every
      // occurrence of a whitespace-run shape would mangle unrelated text.
      final masker = SecretMasker(<String>['   a']);

      expect(masker.hasSecrets, isFalse);
      expect(masker.mask('hello    a world'), 'hello    a world');
    });
  });

  group('resolveSecrets prefix', () {
    test('a key that does not carry a name is ignored', () {
      // The bare prefix is not a name, and a longer unrelated key is not one
      // either: `startsWith` and `length` must both hold.
      expect(
        resolveSecrets(<String, String>{
          'LOCAL_CI_SECRET_': 'bare-prefix',
          'OTHER_LONG_KEY': 'not-a-secret',
        }),
        isEmpty,
      );
    });
  });

  group('withoutLocalCiSecrets', () {
    test('drops every secret-carrying variable and keeps the rest', () {
      expect(
        withoutLocalCiSecrets(<String, String>{
          'PATH': '/bin',
          'LOCAL_CI_SECRET_GH_TOKEN': 'ghp_example',
          'LOCAL_CI_SECRETS': '{"TOKEN":"value"}',
          'HOME': '/home/me',
        }),
        <String, String>{'PATH': '/bin', 'HOME': '/home/me'},
      );
    });
  });
}
