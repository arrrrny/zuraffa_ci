import 'dart:io';

import 'package:path/path.dart' as p;

/// Tracks requirement outcomes across the example verification run.
final class ExampleHarness {
  final List<String> _passed = <String>[];
  final List<String> _workarounds = <String>[];
  final List<String> _blocked = <String>[];

  /// Marks [reqId] as passed and logs `[PASS]`.
  void pass(String reqId, String title) {
    _passed.add(reqId);
    stdout.writeln('[PASS] $reqId: $title');
  }

  /// Marks [reqId] as executed with an isolated workaround for [issueRef].
  void workaround(String reqId, String title, String issueRef) {
    _workarounds.add('$reqId ($issueRef)');
    stdout.writeln('[WORKAROUND $issueRef] $reqId: $title');
  }

  /// Marks [reqId] as blocked by [issueRef].
  void blocked(String reqId, String title, String issueRef) {
    _blocked.add('$reqId ($issueRef)');
    stdout.writeln('[BLOCKED $issueRef] $reqId: $title');
  }

  /// Prints final tally and returns `true` when every requirement ran cleanly
  /// (with or without documented workarounds).
  bool printSummary() {
    stdout.writeln('');
    stdout.writeln(
      'Summary: ${_passed.length} PASS, ${_workarounds.length} WORKAROUND, '
      '${_blocked.length} BLOCKED',
    );
    if (_blocked.isNotEmpty) {
      stdout.writeln('Blocked requirements: ${_blocked.join(', ')}');
      return false;
    }
    stdout.writeln('ALL CHECKS PASSED');
    return true;
  }
}

/// Throws a [StateError] when [condition] is false.
void check(bool condition, String message) {
  if (!condition) {
    throw StateError('Assertion failed: $message');
  }
}

/// Throws a [StateError] when [actual] does not equal [expected].
void checkEq<T>(T actual, T expected, String label) {
  if (actual != expected) {
    throw StateError(
      'Assertion failed ($label): expected <$expected>, got <$actual>',
    );
  }
}

/// Verifies that [action] throws an error of type [T].
T checkThrows<T extends Object>(void Function() action, String label) {
  try {
    action();
  } on T catch (error) {
    return error;
  } on Object catch (other) {
    throw StateError(
      'Assertion failed ($label): expected $T, got ${other.runtimeType}: $other',
    );
  }
  throw StateError('Assertion failed ($label): expected $T, nothing thrown');
}

/// Verifies that async [action] throws an error of type [T].
Future<T> checkThrowsAsync<T extends Object>(
  Future<Object?> Function() action,
  String label,
) async {
  try {
    await action();
  } on T catch (error) {
    return error;
  } on Object catch (other) {
    throw StateError(
      'Assertion failed ($label): expected $T, got ${other.runtimeType}: $other',
    );
  }
  throw StateError('Assertion failed ($label): expected $T, nothing thrown');
}

/// Creates a temp directory, passes it to [body], and deletes it afterward.
Future<T> withTempDir<T>(
  String prefix,
  Future<T> Function(Directory dir) body,
) async {
  final dir = Directory.systemTemp.createTempSync(prefix);
  try {
    return await body(dir);
  } finally {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}

/// Writes [content] to [relativePath] inside [root], creating parents.
File writeFile(String root, String relativePath, String content) {
  final file = File(p.join(root, relativePath));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
  return file;
}

/// Runs a command synchronously and asserts exit code 0.
ProcessResult runOkSync(
  String executable,
  List<String> arguments, {
  required String cwd,
  Map<String, String>? environment,
}) {
  final result = Process.runSync(
    executable,
    arguments,
    workingDirectory: cwd,
    environment: environment,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'Command failed (${result.exitCode}): $executable ${arguments.join(' ')}\n'
      'stdout: ${result.stdout}\n'
      'stderr: ${result.stderr}',
    );
  }
  return result;
}

/// Initializes a local git repository with deterministic identity and commits
/// any files already created under [root].
void initGitRepo(String root, {String message = 'init'}) {
  runOkSync('git', <String>['init', '-b', 'main'], cwd: root);
  runOkSync('git', <String>['config', 'user.name', 'Example Bot'], cwd: root);
  runOkSync('git', <String>[
    'config',
    'user.email',
    'example@local.invalid',
  ], cwd: root);
  runOkSync('git', <String>['add', '-A'], cwd: root);
  runOkSync('git', <String>['commit', '-m', message], cwd: root);
}

/// Resolves the repository root from the current `example/` directory or the
/// script path so the example works when run from either `example/` or root.
String resolveRepoRoot() {
  final scriptDir = File.fromUri(Platform.script).parent;
  var dir = scriptDir;
  for (var i = 0; i < 6; i++) {
    final pubspec = File(p.join(dir.path, 'pubspec.yaml'));
    if (pubspec.existsSync() &&
        pubspec.readAsStringSync().contains('name: zuraffa_ci\n')) {
      return p.normalize(dir.path);
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError(
    'Could not locate zuraffa_ci repository root from $scriptDir',
  );
}

/// Precompiled kernel snapshots for the three CLI entrypoints so subprocess
/// checks run the real `main()` bodies without recompiling on every invocation.
final class CompiledClis {
  CompiledClis._(this._tempDir, this.zci, this.localCi, this.apiSummary);

  final Directory _tempDir;
  final String zci;
  final String localCi;
  final String apiSummary;

  /// Compiles `bin/zci.dart`, `bin/local_ci.dart`, and `bin/api_summary.dart`.
  static Future<CompiledClis> compile(String repoRoot) async {
    final temp = Directory.systemTemp.createTempSync('zci_ex_bins_');
    final pkgCfg = p.join(repoRoot, '.dart_tool', 'package_config.json');
    Future<String> build(String name) async {
      final out = p.join(temp.path, '$name.dill');
      final res = await Process.run(Platform.resolvedExecutable, <String>[
        'compile',
        'kernel',
        '--packages=$pkgCfg',
        '-o',
        out,
        p.join(repoRoot, 'bin', '$name.dart'),
      ], workingDirectory: repoRoot);
      if (res.exitCode != 0) {
        throw StateError(
          'Failed to compile bin/$name.dart (${res.exitCode}):\n'
          '${res.stdout}\n${res.stderr}',
        );
      }
      return out;
    }

    try {
      final results = await Future.wait<String>(<Future<String>>[
        build('zci'),
        build('local_ci'),
        build('api_summary'),
      ]);
      return CompiledClis._(temp, results[0], results[1], results[2]);
    } catch (_) {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
      rethrow;
    }
  }

  /// Removes the temporary snapshot directory.
  void dispose() {
    if (_tempDir.existsSync()) _tempDir.deleteSync(recursive: true);
  }
}
