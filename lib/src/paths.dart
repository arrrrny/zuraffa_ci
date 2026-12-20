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

/// The directory `dart pub global activate` installs executables into.
///
/// [environment] is the process environment (tests inject it because
/// `Platform.environment` cannot change in-process): `PUB_CACHE` wins over the
/// SDK default `$HOME/.pub-cache`, exactly as the pub client reads it. Steps
/// that activate a global tool and then invoke it need this directory on
/// PATH.
String pubCacheBin(Map<String, String> environment) {
  final cache = environment['PUB_CACHE'];
  final root = cache == null || cache.isEmpty
      ? p.join(environment['HOME'] ?? '', '.pub-cache')
      : cache;
  return p.join(root, 'bin');
}
