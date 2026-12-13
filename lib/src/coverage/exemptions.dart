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
/// meaningful.
///
/// Escapes, triple-quoted strings, `$identifier` interpolation and **nested
/// string literals inside `${…}`** are handled. The last one is not decoration:
/// `'$name<${names.join(', ')}>'` is a single-quoted string holding a
/// single-quoted string, and a scanner that closes the outer literal at the
/// first inner quote reads the rest of the file as code and finally reports an
/// unterminated string. Two of this fleet's packages (zuraffa_codegen's
/// `route_plugin.dart`, zorphy's `intent_emitter.dart`) hand two of their
/// suites their arg lists exactly that way, so the nesting is followed rather
/// than declared out of scope. A source that really is unterminated still
/// fails loudly.
String maskNonCode(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final here = source.codeUnitAt(i);
    final next = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;

    // Line comment: mask to end of line (the newline itself stays).
    if (here == _slash && next == _slash) {
      i = _maskLineComment(source, i, out);
      continue;
    }

    // Block comment (Dart block comments nest).
    if (here == _slash && next == _star) {
      i = _maskBlockComment(source, i, out);
      continue;
    }

    // String literal: '…', "…", '''…''', """…""", with an optional r prefix.
    final quote = _quoteOffsetAt(source, i);
    if (quote != null) {
      i = _maskString(source, i, quote.offset, quote.isRaw, out);
      continue;
    }

    out.writeCharCode(here);
    i += 1;
  }
  return out.toString();
}

/// Where a string literal starts at [index], if one does.
///
/// [offset] is the index of the opening quote (one past an `r` prefix) and
/// [isRaw] is whether that prefix makes the literal raw — a raw literal has no
/// escapes and no interpolation, so a Windows path in a raw literal ends at
/// its closing quote rather than swallowing it as an escape.
({int offset, bool isRaw})? _quoteOffsetAt(String source, int index) {
  final here = source.codeUnitAt(index);
  final next = index + 1 < source.length ? source.codeUnitAt(index + 1) : -1;
  if (here == _singleQuote || here == _doubleQuote) {
    return (offset: index, isRaw: false);
  }
  if (here == _smallR && (next == _singleQuote || next == _doubleQuote)) {
    return (offset: index + 1, isRaw: true);
  }
  return null;
}

/// Masks the string literal opening at [quoteOffset] (the call site starts at
/// [start], which includes any `r` prefix) and returns the index just past its
/// closing quote.
int _maskString(
  String source,
  int start,
  int quoteOffset,
  bool isRaw,
  StringBuffer out,
) {
  final quote = source.codeUnitAt(quoteOffset);
  final triple = quoteOffset + 2 < source.length &&
      source.codeUnitAt(quoteOffset + 1) == quote &&
      source.codeUnitAt(quoteOffset + 2) == quote;
  out.write(' ' * (quoteOffset - start + (triple ? 3 : 1)));
  var i = quoteOffset + (triple ? 3 : 1);
  while (i < source.length) {
    final unit = source.codeUnitAt(i);
    if (!isRaw && unit == _backslash) {
      // Escape pair: mask it, but a newline stays a newline so line numbers
      // never shift (a line continuation inside a multiline string is legal
      // Dart).
      out.write(' ');
      i += 1;
      if (i < source.length) {
        out.write(source.codeUnitAt(i) == _newline ? '\n' : ' ');
        i += 1;
      }
      continue;
    }
    if (!isRaw && unit == _dollar) {
      final after = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;
      if (after == _openBrace) {
        out.write('  ');
        i = _maskInterpolation(source, i + 2, out);
        continue;
      }
      if (_isIdentifierStart(after)) {
        out.write(' ');
        i += 1;
        while (i < source.length && _isIdentifierPart(source.codeUnitAt(i))) {
          out.write(' ');
          i += 1;
        }
        continue;
      }
    }
    if (triple) {
      if (unit == quote &&
          i + 2 < source.length &&
          source.codeUnitAt(i + 1) == quote &&
          source.codeUnitAt(i + 2) == quote) {
        out.write('   ');
        return i + 3;
      }
    } else if (unit == quote) {
      out.write(' ');
      return i + 1;
    }
    out.write(unit == _newline ? '\n' : ' ');
    i += 1;
  }
  throw ExemptionException('unterminated string literal in a measured source');
}

