import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The shape zuraffa_core exempts: a generator-input archetype with a const
/// constructor and a body factory, none of which runs.
const String generatorInput = '''
class Plain {
  const Plain();
}

/// Docs may mention \$Ignored without being a declaration.
class \$Anchor {
  const \$Anchor(this.id);
  final String id;

  List<int> get parts => <int>[1, 2];
}

abstract class \$Node {
  String describe() => 'a nested string with a \$ sign';
  static const String note = 'brace { inside a string is not a brace }';
}

class Tail {
  const Tail();
}
''';

void main() {
  group('declaration ranges', () {
    final ranges = ExemptionPolicy().rangesIn(generatorInput);
    final names = ranges.map((range) => range.declaration).toList();

    test('matches only the \\\$-prefixed declarations by default', () {
      expect(names, <String>['\$Anchor', '\$Node']);
    });

    test('a body runs from its declaration line to its closing brace', () {
      final anchor = ranges.first;
      expect(anchor.start, 6, reason: 'the class \\\$Anchor line');
      expect(anchor.end, 11, reason: 'its closing brace');
      expect(anchor.contains(8), isTrue);
      expect(anchor.contains(12), isFalse, reason: 'the next class is outside');
    });

    test('a \\\$ in a doc comment is not a declaration', () {
      // Masking comes first: without it a `\$Ignored` in documentation would
      // exempt whichever declaration followed it.
      expect(names, isNot(contains('\$Ignored')));
    });

    test('a brace inside a string literal does not terminate a body', () {
      // \$Node's body holds `'{'` and `'}'` literals; if either counted, the
      // range would end early and lines after it would be measured twice.
      final node = ranges.last;
      expect(node.end, 16);
    });

    test('a braceless declaration exempts only its own line', () {
      // `extension type \$X = int;` has no body, so the scan must stop there
      // instead of binding the next declaration's braces to it.
      final ranges = ExemptionPolicy()
          .rangesIn('extension type \$Distance = int;\nclass After {\n}\n');
      expect(ranges.single.start, 1);
      expect(ranges.single.end, 1);
    });

    test('an unbalanced body is a hard error, never a silent skip', () {
      expect(
        () => ExemptionPolicy().rangesIn('class \$Broken {\n  int x = 1;\n'),
        throwsA(isA<ExemptionException>()),
      );
    });

    test('an unterminated string is a hard error', () {
      expect(
        () => ExemptionPolicy()
            .rangesIn("class \$Broken {\n  var s = 'oops;\n}\n"),
        throwsA(isA<ExemptionException>()),
      );
    });

    test('a pattern can exempt other archetypes, or none at all', () {
      final other = ExemptionPolicy(declarationPatterns: <String>['^Plain\$']);
      expect(other.rangesIn(generatorInput).single.declaration, 'Plain');

      final none = ExemptionPolicy(declarationPatterns: const <String>[]);
      expect(none.rangesIn(generatorInput), isEmpty);
      expect(none.isEmpty, isTrue,
          reason: 'no patterns means no exemption at all');
    });
  });

  group('file patterns', () {
    test('a star stays inside one path segment', () {
      final policy = ExemptionPolicy(filePatterns: <String>['src/*.g.dart']);
      expect(policy.exemptsFile('src/a.g.dart'), isTrue);
      expect(policy.exemptsFile('src/nested/a.g.dart'), isFalse);
    });

    test('a double star crosses segments', () {
      final policy =
          ExemptionPolicy(filePatterns: <String>['src/**/generated_*.dart']);
      expect(policy.exemptsFile('src/generated_a.dart'), isTrue);
      expect(policy.exemptsFile('src/deep/nested/generated_a.dart'), isTrue);
      expect(policy.exemptsFile('src/deep/nested/other.dart'), isFalse);
    });

    test('a policy with no patterns exempts nothing', () {
      expect(ExemptionPolicy().exemptsFile('src/a.dart'), isFalse);
      expect(ExemptionPolicy().isEmpty, isFalse,
          reason: 'the default dollar declaration pattern is still a pattern');
    });
  });

  group('reading a file', () {
    late Directory root;

    setUp(() => root = Directory.systemTemp.createTempSync('zci_exempt_'));
    tearDown(() => root.deleteSync(recursive: true));

    test('a missing measured source is a hard error', () {
      // The report names a file the tree does not have: the two disagree, so
      // the gate must not guess.
      expect(
        () => ExemptionPolicy().rangesForFile(p.join(root.path, 'absent.dart')),
        throwsA(isA<ExemptionException>()),
      );
    });

    test('an existing source is scanned as written', () {
      final file = File(p.join(root.path, 'a.dart'))
        ..writeAsStringSync(generatorInput);
      final ranges = ExemptionPolicy().rangesForFile(file.path);
      expect(ranges, hasLength(2));
    });
  });
}
