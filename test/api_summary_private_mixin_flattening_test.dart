// Regression test for api_summary flattening of public members carried by
// private (_*) same-library mixins, and for keeping private mixin names out
// of the emitted summary.
//
// Before the fix, api_summary flattened the members a private mixin carries
// (so the member list was complete) but still leaked the private mixin names
// as `(non-public)` declarations and in the public class's heritage clause
// (`class X with _OpsA, _OpsB`). That made the mixed-in class's summary
// differ from an equivalent single-class summary and leaked private names.
//
// The fixture below mixes a public class in via two private mixins and
// declares an equivalent single class with the same members directly. After
// the fix the two class summaries must be identical (modulo the class name)
// and the private mixin names must not appear anywhere.

import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/api_summary.dart';

// The fixture package source, written to a temp dir and summarized.
const String _fixtureLib = """
abstract interface class WebViewPlatformPort {
  void portMethod();
  int get portGetter;
}

// Two private mixins carrying public methods, getters, setters and private
// helpers, plus a private generic mixin to cover type substitution.
mixin _OpsA {
  void opsAMethod() {}
  String opsAField = '';
  void _opsAPrivate() {}
}

mixin _OpsB {
  void opsBMethod() {}
  set opsBSetter(int value) {}
  int get opsBGetter => 1;
  void _opsBPrivate() {}
}

mixin _OpsGeneric<T> {
  T genericMethod() => throw UnimplementedError();
  void consumeGeneric(T value) {}
  T get genericGetter => throw UnimplementedError();
}

// Public class mixing the interface in via private mixins.
class HostMixed with _OpsA, _OpsB, _OpsGeneric<String>
    implements WebViewPlatformPort {
  void ownMethod() {}

  @override
  void portMethod() {}

  @override
  int get portGetter => 0;

  void _privateHelper() {}
}

// Equivalent single class: the same public members declared directly, no
// mixins. Its summary is the "pre-extraction" reference.
class HostSingle implements WebViewPlatformPort {
  void ownMethod() {}

  void opsAMethod() {}

  String opsAField = '';

  void opsBMethod() {}

  set opsBSetter(int value) {}

  int get opsBGetter => 1;

  String genericMethod() => '';

  void consumeGeneric(String value) {}

  String get genericGetter => '';

  @override
  void portMethod() {}

  @override
  int get portGetter => 0;

  void _privateHelper() {}
}
""";

const String _fixturePubspec = """
name: private_mixin_fixture
description: private mixin flattening regression fixture
publish_to: none
environment:
  sdk: ^3.14.0
""";

/// Writes the fixture to a temporary package and returns its api_summary text.
Future<String> summarizeFixture() async {
  final dir = await Directory.systemTemp.createTemp('api_summary_pmixin_');
  try {
    await File('${dir.path}/pubspec.yaml').writeAsString(_fixturePubspec);
    await Directory('${dir.path}/lib').create(recursive: true);
    await File('${dir.path}/lib/private_mixin_fixture.dart')
        .writeAsString(_fixtureLib);
    final pubGet = await Process.run('dart', [
      'pub',
      'get',
    ], workingDirectory: dir.path);
    if (pubGet.exitCode != 0) {
      throw StateError('fixture pub get failed: ${pubGet.stderr}');
    }
    final summary = await apiSummary(dir.path);
    return ApiSummaryFormat.text.format(summary);
  } finally {
    await dir.delete(recursive: true);
  }
}

/// The indented member block (header line included) of a top-level class.
String classBlock(String text, String className) {
  final lines = text.split('\n');
  final start = lines.indexWhere((l) => l.startsWith('  $className ('));
  if (start < 0) return '';
  final buf = <String>[lines[start]];
  for (var i = start + 1; i < lines.length; i++) {
    final l = lines[i];
    if (RegExp(r'^  [A-Za-z_][A-Za-z0-9_]* \(').hasMatch(l)) break;
    buf.add(l);
  }
  return buf.join('\n');
}

/// The mixed-in class block with its class name normalized to `Host`, so it
/// can be compared against the single-class block whose name is `HostSingle`.
String normalizedBlock(String text, String className, String other) =>
    classBlock(
      text,
      className,
    ).replaceAll(className, 'Host').replaceAll(other, 'Host');

/// The indented member lines (everything after the header line) of a class
/// block, with the class name normalized away.
List<String> memberLines(String block) {
  final lines = block.split('\n');
  return lines
      .skip(1)
      .map(
        (l) =>
            l.replaceAll('HostMixed', 'Host').replaceAll('HostSingle', 'Host'),
      )
      .toList();
}

void main() {
  late final String text;
  late final String mixed;
  late final String single;

  setUpAll(() async {
    text = await summarizeFixture();
    mixed = classBlock(text, 'HostMixed');
    single = classBlock(text, 'HostSingle');
  });

  group('public members carried by private mixins are flattened', () {
    test('methods are flattened (opsAMethod, opsBMethod, genericMethod)', () {
      expect(mixed, contains('opsAMethod (method: void Function())'));
      expect(mixed, contains('opsBMethod (method: void Function())'));
      expect(mixed, contains('genericMethod (method: String Function())'));
    });

    test('getters are flattened (opsAField, opsBGetter, genericGetter)', () {
      expect(mixed, contains('opsAField (getter: String)'));
      expect(mixed, contains('opsBGetter (getter: int)'));
      expect(mixed, contains('genericGetter (getter: String)'));
    });

    test('setters are flattened (opsAField=, opsBSetter=)', () {
      expect(mixed, contains('opsAField= (setter: String)'));
      expect(mixed, contains('opsBSetter= (setter: int)'));
    });

    test('generic private mixin type arguments are substituted', () {
      expect(mixed, contains('consumeGeneric (method: void Function(String)'));
    });

    test('own and interface members are still present', () {
      expect(mixed, contains('ownMethod (method: void Function())'));
      expect(mixed, contains('portMethod (method: void Function())'));
      expect(mixed, contains('portGetter (getter: int)'));
    });
  });

  group('private mixin names and private members never leak', () {
    test('private mixin names are absent from the summary', () {
      expect(text, isNot(contains('_OpsA')));
      expect(text, isNot(contains('_OpsB')));
      expect(text, isNot(contains('_OpsGeneric')));
    });

    test('private mixin members are absent from the summary', () {
      expect(text, isNot(contains('_opsAPrivate')));
      expect(text, isNot(contains('_opsBPrivate')));
      expect(text, isNot(contains('_privateHelper')));
    });

    test('no non-public mixin entries are emitted', () {
      expect(text, isNot(contains('(non-public)')));
    });
  });

  group('mixed-in summary matches the single-class summary', () {
    test('the class blocks are identical modulo the class name', () {
      expect(
        normalizedBlock(text, 'HostMixed', 'HostSingle'),
        normalizedBlock(text, 'HostSingle', 'HostSingle'),
        reason:
            'the mixed-in class must summarize identically to the equivalent '
            'single class once private mixin names are hidden',
      );
    });

    test('members are present exactly once (no doubling, no drops)', () {
      // Compare the member lines (excluding headers) of the mixed-in and
      // single-class blocks: a mixin member must not be doubled by an own
      // override, and none may be dropped.
      expect(
        memberLines(mixed),
        memberLines(single),
        reason:
            'mixed-in member lines must equal the single-class member lines',
      );
    });
  });
}
