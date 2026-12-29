/// The `zci hooks` subcommand: git hooks that run the same gates a merge
/// needs, so a broken commit never leaves the machine.
///
/// The hooks are plain shell stubs carrying a sentinel, installed into the
/// directory git actually uses (`git rev-parse --git-path hooks`, so a
/// `core.hooksPath` is honoured). That is the same shape `hooksman` manages,
/// which keeps a repo free to adopt it later: only stubs with the sentinel are
/// ever overwritten or removed.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../manifest_check.dart';
import '../workspace_command.dart' show ProcessStep, pubspecDeclaresFlutter;

/// One hook this command manages.
class HookDefinition {
  const HookDefinition(this.name, this.purpose);

  final String name;
  final String purpose;
}

/// Runs `hooks <install|uninstall|status|run> …`.
class HooksCommand {
  HooksCommand({
    required this.root,
    ProcessStep? runProcess,
    ProcessStep? gitProcess,
    void Function(String)? emit,
    void Function(String)? emitError,
    Map<String, String>? environment,
    bool? stdinIsTerminal,
  }) : runProcess = runProcess ?? _run,
       gitProcess = gitProcess ?? _run,
       emit = emit ?? stdout.writeln,
       emitError = emitError ?? stderr.writeln,
       environment = environment ?? Platform.environment,
       stdinIsTerminal = stdinIsTerminal ?? stdin.hasTerminal;

  /// The repository root the hooks belong to.
  final String root;

  /// The process environment the hooks read (`STACK_REBASE_OK`); tests inject
  /// it because [Platform.environment] cannot be changed in-process.
  final Map<String, String> environment;

  /// Whether stdin is an interactive terminal; a terminal cannot supply the
  /// ref lines a pre-push hook reads.
  final bool stdinIsTerminal;

  /// How gate commands (dart format, dart analyze) run; tests record them.
  final ProcessStep runProcess;

  /// How git runs; tests keep the real one for a scratch repository.
  final ProcessStep gitProcess;

  final void Function(String) emit;
  final void Function(String) emitError;

  /// The marker every managed hook carries. A hook without it is somebody
  /// else's and is never touched.
  static const String sentinel = '# zci-hooks: managed by `zci hooks`';

  static const List<HookDefinition> hooks = <HookDefinition>[
    HookDefinition('pre-commit', 'staged format, analyze and manifest-check'),
    HookDefinition('pre-push', 'stacked-PR integrity'),
  ];

  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addFlag(
        'force',
        negatable: false,
        help: 'Overwrite a hook that zci does not manage.',
      )
      ..addOption(
        'profile',
        defaultsTo: 'kernel',
        allowed: ManifestCheck.profiles,
        help: 'manifest-check profile the pre-commit hook runs.',
      )
      ..addFlag('help', abbr: 'h', negatable: false);

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      emitError('hooks: ${error.message}\n\n${_usage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      emit(_usage(parser));
      return 0;
    }

