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
      final ranges = ExemptionPolicy().rangesIn(
        'extension type \$Distance = int;\nclass After {\n}\n',
      );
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
        () => ExemptionPolicy().rangesIn(
          "class \$Broken {\n  var s = 'oops;\n}\n",
        ),
        throwsA(isA<ExemptionException>()),
      );
    });

    test('a pattern can exempt other archetypes, or none at all', () {
      final other = ExemptionPolicy(declarationPatterns: <String>['^Plain\$']);
      expect(other.rangesIn(generatorInput).single.declaration, 'Plain');

      final none = ExemptionPolicy(declarationPatterns: const <String>[]);
      expect(none.rangesIn(generatorInput), isEmpty);
      expect(
        none.isEmpty,
        isTrue,
        reason: 'no patterns means no exemption at all',
      );
    });
  });

  test('a declaration below a block comment is still found', () {
    // The ported scanner masked from `/*` to the end of the file: the closing
    // branch decremented the nesting depth and kept going, so nothing after a
    // block comment was SCANNED. Every `$`-archetype below one was therefore
    // silently not exempted, and the gate demanded coverage for a body that
    // never runs.
    const source = r'''
/* A block comment.
   It mentions $NotADeclaration and { braces }. */
class $After {
  int get n => 1;
}
''';
    final ranges = ExemptionPolicy().rangesIn(source);
    expect(ranges.single.declaration, r'$After');
    expect(ranges.single.start, 3);
    expect(ranges.single.end, 5);
  });

  test('a nested block comment ends where it really ends', () {
    const source = r'''
/* outer /* inner */ still a comment */
class $Deep {
  int get n => 1;
}
''';
    final ranges = ExemptionPolicy().rangesIn(source);
    expect(ranges.single.declaration, r'$Deep');
    expect(ranges.single.end, 4);
  });

  group('nested string interpolation', () {
    // `route_plugin.dart` (zuraffa_codegen) and `intent_emitter.dart` (zorphy)
    // both hand their suites argument lists the same way: a single-quoted
    // literal holding a single-quoted literal, `'$name<${names.join(', ')}>'`.
    // A scanner that closes the outer literal at the first inner quote reads the
    // rest of the file as code and finally reports an unterminated string —
    // which is exactly how those two packages discovered it, one gate run each.

    test('a string inside an interpolation does not end the outer literal', () {
      const source = r'''
class $X {
  String get s => '$name<${names.join(', ')}>';
}

class $Y {
  int get n => 1;
}
''';
      final ranges = ExemptionPolicy().rangesIn(source);
      expect(
        ranges.map((range) => range.declaration).toList(),
        <String>[r'$X', r'$Y'],
        reason:
            'the inner quotes belong to the interpolation, so both '
            'declarations are found and neither body runs past its brace',
      );
      expect(ranges.first.start, 1);
      expect(ranges.first.end, 3);
      expect(ranges.last.start, 5);
      expect(ranges.last.end, 7);
    });

    test('an interpolation nested inside an interpolation is followed', () {
      const source = r'''
class $Z {
  String get s => '${a ? '${b}' : '{'}' ;
}
''';
      final ranges = ExemptionPolicy().rangesIn(source);
      expect(ranges.single.declaration, r'$Z');
      expect(
        ranges.single.end,
        3,
        reason:
            'the `{` and `}` inside the nested literals are text, so the '
            'range ends at the real closing brace, not inside the string',
      );
    });

    test('a dollar-identifier interpolation and comments are masked', () {
      const source = r'''
class $W {
  var s = '$name}';
  var t = '${/* a block comment */ name // and a line comment
  }';
}
''';
      final ranges = ExemptionPolicy().rangesIn(source);
      expect(ranges.single.declaration, r'$W');
      expect(
        ranges.single.end,
        5,
        reason:
            'a `}` written inside the literal is not the end of the body, and '
            'the comments inside the interpolation are masked too',
      );
    });

    test('a raw literal ending in a backslash ends at its quote', () {
      // Raw literals have no escapes: this one is a single backslash, not an
      // escaped quote that swallows the rest of the file.
      const source = r'''
class $R {
  var s = r'\';
}
''';
      final ranges = ExemptionPolicy().rangesIn(source);
      expect(ranges.single.declaration, r'$R');
      expect(ranges.single.end, 3);
    });

    test('an unterminated interpolation is a hard error', () {
      expect(
        () => maskNonCode(r"var s = '${a;"),
        throwsA(
          isA<ExemptionException>().having(
            (error) => error.message,
            'message',
            contains('interpolation'),
          ),
        ),
        reason: 'an exemption that cannot be bounded is never silently skipped',
      );
    });

    test('masking keeps every newline, so line numbers survive', () {
      const source = r"""
class $M {
  final s = '''
line one $name
line two ${a + 1}
''';
}
""";
      expect(
        maskNonCode(source).split('\n'),
        hasLength(source.split('\n').length),
        reason:
            'a multi-line literal must not shift the line numbers the report '
            'uses to name exempted lines',
      );
      expect(ExemptionPolicy().rangesIn(source).single.end, 6);
    });
  });

  test('an escape pair does not close the literal it sits in', () {
    // `'it\'s'` is one literal: the escaped quote is text, not a terminator.
    const source = r'''
class $E {
  var s = 'it\'s } not the end';
}
''';
    final ranges = ExemptionPolicy().rangesIn(source);
    expect(ranges.single.declaration, r'$E');
    expect(ranges.single.end, 3);
  });

  test('braces inside an interpolation are balanced, not counted out', () {
    // A map literal inside an interpolation opens a brace that the outer
    // literal must not read as the end of the declaration.
    const source = r'''
class $B {
  var s = '${ {'k': 1}['k'] }';
}
''';
    final ranges = ExemptionPolicy().rangesIn(source);
    expect(ranges.single.declaration, r'$B');
    expect(ranges.single.end, 3);
  });

  test('a policy failure says so when printed', () {
    // The message reaches a CI log through `toString`, so it must carry the
    // reason rather than a bare type name.
    final error = ExemptionException('unbalanced braces in \$X');
    expect(error.toString(), contains('exemption could not be applied'));
    expect(error.toString(), contains('unbalanced braces'));
  });

  group('file patterns', () {
    test('a star stays inside one path segment', () {
      final policy = ExemptionPolicy(filePatterns: <String>['src/*.g.dart']);
      expect(policy.exemptsFile('src/a.g.dart'), isTrue);
      expect(policy.exemptsFile('src/nested/a.g.dart'), isFalse);
    });

    test('a double star crosses segments', () {
      final policy = ExemptionPolicy(
        filePatterns: <String>['src/**/generated_*.dart'],
      );
      expect(policy.exemptsFile('src/generated_a.dart'), isTrue);
      expect(policy.exemptsFile('src/deep/nested/generated_a.dart'), isTrue);
      expect(policy.exemptsFile('src/deep/nested/other.dart'), isFalse);
    });

    test('a question mark matches one character inside a segment', () {
      final policy = ExemptionPolicy(filePatterns: <String>['src/a?.dart']);
      expect(policy.exemptsFile('src/ab.dart'), isTrue);
      expect(policy.exemptsFile('src/abc.dart'), isFalse);
      expect(policy.exemptsFile('src/a/b.dart'), isFalse);
    });

    test('a policy with no patterns exempts nothing', () {
      expect(ExemptionPolicy().exemptsFile('src/a.dart'), isFalse);
      expect(
        ExemptionPolicy().isEmpty,
        isFalse,
        reason: 'the default dollar declaration pattern is still a pattern',
      );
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

  group('content markers', () {
    test('a marker exempts a whole file by its text', () {
      final policy = ExemptionPolicy(
        markers: <String>['// GENERATED BY zuraffa_codegen'],
      );

      expect(policy.isEmpty, isFalse);
      expect(
        policy.exemptsContent('// GENERATED BY zuraffa_codegen\nint a;'),
        isTrue,
      );
      expect(policy.exemptsContent('int a;'), isFalse);
    });

    test('a marker is literal text, not a regex', () {
      final policy = ExemptionPolicy(markers: <String>[r'$GENERATED(']);

      expect(policy.exemptsContent(r'// $GENERATED( by the emitter'), isTrue);
      expect(policy.exemptsContent('// GENERATED by the emitter'), isFalse);
    });

    test('a policy without markers exempts no content', () {
      final policy = ExemptionPolicy();

      expect(policy.markers, isEmpty);
      expect(policy.exemptsContent('anything at all'), isFalse);
    });
  });
}
