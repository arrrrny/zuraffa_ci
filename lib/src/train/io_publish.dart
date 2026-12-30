/// The publish plumbing of the train: the registry "already exists" answer,
/// the clean-clone and temp-tree helpers `LocalTrainIo.publish` relies on.
part of '../train_runner.dart';

/// Whether the pubspec at [dir] declares Flutter — a `flutter:` section or a
/// dependency with `sdk: flutter` — which needs `flutter pub get` instead of
/// `dart pub get`.
Future<bool> _declaresFlutter(String dir) async {
  final pubspec = File(p.join(dir, 'pubspec.yaml'));
  if (!pubspec.existsSync()) return false;
  final Object? document;
  try {
    document = loadYaml(pubspec.readAsStringSync());
  } on YamlException {
    return false;
  }
  if (document is! Map) return false;
  if (document['flutter'] != null) return true;
  for (final section in const <String>[
    'dependencies',
    'dev_dependencies',
    'dependency_overrides',
  ]) {
    final declared = document[section];
    if (declared is! Map) continue;
    for (final entry in declared.entries) {
      final value = entry.value;
      if (value is Map && value['sdk'] == 'flutter') return true;
    }
  }
  return false;
}

/// Removes [dir] and its contents, best-effort: a scratch tree that will not
/// delete must not fail the publish it served.
void _removeTree(Directory dir) {
  try {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  } on FileSystemException {
    // The clone is scratch; a failed delete must not mask the publish's own
    // outcome, which the caller already has.
  }
}

/// Matches a pub registry duplicate-version answer (case-insensitive).
final _registryAlreadyExists = RegExp(
  r'(?:version\s+\S+\s+of\s+package\s+\S+\s+already\s+exists|'
  r'already\s+exists\s+on\s+(?:the\s+)?(?:server|registry|pub\.dev|pub\.zuzu\.dev)|'
  r'already\s+exists\.?\s*(?:versions?\s+are\s+immutable|cannot\s+be\s+overwritten))',
  caseSensitive: false,
);

/// Lines that are a local/tag/filesystem collision, not a registry answer.
final _notRegistryAlreadyExists = RegExp(
  r'^\s*(?:error:\s+tag\s+|fatal:|mkdir:|FileSystemException)',
  caseSensitive: false,
);

/// Whether [log] gained a registry "already exists" answer after byte [from].
///
/// The publish log is shared across every package and round of a run, so an
/// answer from an earlier attempt is not this attempt's answer. Only the
/// bytes from [from] on are read, so a long shared log costs no more than
/// this attempt's own output. Only registry duplicate-version phrases count:
/// a local `error: tag ... already exists` / `fatal:` / `mkdir:` collision is
/// not a successful publish.
Future<bool> alreadyExistsSince(String log, int from) async {
  final file = await File(log).open();
  try {
    final length = await file.length();
    if (length <= from) {
      return false;
    }
    await file.setPosition(from);
    final bytes = await file.read(length - from);
    final chunk = utf8.decode(bytes, allowMalformed: true);
    for (final line in chunk.split('\n')) {
      if (_notRegistryAlreadyExists.hasMatch(line)) {
        continue;
      }
      if (_registryAlreadyExists.hasMatch(line)) {
        return true;
      }
    }
    return false;
  } finally {
    await file.close();
  }
}
