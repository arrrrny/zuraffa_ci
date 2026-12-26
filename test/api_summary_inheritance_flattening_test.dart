// Regression test for api_summary flattening of inherited members.
//
// Before the fix, api_summary listed only a class's directly-declared members:
// members carried by a superclass, a mixin, or an implemented interface were
// emitted as separate declarations and never flattened onto the declaring
// class. The fixture below mixes all three carrying mechanisms (plus a generic
// mixin, to cover type substitution) and asserts the declaring class reports
// the full flattened set, with dart:core Object members and private members
// excluded and own overrides de-duplicated.

import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/api_summary.dart';

// The fixture package source, written to a temp dir and summarized.
const String _fixtureLib = """
class Base {
  void baseMethod() {}
  int baseField = 0;
}

mixin MixA {
  void mixAMethod() {}
  String mixAField = '';
  void _mixAPrivate() {}
}

mixin MixB<T> {
  T mixBGeneric() => throw UnimplementedError();
  void useMixB(T value) {}
}

abstract interface class Iface {
  void ifaceMethod();
  int get ifaceGetter;
}

class Adopter extends Base with MixA, MixB<String> implements Iface {
  void ownMethod() {}

  @override
  void mixAMethod() {}

  @override
  void ifaceMethod() {}

  @override
  int ifaceGetter = 0;

  void _privateHelper() {}
}

// Accessor-kind collisions: the class declares one kind under a name the other
// kind carries from a mixin. The naive name-based dedup must not drop the
// inherited accessor of the other kind.
mixin SetterKind {
  set foo(String value) {}
}

class GetterDeclarer with SetterKind {
  int get foo => 2;
}

mixin GetterKind {
  int get baz => 1;
}

class SetterDeclarer with GetterKind {
  set baz(int value) {}
}
""";

const String _fixturePubspec = """
name: flatten_fixture
description: flattening regression fixture
publish_to: none
environment:
  sdk: ^3.14.0
""";

/// Writes the fixture to a temporary package and returns its api_summary text.
Future<String> summarizeFixture() async {
  final dir = await Directory.systemTemp.createTemp('api_summary_flatten_');
  try {
    await File('${dir.path}/pubspec.yaml').writeAsString(_fixturePubspec);
    await Directory('${dir.path}/lib').create(recursive: true);
    await File('${dir.path}/lib/flatten_fixture.dart')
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

/// The indented member block of a top-level class in the text summary.
String classBlock(String text, String className) {
  final lines = text.split('\n');
  final start = lines.indexWhere((l) => l.startsWith('  $className (class'));
  if (start < 0) return '';
  final buf = <String>[];
  for (var i = start + 1; i < lines.length; i++) {
    final l = lines[i];
    if (RegExp(r'^  [A-Za-z_][A-Za-z0-9_]* \(').hasMatch(l)) break;
    buf.add(l);
  }
  return buf.join('\n');
}

void main() {
  late final String text;
  late final String adopter;
  late final String getterDeclarer;
  late final String setterDeclarer;

  setUpAll(() async {
    text = await summarizeFixture();
    adopter = classBlock(text, 'Adopter');
    getterDeclarer = classBlock(text, 'GetterDeclarer');
    setterDeclarer = classBlock(text, 'SetterDeclarer');
  });

  group('flattening inherited members onto the declaring class', () {
    test('superclass members are flattened (Base)', () {
      expect(adopter, contains('baseMethod'));
      expect(adopter, contains('baseField'));
    });

    test('mixin members are flattened (MixA, MixB)', () {
      expect(adopter, contains('mixAMethod'));
      expect(adopter, contains('mixAField'));
      expect(adopter, contains('mixBGeneric'));
      expect(adopter, contains('useMixB'));
    });

    test('generic mixin type arguments are substituted (MixB<String>)', () {
      // T substituted with String, not left as the mixin's type parameter.
      expect(adopter, contains('mixBGeneric (method: String Function())'));
      expect(adopter, contains('useMixB (method: void Function(String)'));
    });

    test(
      'interface members are flattened and own overrides are de-duplicated',
      () {
        expect(adopter, contains('ifaceMethod'));
        expect(adopter, contains('ifaceGetter'));
        final mixAMethodLines = adopter
            .split('\n')
            .where((l) => l.trim().startsWith('mixAMethod ('))
            .length;
        final ifaceMethodLines = adopter
            .split('\n')
            .where((l) => l.trim().startsWith('ifaceMethod ('))
            .length;
        expect(
          mixAMethodLines,
          1,
          reason: 'mixAMethod declared in Adopter must not be doubled by MixA',
        );
        expect(
          ifaceMethodLines,
          1,
          reason:
              'ifaceMethod declared in Adopter must not be doubled by Iface',
        );
      },
    );

    test('dart:core Object members are not surfaced as inherited', () {
      for (final objectMember in [
        'toString',
        'hashCode',
        'noSuchMethod',
        'runtimeType',
      ]) {
        expect(
          adopter.contains(objectMember),
          isFalse,
          reason: 'Object.$objectMember must not be flattened in',
        );
      }
      expect(adopter.contains('== '), isFalse);
    });

    test('private members are not flattened in', () {
      expect(adopter.contains('_mixAPrivate'), isFalse);
      expect(adopter.contains('_privateHelper'), isFalse);
    });

    test('own members are still present', () {
      expect(adopter, contains('ownMethod'));
    });
  });

  group('accessor-kind collisions are not dropped', () {
    test('own getter does not drop an inherited setter of the other kind', () {
      expect(getterDeclarer, contains('foo (getter: int)'));
      expect(getterDeclarer, contains('foo= (setter: String)'));
      final getterLines = getterDeclarer
          .split('\n')
          .where((l) => l.trim().startsWith('foo ('))
          .length;
      final setterLines = getterDeclarer
          .split('\n')
          .where((l) => l.trim().startsWith('foo= ('))
          .length;
      expect(getterLines, 1, reason: 'own getter foo must not be doubled');
      expect(setterLines, 1, reason: 'inherited setter foo= must appear once');
    });

    test('own setter does not drop an inherited getter of the other kind', () {
      expect(setterDeclarer, contains('baz= (setter: int)'));
      expect(setterDeclarer, contains('baz (getter: int)'));
      final setterLines = setterDeclarer
          .split('\n')
          .where((l) => l.trim().startsWith('baz= ('))
          .length;
      final getterLines = setterDeclarer
          .split('\n')
          .where((l) => l.trim().startsWith('baz ('))
          .length;
      expect(setterLines, 1, reason: 'own setter baz= must not be doubled');
      expect(getterLines, 1, reason: 'inherited getter baz must appear once');
    });
  });
}
