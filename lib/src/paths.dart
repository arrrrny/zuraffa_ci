/// Path containment, one implementation for the runner, the artifact store
/// and the coverage gate.
library;

import 'package:path/path.dart' as p;

/// True when [candidate] is [root] itself or lives below it.
///
/// Both sides are normalised first, so `a/b/../b/c` is still inside `a/b` and
/// a prefix that merely shares characters (`a/bc` against `a/b`) is not.
bool inside(String root, String candidate) {
  final normalizedRoot = p.normalize(root);
  final normalizedCandidate = p.normalize(candidate);
  return normalizedCandidate == normalizedRoot ||
      p.isWithin(normalizedRoot, normalizedCandidate);
}
