/// Small string helpers shared by the CLI, the workflow loader and the
/// janitor, so one input shape is read one way.
library;

/// The first non-empty line of [text], trimmed, truncated to [maxLength]
/// characters with an ellipsis.
///
/// An all-blank body returns [empty] instead of the empty string: every
/// caller uses this for a human-readable summary, and a blank one reads as a
/// bug rather than an answer.
String firstLine(
  String text, {
  int maxLength = 200,
  String empty = 'no body',
}) {
  final first = text.trim().split('\n').first.trim();
  if (first.isEmpty) return empty;
  return first.length > maxLength ? '${first.substring(0, maxLength)}…' : first;
}

/// Every value of a repeatable, comma-separated option, flattened and
/// trimmed; blank entries are dropped.
Set<String> splitAll(List<String> values) => <String>{
      for (final value in values)
        for (final part in value.split(','))
          if (part.trim().isNotEmpty) part.trim(),
    };
