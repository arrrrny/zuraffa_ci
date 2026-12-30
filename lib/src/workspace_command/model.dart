part of '../workspace_command.dart';

/// Runs one external command and returns its result.
typedef ProcessStep = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  String workingDirectory,
);

/// [ProcessStep] with a sink for the child's output as it arrives.
typedef StreamingProcessStep = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  String workingDirectory, {
  void Function(String line)? onLine,
});

/// One package a workspace run may touch.
class WorkspacePackage {
  WorkspacePackage({
    required this.name,
    required this.path,
    required this.directory,
    this.dependencies = const <String, String>{},
    this.devDependencies = const <String, String>{},
    this.hasFlutterEnvironment = false,
  });

  /// The `name:` from the package's pubspec.
  final String name;

  /// The package directory relative to the workspace root (`'.'` for the root).
  final String path;

  /// The absolute package directory.
  final String directory;

  /// Production dependencies, name to declared constraint.
  final Map<String, String> dependencies;

  /// Development dependencies, name to declared constraint.
  final Map<String, String> devDependencies;

  /// Whether the package's pubspec declares Flutter under `environment:`
  /// (`environment: { flutter: ... }`) without depending on the `flutter`
  /// package — the shape of an endorsed federated plugin root (see
  /// `reusable-dart.yml`), which still needs the Flutter SDK.
  final bool hasFlutterEnvironment;

  /// Whether this package declares Flutter, which decides the test runner.
  ///
  /// A package that only declares `flutter_test` (sdk: flutter) in its
  /// dev_dependencies is still a Flutter package: its tests import
  /// `package:flutter_test`, which `dart test` cannot resolve. A package
  /// declaring only `environment: { flutter: ... }` is a Flutter package too.
  bool get usesFlutter =>
      dependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter_test') ||
      hasFlutterEnvironment;
}

/// Whether a parsed pubspec declares Flutter: the `flutter` SDK package,
/// `flutter_test` in dev_dependencies, or a `flutter` entry in `environment`.
///
/// Accepts any parsed YAML map (a `YamlMap` or a plain `Map`).
bool pubspecDeclaresFlutter(Object? doc) {
  if (doc is! Map) return false;
  final environment = doc['environment'];
  if (environment is Map && environment.containsKey('flutter')) return true;
  for (final section in const <String>['dependencies', 'dev_dependencies']) {
    final dependencies = doc[section];
    if (dependencies is Map &&
        (dependencies.containsKey('flutter') ||
            dependencies.containsKey('flutter_test'))) {
      return true;
    }
  }
  return false;
}
