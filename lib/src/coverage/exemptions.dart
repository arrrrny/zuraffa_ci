/// Exemptions for a coverage floor: the one narrow, loud hole a fleet needs,
/// expressed so that any package can state it and every exempted line is named.
///
/// Ported from `zuraffa_core`'s `tool/exempt_generator_input.dart` (the policy
/// that exempts zorphy's generator-input `$` archetypes, zuraffa_core#94), with
/// the pattern generalised: the scanner finds a top-level type declaration whose
/// simple name matches a regex, masks comments and string literals first (so a
/// `$` in a doc comment never matches, and brace matching only sees real code
/// braces), and returns the declaration's body as a line range.
///
/// The default pattern is still `^\$`: the fleet's generator-input archetypes
/// are build-time vocabulary whose hand-written bodies never run, and covering
/// them would widen the public surface. Everything else stays measured, and an
/// unreadable source or an unbounded range is a hard error — never a silent
/// green.
library;

import 'dart:io';

/// The body of one declaration that a policy exempts.
class ExemptRange {
  const ExemptRange({
    required this.start,
    required this.end,
    required this.declaration,
  });

  /// Inclusive line numbers, 1-based.
  final int start;
  final int end;

  /// The simple name that matched (`$Foo`).
  final String declaration;

  bool contains(int line) => line >= start && line <= end;
}

/// A policy that cannot be applied safely. Fail closed: an exemption that
/// cannot be bounded is never silently skipped.
class ExemptionException implements Exception {
  ExemptionException(this.message);

  final String message;

  @override
  String toString() => 'exemption could not be applied: $message';
}

/// Which declaration bodies and which whole files a gate exempts.
class ExemptionPolicy {
  ExemptionPolicy({
    List<String>? declarationPatterns,
    List<String> filePatterns = const <String>[],
  })  : declarationPatterns = <RegExp>[
          for (final pattern
              in declarationPatterns ?? defaultDeclarationPatterns)
            RegExp(pattern),
        ],
        filePatterns = <RegExp>[
          for (final pattern in filePatterns) _glob(pattern),
        ];

  /// `$Foo`, `$FooLeaf` … the zorphy emitter's input convention.
  static const List<String> defaultDeclarationPatterns = <String>[r'^\$'];

  /// A pattern matched against the simple name of a top-level declaration.
  final List<RegExp> declarationPatterns;

  /// Globs matched against the path relative to the measured tree
  /// (`src/foo.g.dart`).
  final List<RegExp> filePatterns;

  bool get isEmpty => declarationPatterns.isEmpty && filePatterns.isEmpty;

  bool exemptsFile(String relativePath) =>
      filePatterns.any((pattern) => pattern.hasMatch(relativePath));

  /// Reads [path] and returns the exempted bodies in it. A source the policy
  /// cannot read is a hard error: the report and the tree disagree.
  List<ExemptRange> rangesForFile(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      throw ExemptionException(
          'measured source missing on disk: $path — the report is stale; rerun '
          'the suite');
    }
    return rangesIn(file.readAsStringSync());
  }

  /// The exempted bodies of [source], by line.
  List<ExemptRange> rangesIn(String source) {
    if (declarationPatterns.isEmpty) return const <ExemptRange>[];
    final masked = maskNonCode(source);
    final lineStarts = <int>[0];
    for (var i = 0; i < masked.length; i++) {
      if (masked.codeUnitAt(i) == 0x0A) lineStarts.add(i + 1);
    }

    int lineAt(int offset) {
      var low = 0;
      var high = lineStarts.length - 1;
      while (low < high) {
        final mid = (low + high + 1) >> 1;
        if (lineStarts[mid] <= offset) {
          low = mid;
        } else {
          high = mid - 1;
        }
      }
      return low + 1;
    }

    final ranges = <ExemptRange>[];
    final lines = masked.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final match = _declarationRe.firstMatch(lines[i]);
      if (match == null) continue;
      final declaration = match.group(1)!;
      if (!declarationPatterns
          .any((pattern) => pattern.hasMatch(declaration))) {
        continue;
      }
      final headerStart = lineStarts[i] + match.start;
      final braceOffset = masked.indexOf('{', headerStart);
      final semiOffset = masked.indexOf(';', headerStart);
      // A `;` before the first `{` is a braceless declaration (`extension type
      // $Foo = int;`): its range is the declaration line only, so a later
      // declaration's body is never bound to this name.
      final openOffset =
          (semiOffset >= 0 && (braceOffset < 0 || semiOffset < braceOffset))
              ? -1
              : braceOffset;
      if (openOffset < 0) {
        ranges.add(
            ExemptRange(start: i + 1, end: i + 1, declaration: declaration));
        continue;
      }
      var depth = 0;
      var closeOffset = -1;
      for (var j = openOffset; j < masked.length; j++) {
        final unit = masked.codeUnitAt(j);
        if (unit == 0x7B) {
          depth += 1;
        } else if (unit == 0x7D) {
          depth -= 1;
          if (depth == 0) {
            closeOffset = j;
            break;
          }
        }
      }
      if (closeOffset < 0) {
        throw ExemptionException(
            'unbalanced braces in $declaration (line ${i + 1}) — refusing to '
            'exempt a range the scanner cannot bound');
      }
      ranges.add(ExemptRange(
        start: i + 1,
        end: lineAt(closeOffset),
        declaration: declaration,
      ));
    }
    return ranges;
  }

  /// Top-level type declarations. The modifiers are matched so `abstract class
  /// $Foo`, `sealed class $Foo`, `base mixin $Foo`, `extension type $Foo`, …
  /// all qualify.
  static final RegExp _declarationRe = RegExp(
    r'^\s*(?:(?:abstract|sealed|base|final|interface)\s+)*'
    r'(?:mixin\s+class\s+|mixin\s+|class\s+|enum\s+|extension\s+type\s+|'
    r'extension\s+)([A-Za-z_$][A-Za-z0-9_$]*)',
  );

  /// `src/**/*.g.dart` → an anchored regex over the relative path.
  static RegExp _glob(String pattern) {
    final buffer = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      final char = pattern[i];
      if (char == '*') {
        if (i + 1 < pattern.length && pattern[i + 1] == '*') {
          buffer.write('.*');
          i += 2;
          if (i < pattern.length && pattern[i] == '/') i += 1;
          continue;
        }
        buffer.write('[^/]*');
        i += 1;
        continue;
      }
      if (char == '?') {
        buffer.write('[^/]');
        i += 1;
        continue;
      }
      buffer.write(RegExp.escape(char));
      i += 1;
    }
    buffer.write(r'$');
    return RegExp(buffer.toString());
  }
}

