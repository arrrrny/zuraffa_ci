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

/// The package's `pubspec_overrides.yaml` when it is repository content.
///
/// A machine-local overrides file - untracked or git-ignored, the usual way a
/// fleet checkout resolves sibling packages - is not committed and must not
/// fail the check: `hooks/pre_commit.sh` runs manifest-check on a developer
/// machine where one exists by design (issue #77). Git tracks the file the
/// moment it is staged, so a committed override is still rejected.
///
/// Outside a git work tree (or without git) there is no tracked/local
/// distinction, so the file is returned and checked as before.
File? _committedOverrides(String directory) {
  final file = File(p.join(directory, 'pubspec_overrides.yaml'));
  if (!file.existsSync()) return null;
  return _isTracked(file) ? file : null;
}

/// Whether git tracks [file], i.e. it is committed or staged.
///
/// `git ls-files --error-unmatch` exits 0 for a tracked path and 1 for an
/// untracked or ignored one; any other outcome (128 outside a work tree, or
/// no git at all) cannot answer the question, so the strict check is kept
/// rather than skipping a possibly committed file.
bool _isTracked(File file) {
  final int exitCode;
  try {
    exitCode = Process.runSync('git', <String>[
      'ls-files',
      '--error-unmatch',
      '--',
      p.basename(file.path),
    ], workingDirectory: file.parent.path).exitCode;
  } on ProcessException {
    return true;
  }
  return exitCode != 1;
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
