/// The `zci workspace` subcommand: multi-package discovery and local runs.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'glob.dart';
import 'process.dart';
import 'progress.dart';
part 'workspace_command_impl.dart';

/// Runs one external command and returns its result.
typedef ProcessStep =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments,
      String workingDirectory,
    );

/// [ProcessStep] with a sink for the child's output as it arrives.
typedef StreamingProcessStep =
    Future<ProcessResult> Function(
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

  /// Whether this package declares Flutter, which decides the test runner.
  ///
  /// A package that only declares `flutter_test` (sdk: flutter) in its
  /// dev_dependencies is still a Flutter package: its tests import
  /// `package:flutter_test`, which `dart test` cannot resolve.
  bool get usesFlutter =>
      dependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter') ||
      devDependencies.containsKey('flutter_test');
}

/// Whether a parsed pubspec declares Flutter: the `flutter` SDK package, or
/// `flutter_test` in dev_dependencies.
///
/// Accepts any parsed YAML map (a `YamlMap` or a plain `Map`).
bool pubspecDeclaresFlutter(Object? doc) {
  if (doc is! Map) return false;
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
