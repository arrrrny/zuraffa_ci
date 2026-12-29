part of 'command.dart';

/// The exemption policy the flags describe. Both measurement paths build it
/// here, so a future exemption flag cannot land in only one of them.
ExemptionPolicy _policyFor(ArgResults args) => (args['no-exempt'] as bool)
    ? ExemptionPolicy(declarationPatterns: const <String>[])
    : ExemptionPolicy(
        declarationPatterns:
            (args['exempt-declaration'] as List<String>).isEmpty
            ? null
            : args['exempt-declaration'] as List<String>,
        filePatterns: args['exempt-file'] as List<String>,
        markers: args['exempt-marker'] as List<String>,
      );

/// package:test's default `filename` glob.
const String _defaultTestFilename = '*_test.dart';

bool _samePath(String first, String second) {
  String canonical(String path) {
    final file = File(path);
    try {
      if (file.existsSync()) {
        return _slashes(file.resolveSymbolicLinksSync());
      }
    } on FileSystemException {
      // Fall through to normalized absolute paths.
    }
    return _slashes(p.normalize(file.absolute.path));
  }

  return canonical(first) == canonical(second);
}

/// The identity of a checkout report before Flutter runs.
///
/// A pre-existing report must never become evidence for a suite that wrote no
/// new output. Size and modification time distinguish the normal rewrite; the
/// content hash also catches a same-size rewrite on a coarse filesystem clock.
final class _FileStamp {
  const _FileStamp({this.size, this.modified, this.hash});

  final int? size;
  final DateTime? modified;
  final String? hash;

  static _FileStamp read(File file) {
    if (!file.existsSync()) return const _FileStamp();
    try {
      final stat = file.statSync();
      return _FileStamp(
        size: stat.size,
        modified: stat.modified,
        hash: sha256Hex(file.readAsBytesSync()),
      );
    } on FileSystemException {
      return const _FileStamp();
    }
  }

  bool matches(File file) {
    if (size == null) return !file.existsSync();
    if (!file.existsSync()) return false;
    try {
      final stat = file.statSync();
      return stat.size == size &&
          stat.modified == modified &&
          sha256Hex(file.readAsBytesSync()) == hash;
    } on FileSystemException {
      return false;
    }
  }
}

/// The `filename` glob package:test enumerates test files with, read from
/// [root]'s `dart_test.yaml` (following `include:` chains), or null when the
/// default applies.
String? _configuredTestFilename(String root) {
  var file = File(p.join(root, 'dart_test.yaml'));
  final seen = <String>{};
  while (file.existsSync()) {
    if (!seen.add(p.normalize(file.absolute.path))) return null;
    final Object? document;
    try {
      document = loadYaml(file.readAsStringSync());
    } on YamlException catch (error) {
      throw FormatException('${file.path} is not valid YAML: $error');
    }
    if (document is! Map) return null;
    final filename = document['filename'];
    if (filename != null) return '$filename';
    final include = document['include'];
    if (include is! String) return null;
    file = File(p.join(file.parent.path, include));
  }
  return null;
}

/// Every test file under [directory], as sorted POSIX relative paths.
///
/// Batch mode enumerates the files itself, so it honors only package:test's
/// default `filename` glob: a custom one is refused instead of silently
/// running a smaller suite than a plain run would.
List<String> _listTestFiles(String root, Directory directory) {
  final filename = _configuredTestFilename(root);
  if (filename != null && filename != _defaultTestFilename) {
    throw FormatException(
      'dart_test.yaml sets filename: $filename, which --batch-size cannot '
      'honor; drop --batch-size or use $_defaultTestFilename',
    );
  }
  final List<FileSystemEntity> entities;
  try {
    entities = directory.listSync(recursive: true);
  } on FileSystemException catch (error) {
    throw FormatException('cannot list ${directory.path}: $error');
  }
  return <String>[
    for (final entity in entities)
      if (entity is File && entity.path.endsWith('_test.dart'))
        p.posix.joinAll(p.split(p.relative(entity.path, from: root))),
  ]..sort();
}

/// How many test files [directory] holds, recursively.
int _countTestFiles(Directory directory) {
  try {
    return directory
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('_test.dart'))
        .length;
  } on FileSystemException {
    return 0;
  }
}

/// A content hash of everything that can change a coverage measurement.
///
/// Covers the runner, host OS, SDK version, tags, and every input that can
/// move the measurement: all of [libDir]'s Dart files, every file under
/// [testDir] (Dart sources and non-Dart fixtures such as JSON/YAML/goldens),
/// and `pubspec.yaml`, `pubspec.lock`, `dart_test.yaml` and
/// `pubspec_overrides.yaml` when present. Files are hashed as bytes, so a
/// binary fixture never throws a decode error.
String _coverageReuseKey({
  required String root,
  required Directory libDir,
  required Directory testDir,
  required bool usesFlutter,
  List<String> tags = const <String>[],
  List<String> excludeTags = const <String>[],
  String? hostOs,
  String? sdkVersion,
}) {
  final sortedTags = <String>[...tags]..sort();
  final sortedExcludeTags = <String>[...excludeTags]..sort();
  final parts = <String>[
    'runner=${usesFlutter ? 'flutter' : 'dart'}',
    'os=${hostOs ?? Platform.operatingSystem}',
    'sdk=${sdkVersion ?? Platform.version}',
    'tags=${sortedTags.join(',')}',
    'excludeTags=${sortedExcludeTags.join(',')}',
  ];
  void add(String label, File file) {
    parts.add('$label\u0000${sha256Hex(file.readAsBytesSync())}');
  }

  void addTree(Directory directory, {required bool dartOnly}) {
    final files =
        directory
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((file) => dartOnly ? file.path.endsWith('.dart') : true)
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      add(p.relative(file.path, from: root), file);
    }
  }

  // lib/ is Dart-only; test/ also holds non-Dart fixtures, all of which the
  // key must cover.
  addTree(libDir, dartOnly: true);
  addTree(testDir, dartOnly: false);
  for (final manifest in const <String>[
    'pubspec.yaml',
    'pubspec.lock',
    'dart_test.yaml',
    'pubspec_overrides.yaml',
  ]) {
    final file = File(p.join(root, manifest));
    if (file.existsSync()) add(manifest, file);
  }
  return sha256Hex(utf8.encode(parts.join('\u0001')));
}
