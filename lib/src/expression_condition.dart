part of 'expression.dart';

/// The head calls that take [ExpressionContext]'s fast path in [_resolve]:
/// exactly the functions [_callFunction] implements.
const _directFunctions = <String>{'fromJSON', 'toJSON', 'hashFiles'};

/// Whether [name] is a direct function whose call in [expression] closes at
/// the end — the fast-path condition previously inlined in
/// [ExpressionContext._resolve].
bool _isDirectCall(String name, String expression) =>
    _directFunctions.contains(name) &&
    ExpressionContext._closesAtEnd(expression, name.length);

/// A token of an `if:` expression.
class _ConditionToken {
  const _ConditionToken.identifier(this.value)
    : isString = false,
      isOperator = false;
  const _ConditionToken.string(this.value)
    : isString = true,
      isOperator = false;
  const _ConditionToken.operator(this.value)
    : isString = false,
      isOperator = true;

  final String value;
  final bool isString;
  final bool isOperator;
}

/// Raised when an `if:` reads a context this run cannot supply, or calls a
/// function outside the supported set. The caller reports "unknown" instead
/// of a guessed verdict.
class _UnknownCondition implements Exception {
  const _UnknownCondition();
}

/// Splits an `if:` expression into identifiers, quoted strings, operators and
/// parentheses.
List<_ConditionToken> _tokenizeCondition(String input) {
  final tokens = <_ConditionToken>[];
  var index = 0;
  while (index < input.length) {
    final char = input[index];
    if (char.trim().isEmpty) {
      index += 1;
      continue;
    }
    if (char == "'" || char == '"') {
      final quote = char;
      final buffer = StringBuffer();
      index += 1;
      while (index < input.length) {
        final current = input[index];
        if (current == quote) {
          // GitHub escapes a single quote by doubling it; a backslash inside
          // single quotes is a literal character (a Windows path like
          // 'C:\' must not swallow its closing quote).
          if (quote == "'" &&
              index + 1 < input.length &&
              input[index + 1] == "'") {
            buffer.write("'");
            index += 2;
            continue;
          }
          break;
        }
        if (quote == '"' && current == r'\' && index + 1 < input.length) {
          index += 1;
        }
        buffer.write(input[index]);
        index += 1;
      }
      if (index >= input.length) {
        throw const FormatException('unterminated string');
      }
      index += 1;
      tokens.add(_ConditionToken.string(buffer.toString()));
      continue;
    }
    final pair = index + 1 < input.length
        ? input.substring(index, index + 2)
        : null;
    if (pair == '&&' ||
        pair == '||' ||
        pair == '==' ||
        pair == '!=' ||
        pair == '<=' ||
        pair == '>=') {
      tokens.add(_ConditionToken.operator(pair!));
      index += 2;
      continue;
    }
    if (char == '!' ||
        char == '(' ||
        char == ')' ||
        char == ',' ||
        char == '<' ||
        char == '>') {
      tokens.add(_ConditionToken.operator(char));
      index += 1;
      continue;
    }
    final start = index;
    // Quotes are delimiters, never identifier characters: a `'` or `"`
    // starts a string literal even mid-token, so an unterminated or stray
    // quote surfaces as a FormatException at resolution instead of being
    // swallowed into an identifier (which used to re-expand forever).
    while (index < input.length &&
        !" \t\r\n(),!&|<>='\"".contains(input[index])) {
      index += 1;
    }
    if (index == start) {
      index += 1;
      continue;
    }
    tokens.add(_ConditionToken.identifier(input.substring(start, index)));
  }
  return tokens;
}

/// A recursive-descent parser for the `if:` subset, with GitHub's truthiness.
class _ConditionParser {
  _ConditionParser(
    this.tokens,
    this.context, {
    required this.success,
    required this.failure,
    required this.cancelled,
  });

  final List<_ConditionToken> tokens;
  final ExpressionContext context;
  final bool success;
  final bool failure;
  final bool cancelled;

  var _index = 0;

  /// When true, values are consumed structurally but not expanded, so a
  /// short-circuited right-hand side has no side effects: a missing secret is
  /// not recorded and an unsupported name is not an error.
  bool _suppress = false;

  static const _comparisonOperators = <String>{
    '==',
    '!=',
    '<',
    '<=',
    '>',
    '>=',
  };

  /// Numeric ordering: both sides parse as numbers and compare; a non-numeric
  /// operand has no ordering and yields false (GitHub evaluates ordering
  /// numerically).
  static bool _compare(
    Object? left,
    Object? right,
    bool Function(double, double) op,
  ) {
    final l = _asNum(left);
    final r = _asNum(right);
    if (l == null || r == null) return false;
    return op(l, r);
  }

