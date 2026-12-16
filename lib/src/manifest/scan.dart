part of '../manifest_check.dart';

class _ManifestPackage {
  _ManifestPackage({
    required this.path,
    required this.directory,
    required this.doc,
  });

  final String path;
  final String directory;
  final YamlMap doc;

  /// The package name, or null when the pubspec does not declare one.
  String? get name {
    final value = doc['name'];
    return value is String ? value : null;
  }
}

class _ManifestDocument {
  _ManifestDocument(this.path, this.doc);

  final String path;
  final YamlMap doc;
}

List<_ManifestPackage> _packages(
  String root,
  List<ManifestViolation> violations,
) {
  final packages = <_ManifestPackage>[];
  for (final file in _walk(Directory(root))) {
    if (p.basename(file.path) != 'pubspec.yaml') continue;
    final relative = p.relative(file.path, from: root);
    final doc = _readYaml(file);
    if (doc == null) {
      violations.add(
        ManifestViolation(
          path: relative,
          message: 'pubspec.yaml is not readable YAML',
        ),
      );
      continue;
    }
    packages.add(
      _ManifestPackage(path: relative, directory: file.parent.path, doc: doc),
    );
  }
  return packages;
}

Iterable<File> _dartFiles(String directory) sync* {
  // bin/ and test/ are hand-written sources too: a banned symbol or a proof
  // header there is the same violation as one in lib/.
  for (final tree in const <String>['lib', 'bin', 'test']) {
    final sourceTree = Directory(p.join(directory, tree));
    if (!sourceTree.existsSync()) continue;
    for (final file in _walk(sourceTree)) {
      if (file.path.endsWith('.dart')) yield file;
    }
  }
}

Iterable<File> _walk(Directory directory) sync* {
  final List<FileSystemEntity> entries;
  try {
    entries = directory.listSync(followLinks: false);
  } on FileSystemException {
    return;
  }
  for (final entity in entries) {
    final name = p.basename(entity.path);
    if (entity is Directory) {
      if (name.startsWith('.') || _skippedDirectories.contains(name)) {
        continue;
      }
      yield* _walk(entity);
    } else if (entity is File && !name.startsWith('.')) {
      yield entity;
    }
  }
}

YamlMap? _readYaml(File file) {
  final doc = _readYamlValue(file);
  return doc is YamlMap ? doc : null;
}

Object? _readYamlValue(File file) {
  try {
    return loadYaml(file.readAsStringSync());
  } on YamlException {
    return null;
  } on FileSystemException {
    return null;
  }
}

String? _readSource(File file) {
  try {
    return file.readAsStringSync();
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

const Set<String> _skippedDirectories = <String>{
  'build',
  'coverage',
  'node_modules',
};
