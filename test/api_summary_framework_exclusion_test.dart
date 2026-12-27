// Regression test for api_summary NOT flattening SDK/Flutter framework members
// (issue #250).
//
// Before the fix, flattening every inherited interface member onto a class pulled
// in SDK/Flutter framework members (Iterable/IterableBase members here, and on a
// real Flutter package the Widget/State/Diagnosticable members such as build,
// createElement, key, debugFillProperties, toString, hashCode, ==). Those are
// framework implementation, not the package's own API, so they must not be
// flattened into the golden. The package's OWN inherited members (a base class
// declared in the package) must still be flattened (issue #238).
//
// The fixture is pure Dart so the test runs on the repo's Dart-only CI; the
// SDK half exercises the same exclusion path the Flutter framework uses.

import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/api_summary.dart';

/// The fixture package source, written to a temp dir and summarized.
const String _fixtureLib = """
import 'dart:collection';

// In-package base (not SDK/framework): its members MUST be flattened onto the
// subclass, preserving issue #238's lossy-inheritance fix.
class OwnBase {
  void ownBaseMethod() {}
  int ownBaseField = 0;
}

// Extends an SDK collection base (dart:collection IterableBase). The SDK members
// (iterator, map, forEach, ...) are SDK/framework implementation and must NOT be
// flattened onto the subclass; the subclass's own member still is.
abstract class SDKList extends IterableBase<int> {
  void ownSdkMethod() {}
}

class ChildOfOwnBase extends OwnBase {}
""";

const String _fixturePubspec = """
name: framework_fixture
description: framework exclusion regression fixture
publish_to: none
environment:
  sdk: ^3.14.0
""";

/// Writes the fixture to a temporary package and returns its api_summary text.
Future<String> summarizeFixture() async {
  final dir = await Directory.systemTemp.createTemp('api_summary_framework_');
  try {
    await File('${dir.path}/pubspec.yaml').writeAsString(_fixturePubspec);
    await Directory('${dir.path}/lib').create(recursive: true);
    await File('${dir.path}/lib/framework_fixture.dart')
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
  late final String sdkList;
  late final String childOfOwnBase;

  setUpAll(() async {
    text = await summarizeFixture();
    sdkList = classBlock(text, 'SDKList');
    childOfOwnBase = classBlock(text, 'ChildOfOwnBase');
  });

  group('SDK/framework inherited members are not flattened (#250)', () {
    test(
      'dart:collection IterableBase members are not flattened onto SDKList',
      () {
        // These are declared in Iterable (dart:core) / IterableBase (dart:collection)
        // — SDK/framework, not the package's own API.
        for (final sdkMember in ['iterator', 'map', 'forEach', 'where']) {
          expect(
            sdkList.contains('$sdkMember ('),
            isFalse,
            reason:
                'SDK/framework member $sdkMember must not be flattened onto '
                'SDKList (issue #250)',
          );
        }
      },
    );

    test('the subclass own member is still reported', () {
      expect(sdkList, contains('ownSdkMethod'));
    });
  });

  group(
    'in-package inherited members are still flattened (#238 preserved)',
    () {
      test('OwnBase members are flattened onto ChildOfOwnBase', () {
        expect(childOfOwnBase, contains('ownBaseMethod'));
        expect(childOfOwnBase, contains('ownBaseField'));
      });
    },
  );

  group('framework library classification (issue #250)', () {
    test('SDK libraries are framework', () {
      for (final uri in [
        Uri.parse('dart:core'),
        Uri.parse('dart:ui'),
        Uri.parse('dart:collection'),
        Uri.parse('dart:async'),
      ]) {
        expect(isFrameworkApiLibrary(uri), isTrue, reason: '$uri');
      }
    });
    test('the Flutter framework is framework', () {
      for (final uri in [
        Uri.parse('package:flutter/widgets.dart'),
        Uri.parse('package:flutter/foundation.dart'),
        Uri.parse('package:flutter/widgets/framework.dart'),
      ]) {
        expect(isFrameworkApiLibrary(uri), isTrue, reason: '$uri');
      }
    });
    test(
      'package and in-package non-framework libraries are not framework',
      () {
        for (final uri in [
          Uri.parse('package:my_pkg/src/x.dart'),
          Uri.parse('package:my_pkg/my_pkg.dart'),
          Uri.parse('package:zuraffa_core/src/base.dart'),
        ]) {
          expect(isFrameworkApiLibrary(uri), isFalse, reason: '$uri');
        }
      },
    );
  });
}