  static double? _asNum(Object? value) {
    if (value is num) return value.toDouble();
    final text = value?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    return num.tryParse(text)?.toDouble();
  }

  static final _numberPattern = RegExp(r'^-?\d+(?:\.\d+)?$');

  bool get atEnd => _index >= tokens.length;

  _ConditionToken? get _peek => _index < tokens.length ? tokens[_index] : null;

  _ConditionToken _next() {
    if (_index >= tokens.length) {
      throw const FormatException('unexpected end of condition');
    }
    return tokens[_index++];
  }

  bool _matchOperator(String operator) {
    final token = _peek;
    if (token != null && token.isOperator && token.value == operator) {
      _index += 1;
      return true;
    }
    return false;
  }

  Object? parseOr() => _evalOr(preserveValue: false);

  /// Value-returning form of [parseOr] for `run:` expansion (issue #297):
  /// GitHub's `&&` yields the left operand when it is falsy and the right one
  /// otherwise, and `||` the left when it is truthy and the right otherwise,
  /// so a ternary keeps a string instead of collapsing to a bool;
  /// comparisons and ordering still yield a bool. Function arguments are
  /// evaluated in the same mode as their call site, so `fromJSON(env.A ||
  /// env.B)` receives the preserved operand value (CI-02), not a collapsed
  /// bool.
  Object? parseOrValue() => _evalOr(preserveValue: true);

  /// One grammar, two modes: the `if:` path collapses every `&&`/`||` to a
  /// bool (GitHub conditions answer a question), the `run:` path preserves
  /// the deciding operand so values survive (`CI-02`). Short-circuiting still
  /// consumes the right-hand side structurally without expanding it, so a
  /// missing secret or unsupported name has no side effect in either mode.
  Object? _evalOr({required bool preserveValue}) {
    var value = _evalAnd(preserveValue: preserveValue);
    while (_matchOperator('||')) {
      if (_truthy(value)) {
        final previous = _suppress;
        _suppress = true;
        _evalAnd(preserveValue: preserveValue);
        _suppress = previous;
        if (!preserveValue) value = true;
      } else {
        final right = _evalAnd(preserveValue: preserveValue);
        value = preserveValue
            ? (_truthy(value) ? value : right)
            : (_truthy(value) || _truthy(right));
      }
    }
    return value;
  }

  Object? _evalAnd({required bool preserveValue}) {
    var value = _evalEquality(preserveValue: preserveValue);
    while (_matchOperator('&&')) {
      if (!_truthy(value)) {
        final previous = _suppress;
        _suppress = true;
        _evalEquality(preserveValue: preserveValue);
        _suppress = previous;
        if (!preserveValue) value = false;
      } else {
        final right = _evalEquality(preserveValue: preserveValue);
        value = preserveValue
            ? (_truthy(value) ? right : value)
            : (_truthy(value) && _truthy(right));
      }
    }
    return value;
  }

  /// Equality and ordering: the tightest operators below `!`. GitHub's `!`
  /// binds tighter than `==`/`!=`, so a leading `!` applies to its operand
  /// before the comparison — `!a == b` is `(!a) == b`, not `!(a == b)`.
  /// Both modes yield a bool here.
  Object? _evalEquality({required bool preserveValue}) {
    var left = _evalNot(preserveValue: preserveValue);
    while (true) {
      final operator = _peek;
      if (operator == null ||
          !operator.isOperator ||
          !_comparisonOperators.contains(operator.value)) {
        break;
      }
      _index += 1;
      final right = _evalNot(preserveValue: preserveValue);
      if (operator.value == '==') {
        left = _looseEquals(left, right);
      } else if (operator.value == '!=') {
        left = !_looseEquals(left, right);
      } else if (operator.value == '<') {
        left = _compare(left, right, (a, b) => a < b);
      } else if (operator.value == '<=') {
        left = _compare(left, right, (a, b) => a <= b);
      } else if (operator.value == '>') {
        left = _compare(left, right, (a, b) => a > b);
      } else {
        left = _compare(left, right, (a, b) => a >= b);
      }
    }
    return left;
  }

  Object? _evalNot({required bool preserveValue}) {
    if (_matchOperator('!')) {
      return !_truthy(_evalNot(preserveValue: preserveValue));
    }
    return _evalPrimary(preserveValue: preserveValue);
  }

  Object? _evalPrimary({required bool preserveValue}) {
    if (_matchOperator('(')) {
      final value = _evalOr(preserveValue: preserveValue);
      if (!_matchOperator(')')) {
        throw const FormatException('missing )');
      }
      return value;
    }
    return _evalValue(preserveValue: preserveValue);
  }

