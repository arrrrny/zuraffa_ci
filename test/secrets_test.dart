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

    test('an unparseable LOCAL_CI_SECRETS is ignored, not fatal', () {
      expect(
        resolveSecrets(<String, String>{'LOCAL_CI_SECRETS': '{not json'}),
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

      expect(
        masker.mask('saw first-line and second-line'),
        'saw *** and ***',
      );
    });

    test('short values are not masked: a 3-char secret would hide too much',
        () {
      final masker = SecretMasker(<String>['abc', '']);

      expect(masker.hasSecrets, isFalse);
      expect(masker.mask('abc stays'), 'abc stays');
    });

    test('the longest needle wins so overlapping secrets fully mask', () {
      final masker = SecretMasker(<String>['abcde', 'abc']);

      expect(masker.mask('x abcde y'), 'x *** y');
    });

    test('a short line of a multi-line secret is not a needle', () {
      final masker = SecretMasker(<String>['ab\nlong-enough-line']);

      expect(masker.needles, isNot(contains('ab')));
      expect(
        masker.mask('ab stays, long-enough-line goes'),
        'ab stays, *** goes',
      );
    });

    test('empty lines of a multi-line secret are not needles', () {
      final masker = SecretMasker(<String>['first\n\nsecond']);

      expect(masker.mask('first second'), '*** ***');
    });
  });
}
