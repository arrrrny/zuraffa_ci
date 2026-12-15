/// The one glob matcher the workspace and `hashFiles` share.
///
/// `**` crosses directories (and, as `**/`, may match zero of them, the way
/// GitHub's minimatch does), `*` and `?` never do.
library;

/// Whether [value] matches [pattern].
bool matchesGlob(String pattern, String value) {
  final buffer = StringBuffer('^');
  for (var i = 0; i < pattern.length; i++) {
    final character = pattern[i];
    if (character == '*') {
      if (i + 1 < pattern.length && pattern[i + 1] == '*') {
        if (i + 2 < pattern.length && pattern[i + 2] == '/') {
          // `**/` also matches no directory at all, so `**/x` matches `x`.
          buffer.write('(?:.*/)?');
          i += 2;
        } else {
          buffer.write('.*');
          i += 1;
        }
      } else {
        buffer.write('[^/]*');
      }
    } else if (character == '?') {
      buffer.write('[^/]');
    } else {
      buffer.write(RegExp.escape(character));
    }
  }
  buffer.write(r'$');
  return RegExp(buffer.toString()).hasMatch(value);
}
