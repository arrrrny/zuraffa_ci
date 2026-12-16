/// One glob matcher for every tree this package walks.
///
/// The three copies this replaces disagreed on `?` (one matched a slash) and
/// on `**/` (one required a directory), so the same workflow pattern meant
/// different files in the artifact store and the coverage exemptions. This is
/// the standard shell-glob reading: `*` and `?` stay inside one path segment,
/// `**` crosses segments, and `**/` also matches zero directories.
library;

/// [pattern] as an anchored [RegExp] over a relative path.
///
/// `*` matches any run of non-separator characters, `?` exactly one, `**` any
/// run across separators, and `**/` zero or more whole segments. Every other
/// character is literal.
RegExp globToRegExp(String pattern) {
  final buffer = StringBuffer('^');
  var index = 0;
  while (index < pattern.length) {
    final char = pattern[index];
    if (char == '*') {
      if (index + 1 < pattern.length && pattern[index + 1] == '*') {
        index += 2;
        if (index < pattern.length && pattern[index] == '/') {
          buffer.write(r'(?:.*/)?');
          index += 1;
        } else {
          buffer.write('.*');
        }
        continue;
      }
      buffer.write(r'[^/]*');
      index += 1;
      continue;
    }
    if (char == '?') {
      buffer.write(r'[^/]');
      index += 1;
      continue;
    }
    buffer.write(RegExp.escape(char));
    index += 1;
  }
  buffer.write(r'$');
  return RegExp(buffer.toString());
}

/// Whether [value] matches [pattern]: [globToRegExp] applied to it.
bool matchesGlob(String pattern, String value) =>
    globToRegExp(pattern).hasMatch(value);
