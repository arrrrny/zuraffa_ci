import 'package:test/test.dart';
import 'package:zuraffa_ci/src/sha256.dart';

void main() {
  test('the empty message is the published digest', () {
    expect(
      sha256Hex(const <int>[]),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
  });

  test('the "abc" vector matches FIPS 180-2', () {
    expect(
      sha256Hex('abc'.codeUnits),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
  });

  test('a message spanning two blocks matches the published vector', () {
    expect(
      sha256Hex(
        'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'.codeUnits,
      ),
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
    );
  });

  test('padding boundaries: 55, 56 and 64 bytes all hash differently', () {
    final digests = <String>{
      for (final length in <int>[55, 56, 63, 64, 65])
        sha256Hex(List<int>.filled(length, 97)),
    };
    expect(digests, hasLength(5));
  });

  test('a multi-block message is the same on every run', () {
    final message = List<int>.generate(200, (index) => index % 256);
    expect(sha256Hex(message), sha256Hex(message));
  });
}