    final rest = args.rest;
    if (rest.isEmpty) {
      emitError(
        'hooks: expected install, uninstall, status or run\n\n'
        '${_usage(parser)}',
      );
      return 2;
    }
    switch (rest.first) {
      case 'install':
        return install(
          force: args['force'] as bool,
          profile: args['profile'] as String,
        );
      case 'uninstall':
        return uninstall();
      case 'status':
        return status();
      case 'run':
        if (rest.length < 2) {
          emitError('hooks: run needs a hook name (${_hookNames.join(', ')})');
          return 2;
        }
        switch (rest[1]) {
          case 'pre-commit':
            return runPreCommit(profile: args['profile'] as String);
          case 'pre-push':
            return runPrePush(
              bypassStackCheck: environment['STACK_REBASE_OK'] == '1',
            );
        }
        emitError('hooks: unknown hook ${rest[1]}');
        return 2;
    }
    emitError('hooks: unknown command ${rest.first}');
    return 2;
  }

  static List<String> get _hookNames => hooks.map((hook) => hook.name).toList();

  /// The directory git reads hooks from, resolving a relative answer against
  /// [root].
  Future<Directory?> _hookDirectory() async {
    final result = await gitProcess('git', <String>[
      'rev-parse',
      '--git-path',
      'hooks',
    ], root);
    if (result.exitCode != 0) {
      emitError('hooks: $root is not a git checkout\n${result.stderr}');
      return null;
    }
    final path = result.stdout.toString().trim();
    if (path.isEmpty) return null;
    return Directory(p.isAbsolute(path) ? path : p.join(root, path));
  }

  String _script(HookDefinition hook, {String profile = 'kernel'}) {
    final profileArg = hook.name == 'pre-commit' ? ' --profile $profile' : '';
    return '''
#!/bin/sh
$sentinel
# ${hook.purpose}
exec zci hooks run ${hook.name}$profileArg "\$@"
''';
  }

  /// Writes both hook stubs. A hook that exists and is not ours is refused
  /// unless [force].
  Future<int> install({bool force = false, String profile = 'kernel'}) async {
    final directory = await _hookDirectory();
    if (directory == null) return 2;
    directory.createSync(recursive: true);
    for (final hook in hooks) {
      final file = File(p.join(directory.path, hook.name));
      if (file.existsSync() &&
          !file.readAsStringSync().contains(sentinel) &&
          !force) {
        emitError(
          'hooks: ${hook.name} already exists and is not zci-managed; '
          'pass --force to overwrite it',
        );
        return 1;
      }
      file.writeAsStringSync(_script(hook, profile: profile));
      _makeExecutable(file.path);
      emit('hooks: installed ${hook.name} (${hook.purpose})');
    }
    return 0;
  }

  /// Removes only the hooks carrying the sentinel.
  Future<int> uninstall() async {
    final directory = await _hookDirectory();
    if (directory == null) return 2;
    for (final hook in hooks) {
      final file = File(p.join(directory.path, hook.name));
      if (!file.existsSync()) continue;
      if (!file.readAsStringSync().contains(sentinel)) {
        emit('hooks: kept ${hook.name} (not zci-managed)');
        continue;
      }
      file.deleteSync();
      emit('hooks: removed ${hook.name}');
    }
    return 0;
  }

  /// Reports each hook as managed, foreign or absent.
  Future<int> status() async {
    final directory = await _hookDirectory();
    if (directory == null) return 2;
    for (final hook in hooks) {
      final file = File(p.join(directory.path, hook.name));
      final state = !file.existsSync()
          ? 'absent'
          : file.readAsStringSync().contains(sentinel)
          ? 'zci-managed'
          : 'foreign';
      emit('hooks: ${hook.name}: $state');
    }
    return 0;
  }

  /// The staged Dart files, added/modified/renamed only.
  Future<List<String>> stagedDartFiles() async {
    final staged = await stagedFiles();
    return staged.where((file) => file.endsWith('.dart')).toList();
  }

  /// The staged files, added/modified/renamed only.
  Future<List<String>> stagedFiles() async {
    final result = await gitProcess('git', <String>[
      'diff',
      '--cached',
      '--name-only',
      // -z keeps unusual paths raw: without it git quotes and escapes them,
      // and the quoted name would be fed to dart format / analyze.
      '-z',
      '--diff-filter=ACMR',
    ], root);
    if (result.exitCode != 0) return const <String>[];
    return result.stdout
        .toString()
        .split('\u0000')
        .where((line) => line.isNotEmpty)
        .toList();
  }

  /// Which of [files] also carry unstaged edits.
  ///
  /// `dart format` / `dart analyze` read the working tree, so a partially
  /// staged file would be judged on content the commit does not record.
  Future<List<String>> unstagedChanges(List<String> files) async {
    if (files.isEmpty) return const <String>[];
    final result = await gitProcess('git', <String>[
      'diff',
      '--name-only',
      '-z',
      '--diff-filter=ACMR',
      '--',
      ...files,
    ], root);
    if (result.exitCode != 0) return const <String>[];
    return result.stdout
        .toString()
        .split('\u0000')
        .where((line) => line.isNotEmpty)
        .toList();
  }

  /// A pubspec the manifest-check rules apply to.
  static bool _isManifestFile(String path) {
    final name = p.basename(path);
    return name.startsWith('pubspec') &&
        (name.endsWith('.yaml') || name.endsWith('.lock'));
  }

  /// `pre-commit`: format and analyze every staged Dart file, then run
  /// manifest-check over the repository.
  ///
  /// Generated `*.zorphy.dart` files are regenerated, never hand-formatted
  /// (#249 / `reusable-federated-plugin.yml`), so they are excluded from the
  /// `dart format` pass while still being analyzed; when the only staged Dart
  /// files are generated ones, format is skipped cleanly. A pubspec declaring
  /// Flutter runs `flutter analyze`; anything else runs `dart analyze`.
  ///
  /// A pubspec-only commit still runs manifest-check: dependency and
  /// override rules are exactly what it guards.
  Future<int> runPreCommit({String profile = 'kernel'}) async {
    final staged = await stagedFiles();
    final dartFiles = staged.where((file) => file.endsWith('.dart')).toList();
    if (dartFiles.isEmpty && !staged.any(_isManifestFile)) {
      emit('hooks: no staged Dart or pubspec files');
      return 0;
    }

    if (dartFiles.isNotEmpty) {
      final unstaged = await unstagedChanges(dartFiles);
      if (unstaged.isNotEmpty) {
        emitError(
          'hooks: staged Dart files also have unstaged changes; '
          'stage or stash them so the commit matches what was checked: '
          '${unstaged.join(', ')}',
        );
        return 1;
      }

      final formatFiles = dartFiles
          .where((file) => !file.endsWith('.zorphy.dart'))
          .toList();
      if (formatFiles.isNotEmpty) {
        final format = await runProcess('dart', <String>[
          'format',
          '--output=none',
          '--set-exit-if-changed',
          ...formatFiles,
        ], root);
        if (format.exitCode != 0) {
          _emitOutput(format);
          emitError(
            'hooks: dart format rewrote or rejected staged files; '
            'format them and stage the result',
          );
          return 1;
        }
      }

      final pubspec = File(p.join(root, 'pubspec.yaml'));
      var usesFlutter = false;
      if (pubspec.existsSync()) {
        try {
          usesFlutter = pubspecDeclaresFlutter(
            loadYaml(pubspec.readAsStringSync()),
          );
        } catch (e) {
          emitError('hooks: malformed pubspec.yaml: $e');
          return 1;
        }
      }
      final analyze = await runProcess(
        usesFlutter ? 'flutter' : 'dart',
        <String>['analyze', '--fatal-infos', ...dartFiles],
        root,
      );
      if (analyze.exitCode != 0) {
        _emitOutput(analyze);
        emitError(
          'hooks: ${usesFlutter ? 'flutter ' : 'dart '}analyze failed on staged files',
        );
        return 1;
      }
    }

    final manifest = ManifestCheck(root: root, emit: emit);
    try {
      final code = await manifest.run(<String>['--profile', profile]);
      if (code != 0) {
        emitError('hooks: manifest-check[$profile] failed');
        return code;
      }
    } finally {
      manifest.close();
    }
    return 0;
  }

  /// `pre-push`: refuses a push that would drop merge commits already on the
  /// remote branch.
  ///
  /// A rebase that orphans a merge commit leaves the PR badge MERGED while its
  /// content never reaches the branch (the zorphy #304 / #315 incident).
  /// `STACK_REBASE_OK=1` bypasses it when the rebase is intentional. Any git
  /// failure that is not the plain "not an ancestor" (`merge-base` exit 1)
  /// fails closed: the hook refuses to push when it cannot verify.
  Future<int> runPrePush({
    List<String>? refs,
    bool bypassStackCheck = false,
  }) async {
    if (bypassStackCheck) {
      emit('hooks: pre-push integrity bypassed (STACK_REBASE_OK=1)');
      return 0;
    }
    final List<String> lines;
    if (refs != null) {
      lines = refs;
    } else if (stdinIsTerminal) {
      emitError('hooks: pre-push expects ref lines on stdin; run it from git');
      return 2;
    } else {
      lines = await _stdinLines();
    }
    var failed = false;
    for (final line in lines) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 4) continue;
      final localSha = fields[1];
      final remoteRef = fields[2];
      final remoteSha = fields[3];
      // A new branch or a deletion has nothing to compare.
      if (_isZero(localSha) || _isZero(remoteSha)) continue;

      final ancestor = await gitProcess('git', <String>[
        'merge-base',
        '--is-ancestor',
        remoteSha,
        localSha,
      ], root);
      if (ancestor.exitCode == 0) continue;
      if (ancestor.exitCode != 1) {
        emitError(
          'hooks: could not compare $remoteSha with $localSha '
          '(git exit ${ancestor.exitCode}); failing closed',
        );
        failed = true;
        continue;
      }

      final dropped = await gitProcess('git', <String>[
        'rev-list',
        '--merges',
        remoteSha,
        '^$localSha',
      ], root);
      if (dropped.exitCode != 0) {
        emitError(
          'hooks: could not list merge commits this push would drop '
          '(git exit ${dropped.exitCode}); failing closed',
        );
        failed = true;
        continue;
      }
      final merges = dropped.stdout
          .toString()
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      if (merges.isEmpty) continue;
      emitError(
        'hooks: this push would drop merge commit(s) already on '
        '$remoteRef:',
      );
      for (final sha in merges) {
        emitError('  $sha');
      }
      emitError(
        'hooks: re-target or reopen the PRs those merges landed, or '
        'rebase and re-merge the whole stack; STACK_REBASE_OK=1 bypasses.',
      );
      failed = true;
    }
    return failed ? 1 : 0;
  }

  static bool _isZero(String sha) => RegExp(r'^0+$').hasMatch(sha);

  static Future<List<String>> _stdinLines() async {
    final lines = <String>[];
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      lines.add(line);
    }
    return lines;
  }

  void _emitOutput(ProcessResult result) {
    final output = '${result.stdout}${result.stderr}'.trim();
    if (output.isNotEmpty) emit(output);
  }

  static void _makeExecutable(String path) {
    if (Platform.isWindows) return;
    Process.runSync('chmod', <String>['+x', path]);
  }

  String _usage(ArgParser parser) =>
      '''
Usage: zci hooks <install|uninstall|status|run> [options]

Installs the git hooks that run the same gates a merge needs:

  pre-commit  dart format and dart analyze over the staged Dart files, then
              manifest-check --profile <profile>
  pre-push    stacked-PR integrity: refuses a push that drops merge commits
              already on the remote branch (STACK_REBASE_OK=1 bypasses it)

Only hooks carrying the "$sentinel" marker
are overwritten or removed, so a repo can adopt hooksman later without a
fight. Hooks are written to the directory git actually uses
(`git rev-parse --git-path hooks`, honouring core.hooksPath).

${parser.usage}''';

  static Future<ProcessResult> _run(
    String executable,
    List<String> arguments,
    String workingDirectory,
  ) => Process.run(executable, arguments, workingDirectory: workingDirectory);
}