  /// Resolves one value: a string or numeric literal, a boolean/null
  /// keyword, or a function call whose arguments are evaluated in the same
  /// mode as the call site — identifiers and calls exactly as the `if:` path
  /// does in bool mode, so the two stay consistent.
  Object? _evalValue({required bool preserveValue}) {
    final token = _next();
    if (token.isString) return token.value;
    if (token.isOperator) {
      throw const FormatException('unexpected operator');
    }
    final identifier = token.value;
    if (identifier == 'true') return true;
    if (identifier == 'false') return false;
    if (identifier == 'null') return null;
    if (_peek != null && _peek!.isOperator && _peek!.value == '(') {
      _index += 1;
      final arguments = <Object?>[];
      if (!(_peek != null && _peek!.isOperator && _peek!.value == ')')) {
        arguments.add(_evalOr(preserveValue: preserveValue));
        while (_matchOperator(',')) {
          arguments.add(_evalOr(preserveValue: preserveValue));
        }
      }
      if (!_matchOperator(')')) {
        throw const FormatException('missing )');
      }
      if (_suppress) {
        return false; // consume the call, skip the side-effecting call
      }
      return _call(identifier, arguments);
    }
    // Short-circuit RHS: consume the identifier without expanding it, so a
    // missing secret is not recorded and an unsupported name is not an error.
    if (_suppress) {
      return false;
    }
    // A bare numeric literal (0, 600, -5, 1.5) is a number, not an expression
    // to expand — GitHub treats an unquoted number as numeric.
    if (_numberPattern.hasMatch(identifier)) {
      return num.tryParse(identifier)!;
    }
    try {
      return context.expand('\${{ $identifier }}');
    } on UnsupportedExpression {
      throw const _UnknownCondition();
    }
  }

  Object? _call(String name, List<Object?> arguments) {
    String text(Object? value) => value?.toString() ?? '';
    switch (name) {
      case 'always':
        return true;
      case 'success':
        return success;
      case 'failure':
        return failure;
      case 'cancelled':
        return cancelled;
      case 'contains':
        if (arguments.length < 2) {
          throw const FormatException('contains needs two arguments');
        }
        final haystack = arguments[0];
        if (haystack is List<Object?>) {
          // GitHub checks element membership with its loose equality,
          // never a stringified substring of the JSON form.
          return haystack.any(
            (Object? element) => _looseEquals(element, arguments[1]),
          );
        }
        // GitHub compares these case-insensitively.
        return text(arguments[0])
            .toLowerCase()
            .contains(text(arguments[1]).toLowerCase());
      case 'startsWith':
        if (arguments.length < 2) {
          throw const FormatException('startsWith needs two arguments');
        }
        return text(arguments[0])
            .toLowerCase()
            .startsWith(text(arguments[1]).toLowerCase());
      case 'endsWith':
        if (arguments.length < 2) {
          throw const FormatException('endsWith needs two arguments');
        }
        return text(arguments[0])
            .toLowerCase()
            .endsWith(text(arguments[1]).toLowerCase());
      case 'fromJSON':
        if (arguments.isEmpty) {
          throw const FormatException('fromJSON needs one argument');
        }
        return jsonDecode(text(arguments[0]));
      case 'toJSON':
        if (arguments.isEmpty) {
          throw const FormatException('toJSON needs one argument');
        }
        return jsonEncode(arguments[0]);
      case 'hashFiles':
        return context.hashFiles(arguments.map(text).toList());
    }
    throw const _UnknownCondition();
  }

  /// GitHub compares strings case-insensitively (`'ABC' == 'abc'` is true) and
  /// resolves every other pair through `toNumber` coercion (`false == 0`,
  /// `true == 1`, `null == ''`, `'0' == 0`; a non-numeric string such as
  /// `'true'` coerces to NaN, so a boolean never equals its own spelling).
  static bool _looseEquals(Object? left, Object? right) {
    if (left is String && right is String) {
      return left.toLowerCase() == right.toLowerCase();
    }
    return _toNumber(left) == _toNumber(right);
  }

  /// GitHub's `toNumber`: null and the empty string are 0, booleans are
  /// 1/0, numeric strings parse, anything else is NaN (never equal).
  static double _toNumber(Object? value) {
    if (value == null) return 0;
    if (value is bool) return value ? 1 : 0;
    if (value is num) return value.toDouble();
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return 0;
      return double.tryParse(trimmed) ?? double.nan;
    }
    return double.nan;
  }
}