/// [source] with every character outside code positions (comments and string
/// literals) replaced by a space; newlines are preserved so line numbers stay
/// meaningful. Escapes and triple-quoted strings are handled; nested
/// string-literal interpolation is out of scope, and a source in this fleet
/// that used it would fail the brace scanner rather than pass silently.
String maskNonCode(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final here = source.codeUnitAt(i);
    final next = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;

    // Line comment: mask to end of line (the newline itself stays).
    if (here == 0x2F && next == 0x2F) {
      while (i < source.length && source.codeUnitAt(i) != 0x0A) {
        out.write(' ');
        i += 1;
      }
      continue;
    }

    // Block comment (Dart block comments nest).
    if (here == 0x2F && next == 0x2A) {
      var depth = 0;
      while (i < source.length) {
        final unit = source.codeUnitAt(i);
        final after = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;
        if (unit == 0x2F && after == 0x2A) {
          depth += 1;
          out.write('  ');
          i += 2;
          continue;
        }
        if (unit == 0x2A && after == 0x2F && depth > 0) {
          depth -= 1;
          out.write('  ');
          i += 2;
          continue;
        }
        out.write(unit == 0x0A ? '\n' : ' ');
        i += 1;
      }
      continue;
    }

    // String literal: '…', "…", '''…''', """…""", with an optional r prefix.
    var quoteOffset = -1;
    var isRaw = false;
    if (here == 0x27 || here == 0x22) {
      quoteOffset = i;
    } else if (here == 0x72 && (next == 0x27 || next == 0x22)) {
      quoteOffset = i + 1;
      isRaw = true;
    }
    if (quoteOffset >= 0) {
      final quote = source.codeUnitAt(quoteOffset);
      final triple = quoteOffset + 2 < source.length &&
          source.codeUnitAt(quoteOffset + 1) == quote &&
          source.codeUnitAt(quoteOffset + 2) == quote;
      out.write(' ' * (quoteOffset - i + (triple ? 3 : 1)));
      i = quoteOffset + (triple ? 3 : 1);
      var closed = false;
      while (i < source.length) {
        final unit = source.codeUnitAt(i);
        if (!isRaw && unit == 0x5C) {
          // Escape pair: mask it, but a newline stays a newline so line numbers
          // never shift (a line continuation inside a multiline string is legal
          // Dart).
          out.write(' ');
          i += 1;
          if (i < source.length) {
            final escaped = source.codeUnitAt(i);
            out.write(escaped == 0x0A ? '\n' : ' ');
            i += 1;
          }
          continue;
        }
        if (triple) {
          if (unit == quote &&
              i + 2 < source.length &&
              source.codeUnitAt(i + 1) == quote &&
              source.codeUnitAt(i + 2) == quote) {
            out.write('   ');
            i += 3;
            closed = true;
            break;
          }
        } else if (unit == quote) {
          out.write(' ');
          i += 1;
          closed = true;
          break;
        }
        out.write(unit == 0x0A ? '\n' : ' ');
        i += 1;
      }
      if (!closed) {
        throw ExemptionException('unterminated string literal in a measured '
            'source');
      }
      continue;
    }

    out.writeCharCode(here);
    i += 1;
  }
  return out.toString();
}