/// Masks the code of a `${…}` interpolation, from just past its `{` to just
/// past its matching `}`.
///
/// The body is CODE, so a string literal inside it opens and closes a literal
/// of its own — which is the whole reason this function exists, and why it
/// recurses through [_maskString]. Braces are balanced here rather than in the
/// caller so `'${a ? '${b}' : '{'}'` cannot end the interpolation early.
int _maskInterpolation(String source, int start, StringBuffer out) {
  var i = start;
  var depth = 1;
  while (i < source.length) {
    final here = source.codeUnitAt(i);
    final next = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;
    if (here == _openBrace) {
      depth += 1;
      out.write(' ');
      i += 1;
      continue;
    }
    if (here == _closeBrace) {
      depth -= 1;
      out.write(' ');
      i += 1;
      if (depth == 0) return i;
      continue;
    }
    if (here == _slash && next == _slash) {
      i = _maskLineComment(source, i, out);
      continue;
    }
    if (here == _slash && next == _star) {
      i = _maskBlockComment(source, i, out);
      continue;
    }
    final quote = _quoteOffsetAt(source, i);
    if (quote != null) {
      i = _maskString(source, i, quote.offset, quote.isRaw, out);
      continue;
    }
    out.write(here == _newline ? '\n' : ' ');
    i += 1;
  }
  throw ExemptionException(
      'unterminated \${…} interpolation in a measured source');
}

/// Masks a `//` comment through (not including) its newline.
int _maskLineComment(String source, int start, StringBuffer out) {
  var i = start;
  while (i < source.length && source.codeUnitAt(i) != _newline) {
    out.write(' ');
    i += 1;
  }
  return i;
}

/// Masks a `/* … */` comment, honouring Dart's nesting, and returns the index
/// just past the closing `*/`.
///
/// The return matters: the ported scanner masked from the opening `/*` to the
/// end of the file, because the closing-token branch decremented the nesting
/// depth without ever leaving the loop. Nothing masked after a block comment
/// means nothing SCANNED after it either, so a `$`-archetype declared below one
/// was silently not exempted and the gate demanded coverage for a body that
/// never runs. A comment left unterminated masks to end of file — the source is
/// not valid Dart, and the brace scanner still fails closed on it.
int _maskBlockComment(String source, int start, StringBuffer out) {
  var i = start;
  var depth = 0;
  while (i < source.length) {
    final unit = source.codeUnitAt(i);
    final after = i + 1 < source.length ? source.codeUnitAt(i + 1) : -1;
    if (unit == _slash && after == _star) {
      depth += 1;
      out.write('  ');
      i += 2;
      continue;
    }
    if (unit == _star && after == _slash && depth > 0) {
      depth -= 1;
      out.write('  ');
      i += 2;
      if (depth == 0) return i;
      continue;
    }
    out.write(unit == _newline ? '\n' : ' ');
    i += 1;
  }
  return i;
}

bool _isIdentifierStart(int unit) =>
    (unit >= _upperA && unit <= _upperZ) ||
    (unit >= _lowerA && unit <= _lowerZ) ||
    unit == _underscore;

bool _isIdentifierPart(int unit) =>
    _isIdentifierStart(unit) || (unit >= _zero && unit <= _nine);

const int _newline = 0x0A;
const int _backslash = 0x5C;
const int _dollar = 0x24;
const int _openBrace = 0x7B;
const int _closeBrace = 0x7D;
const int _singleQuote = 0x27;
const int _doubleQuote = 0x22;
const int _slash = 0x2F;
const int _star = 0x2A;
const int _smallR = 0x72;
const int _underscore = 0x5F;
const int _zero = 0x30;
const int _nine = 0x39;
const int _upperA = 0x41;
const int _upperZ = 0x5A;
const int _lowerA = 0x61;
const int _lowerZ = 0x7A;
