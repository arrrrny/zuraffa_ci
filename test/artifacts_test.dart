import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// The upload/download pair is the seam the mutation sweeps use to reach their
/// grader, so these tests pin the layout the graders are written against.
void main() {
  late Directory repo;
  late Directory store;
  late LocalArtifactStore artifacts;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zci_repo_');
    store = Directory.systemTemp.createTempSync('zci_store_');
    artifacts = LocalArtifactStore(store);
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    store.deleteSync(recursive: true);
  });

  void write(String relative, String contents) {
    final file = File(p.join(repo.path, relative));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
  }

  test('a directory upload lands its contents at the artifact root', () {
    write('shard-out/report-0.xml', '<report/>');
    write('shard-out/nested/extra.txt', 'x');

    final staged = artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );

    expect(staged, hasLength(2));
    expect(artifacts.names, <String>['mutation-shard-0']);
    expect(
      File(p.join(store.path, 'mutation-shard-0', 'report-0.xml')).existsSync(),
      isTrue,
      reason: 'the least common ancestor of one directory is the directory',
    );
    expect(
      File(p.join(store.path, 'mutation-shard-0', 'nested', 'extra.txt'))
          .existsSync(),
      isTrue,
    );
  });

  test('a glob upload stages only what it matches', () {
    write('mutation-out/a.xml', '<a/>');
    write('mutation-out/b.md', 'not a report');

    final staged = artifacts.upload(
      name: 'reports',
      paths: <String>['mutation-out/*.xml'],
      repoRoot: repo.path,
    );

    expect(staged, <String>['mutation-out/a.xml']);
  });

  test('a named download extracts straight into the path', () {
    write('shard-out/report-0.xml', '<report/>');
    artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );

    final restored = artifacts.download(
      repoRoot: repo.path,
      destination: 'shard-reports',
      name: 'mutation-shard-0',
    );

    expect(restored, <String>['mutation-shard-0']);
    expect(
      File(p.join(repo.path, 'shard-reports', 'report-0.xml')).existsSync(),
      isTrue,
    );
  });

  test('a pattern download gives each artifact its own subdirectory', () {
    for (final shard in <String>['0', '1']) {
      write('shard-$shard/report-$shard.xml', '<report/>');
      artifacts.upload(
        name: 'mutation-shard-$shard',
        paths: <String>['shard-$shard'],
        repoRoot: repo.path,
      );
    }

    final restored = artifacts.download(
      repoRoot: repo.path,
      destination: 'shard-reports',
      pattern: 'mutation-shard-*',
    );

    expect(restored..sort(), <String>['mutation-shard-0', 'mutation-shard-1']);
    expect(
      File(
        p.join(repo.path, 'shard-reports', 'mutation-shard-1', 'report-1.xml'),
      ).existsSync(),
      isTrue,
      reason: 'graders glob one directory per shard, as the workflow expects',
    );
  });

  test('a pattern that matches nothing restores nothing', () {
    expect(
      artifacts.download(
        repoRoot: repo.path,
        destination: 'out',
        pattern: 'nope-*',
      ),
      isEmpty,
    );
  });

  test('a download with no name and no pattern restores every artifact', () {
    write('shard-out/report-0.xml', '<report/>');
    artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );

    expect(
      artifacts.download(repoRoot: repo.path, destination: 'all'),
      <String>['mutation-shard-0'],
      reason: 'an absent pattern is `*`, not an empty match',
    );
  });

  test('a wildcard upload skips the tooling directories', () {
    write('tree/keep.txt', 'x');
    write('tree/.pub-cache/pkg/cached.txt', 'x');
    write('tree/.dart_tool/tool.txt', 'x');

    expect(
      artifacts.upload(
        name: 'tree',
        paths: <String>['tree/**/*.txt'],
        repoRoot: repo.path,
      ),
      <String>['tree/keep.txt'],
      reason: 'the pub cache is never a source tree',
    );
  });

  test('a wildcard upload skips a .git file, as in a worktree checkout', () {
    write('tree/keep.txt', 'x');
    write('tree/.git', 'gitdir: /elsewhere');

    expect(
      artifacts.upload(
        name: 'tree',
        paths: <String>['tree/**'],
        repoRoot: repo.path,
      ),
      <String>['tree/keep.txt'],
      reason: 'in a worktree or submodule .git is a file, not a source tree',
    );
  });

  test('a directory entry with a separator still expands its files', () {
    write('tree/nested/a.txt', 'x');
    write('tree/nested/b.txt', 'y');

    expect(
      artifacts.upload(
        name: 'nested',
        paths: <String>['tree/nested'],
        repoRoot: repo.path,
      ),
      hasLength(2),
      reason: 'a literal path is expanded as a tree even when it has a `/`',
    );
  });

  test('uploading a path that does not exist stages nothing', () {
    expect(
      artifacts.upload(
        name: 'empty',
        paths: <String>['absent-dir'],
        repoRoot: repo.path,
      ),
      isEmpty,
    );
    expect(artifacts.names, isEmpty);
  });

  test('`**` crosses directories while `*` stays in one segment', () {
    write('mutation-out/a.xml', '<a/>');
    write('mutation-out/nested/b.xml', '<b/>');
    write('mutation-out/x/y/c.xml', '<c/>');

    final deep = artifacts.upload(
      name: 'deep',
      paths: <String>['mutation-out/**/*.xml'],
      repoRoot: repo.path,
    );
    expect(
      deep,
      hasLength(3),
      reason:
          '**/ spans zero or more directories: it crosses x/y and also '
          'matches the report at the root',
    );

    final shallow = artifacts.upload(
      name: 'shallow',
      paths: <String>['mutation-out/*.xml'],
      repoRoot: repo.path,
    );
    expect(shallow, <String>['mutation-out/a.xml']);
  });

  test('a wildcard does not match a literal star in a file name', () {
    // `*` compiles to [^/]*, not [^*]*: a file whose name carries a star is
    // still one path segment.
    write('mutation-out/a*b.txt', 'x');
    expect(
      artifacts.upload(
        name: 'star',
        paths: <String>['mutation-out/a*b.txt'],
        repoRoot: repo.path,
      ),
      <String>['mutation-out/a*b.txt'],
    );
  });

  test('`?` matches exactly one character and the glob is anchored', () {
    write('mutation-out/a.xml', '<a/>');
    write('mutation-out/ab.xml', '<ab/>');
    write('mutation-out/a.xml.bak', 'trailing');

    expect(
      artifacts.upload(
        name: 'one',
        paths: <String>['mutation-out/?.xml'],
        repoRoot: repo.path,
      ),
      <String>['mutation-out/a.xml'],
      reason: 'without the trailing \$ the pattern would also match a.xml.bak',
    );
  });

  test('an upload path outside the repo is refused', () {
    expect(
      () => artifacts.upload(
        name: 'escape',
        paths: <String>['../outside.txt'],
        repoRoot: repo.path,
      ),
      throwsA(isA<CiConfigError>()),
    );
  });

  test('an upload from an allowed root outside the repo is staged', () {
    // `${{ runner.temp }}` is a sibling of the merge worktree, not a child:
    // a workflow that tars its workspace there must still upload it.
    final jobTemp = Directory.systemTemp.createTempSync('zci_job_temp_');
    addTearDown(() => jobTemp.deleteSync(recursive: true));
    final archive = File(p.join(jobTemp.path, 'prepared-workspace.tar.gz'))
      ..writeAsStringSync('tar');

    final staged = artifacts.upload(
      name: 'prepared-workspace',
      paths: <String>[archive.path],
      repoRoot: repo.path,
      allowedRoots: <String>[jobTemp.path],
    );

    expect(staged, hasLength(1));
    expect(
      File(
        p.join(store.path, 'prepared-workspace', 'prepared-workspace.tar.gz'),
      ).existsSync(),
      isTrue,
      reason: 'the archive is staged although it lives outside the repo',
    );
  });

  test('a glob in an allowed root expands against that root', () {
    final jobTemp = Directory.systemTemp.createTempSync('zci_job_temp_');
    addTearDown(() => jobTemp.deleteSync(recursive: true));
    File(p.join(jobTemp.path, 'a.xml')).writeAsStringSync('<a/>');
    File(p.join(jobTemp.path, 'b.md')).writeAsStringSync('b');

    expect(
      artifacts.upload(
        name: 'reports',
        paths: <String>[p.join(jobTemp.path, '*.xml')],
        repoRoot: repo.path,
        allowedRoots: <String>[jobTemp.path],
      ),
      hasLength(1),
      reason: 'the walk root is the allowed root, so the pattern can match',
    );
  });

  test('an upload outside the repo and the allowed roots is refused', () {
    final jobTemp = Directory.systemTemp.createTempSync('zci_job_temp_');
    addTearDown(() => jobTemp.deleteSync(recursive: true));
    final outside = Directory.systemTemp.createTempSync('zci_outside_');
    addTearDown(() => outside.deleteSync(recursive: true));

    expect(
      () => artifacts.upload(
        name: 'escape',
        paths: <String>[p.join(outside.path, 'x.txt')],
        repoRoot: repo.path,
        allowedRoots: <String>[jobTemp.path],
      ),
      throwsA(isA<CiConfigError>()),
      reason: 'an allowed root does not widen the guard to the whole disk',
    );
  });

  test('a download destination outside the repo is refused', () {
    write('shard-out/report-0.xml', '<report/>');
    artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );

    expect(
      () => artifacts.download(
        repoRoot: repo.path,
        destination: '../escape',
        name: 'mutation-shard-0',
      ),
      throwsA(isA<CiConfigError>()),
    );
    expect(
      () => artifacts.download(
        repoRoot: repo.path,
        destination: p.join(repo.path, '..', 'escape2'),
        pattern: '*',
      ),
      throwsA(isA<CiConfigError>()),
    );
  });

  test('an artifact name is sanitised to a filesystem-safe directory', () {
    write('mutation-out/a.xml', '<a/>');
    artifacts.upload(
      name: 'a+b c',
      paths: <String>['mutation-out/a.xml'],
      repoRoot: repo.path,
    );

    expect(
      artifacts.names.single,
      matches(RegExp(r'^a_b_c-[0-9a-f]+$')),
      reason: 'only [A-Za-z0-9._-] survives, plus a digest of the real name',
    );
    // The digest is only for the directory key: the caller still addresses the
    // artifact by the name it uploaded under.
    expect(
      artifacts.download(
        repoRoot: repo.path,
        destination: 'restored',
        name: 'a+b c',
      ),
      <String>['a+b c'],
    );
  });

  test('re-uploading one artifact name replaces its contents', () {
    write('first/a.txt', 'a');
    write('first/b.txt', 'b');
    artifacts.upload(
      name: 'report',
      paths: <String>['first'],
      repoRoot: repo.path,
    );

    write('second/c.txt', 'c');
    artifacts.upload(
      name: 'report',
      paths: <String>['second'],
      repoRoot: repo.path,
    );

    final contents = Directory(p.join(store.path, 'report'))
        .listSync(recursive: true)
        .whereType<File>()
        .map(
          (file) => p.relative(file.path, from: p.join(store.path, 'report')),
        )
        .toSet();
    expect(contents, <String>{
      'c.txt',
    }, reason: 'a re-upload replaces the artifact, it does not merge into it');
    expect(
      store.listSync().map((entity) => p.basename(entity.path)),
      <String>['report'],
      reason: 'the replaced directory is retired and deleted, not left behind',
    );
  });

  test('the upload scratch directory is never an artifact', () {
    write('shard-out/report-0.xml', '<report/>');
    artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );
    // A staging area left behind by a crash mid-upload: hidden from the
    // listing and from a wildcard download, which would otherwise restore
    // half-written evidence as an artifact of its own.
    Directory(p.join(store.path, '.tmp')).createSync();

    expect(artifacts.names, <String>['mutation-shard-0']);
    expect(
      artifacts.download(repoRoot: repo.path, destination: 'all', pattern: '*'),
      <String>['mutation-shard-0'],
    );
  });

  test('distinct names that sanitise alike get distinct directories', () {
    write('one/one.txt', '1');
    write('two/two.txt', '2');
    artifacts.upload(name: 'a/b', paths: <String>['one'], repoRoot: repo.path);
    artifacts.upload(name: 'a_b', paths: <String>['two'], repoRoot: repo.path);

    expect(
      artifacts.names,
      hasLength(2),
      reason: '`a/b` and `a_b` are different artifacts, not one directory',
    );
    expect(artifacts.names, contains('a_b'));
    // The clash suffix is a digest of the original name: one separator
    // flipped is still a unique directory, so only the shape pins it.
    expect(
      artifacts.names.singleWhere((name) => name.startsWith('a_b-')),
      matches(RegExp(r'^a_b-[0-9a-f]{12}$')),
    );
  });

  test('a leftover in the scratch directory is kept', () {
    write('shard-out/report-0.xml', '<report/>');
    final scratch = Directory(p.join(store.path, '.tmp'))
      ..createSync(recursive: true);
    final leftover = File(p.join(scratch.path, 'leftover'))
      ..writeAsStringSync('a crash left me here');

    artifacts.upload(
      name: 'mutation-shard-0',
      paths: <String>['shard-out'],
      repoRoot: repo.path,
    );

    expect(
      leftover.existsSync(),
      isTrue,
      reason: 'the scratch directory is only removed when it is empty',
    );
  });

  group('symlink containment', () {
    late Directory outside;

    setUp(() {
      outside = Directory.systemTemp.createTempSync('zci_outside_');
      addTearDown(() => outside.deleteSync(recursive: true));
    });

    test(
      'a symlink file inside the repo pointing outside is refused on upload',
      () {
        File(p.join(outside.path, 'secret.txt')).writeAsStringSync('secret');
        Link(p.join(repo.path, 'link.txt'))
            .createSync(p.join(outside.path, 'secret.txt'));

        expect(
          () => artifacts.upload(
            name: 'escape',
            paths: <String>['link.txt'],
            repoRoot: repo.path,
          ),
          throwsA(isA<CiConfigError>()),
          reason:
              'the link resolves outside repoRoot, so the external target '
              'is never copied',
        );
      },
    );

    test('a directory upload skips symlinks instead of following them', () {
      File(p.join(outside.path, 'secret.txt')).writeAsStringSync('secret');
      Directory(p.join(repo.path, 'tree')).createSync(recursive: true);
      File(p.join(repo.path, 'tree', 'keep.txt')).writeAsStringSync('keep');
      Link(p.join(repo.path, 'tree', 'escape.txt'))
          .createSync(p.join(outside.path, 'secret.txt'));

      final staged = artifacts.upload(
        name: 'tree',
        paths: <String>['tree'],
        repoRoot: repo.path,
      );

      expect(staged, <String>[
        'tree/keep.txt',
      ], reason: 'the symlink to the outside file is skipped, not copied');
      expect(
        File(p.join(store.path, 'tree', 'secret.txt')).existsSync(),
        isFalse,
        reason: 'the external target never enters the artifact',
      );
    });

    test('a symlinked download destination outside the repo is refused', () {
      write('shard-out/report-0.xml', '<report/>');
      artifacts.upload(
        name: 'a',
        paths: <String>['shard-out'],
        repoRoot: repo.path,
      );
      Link(p.join(repo.path, 'out')).createSync(outside.path);

      expect(
        () => artifacts.download(
          repoRoot: repo.path,
          destination: 'out',
          name: 'a',
        ),
        throwsA(isA<CiConfigError>()),
        reason: 'the symlinked destination resolves outside repoRoot',
      );
    });

    test('a repository root reached through a symlink still round-trips', () {
      final parent = Directory.systemTemp.createTempSync('zci_parent_');
      addTearDown(() => parent.deleteSync(recursive: true));
      final real = Directory(p.join(parent.path, 'real'))
        ..createSync(recursive: true);
      File(p.join(real.path, 'f.txt')).writeAsStringSync('hi');
      Link(p.join(parent.path, 'alias')).createSync(real.path);
      final aliasRoot = p.join(parent.path, 'alias');

      final staged = artifacts.upload(
        name: 'x',
        paths: <String>['f.txt'],
        repoRoot: aliasRoot,
      );
      expect(staged, <String>['f.txt']);

      expect(
        artifacts.download(repoRoot: aliasRoot, destination: 'out', name: 'x'),
        <String>['x'],
      );
      expect(
        File(p.join(real.path, 'out', 'f.txt')).existsSync(),
        isTrue,
        reason:
            'a root spelled through a symlink still downloads where it '
            'really is, never refused as an escape',
      );
    });

    test('a temp root under the symlinked /var (macOS) still round-trips', () {
      // On macOS /var is a symlink to /private/var and systemTemp lives under
      // it; the root and the file may be spelled in either form and must both
      // resolve inside. Linux has no /var -> /private/var link, so the
      // symlinked-root test above carries that case here.
      if (Platform.isLinux) return;
      final root = Directory.systemTemp.createTempSync('zci_var_');
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'f.txt')).writeAsStringSync('hi');

      expect(
        artifacts.upload(
          name: 'var',
          paths: <String>['f.txt'],
          repoRoot: root.path,
        ),
        <String>['f.txt'],
      );
    });

    test('a symlink into an allowed root is still uploadable', () {
      final allowed = Directory.systemTemp.createTempSync('zci_allowed_');
      addTearDown(() => allowed.deleteSync(recursive: true));
      File(p.join(allowed.path, 'payload.txt')).writeAsStringSync('payload');
      Link(p.join(repo.path, 'link.txt'))
          .createSync(p.join(allowed.path, 'payload.txt'));

      final staged = artifacts.upload(
        name: 'via-allowed',
        paths: <String>['link.txt'],
        repoRoot: repo.path,
        allowedRoots: <String>[allowed.path],
      );
      expect(
        staged,
        hasLength(1),
        reason: 'an allowed root is a legitimate source, not an escape',
      );
    });

    test(
      'a directory containing a symlink loop terminates without escaping',
      () {
        Directory(p.join(repo.path, 'loop')).createSync(recursive: true);
        File(p.join(repo.path, 'loop', 'real.txt')).writeAsStringSync('real');
        Link(p.join(repo.path, 'loop', 'back'))
            .createSync(p.join(repo.path, 'loop'));

        final staged = artifacts.upload(
          name: 'loop',
          paths: <String>['loop'],
          repoRoot: repo.path,
        );

        expect(
          staged,
          <String>['loop/real.txt'],
          reason:
              'the loop is not followed and the real file is still uploaded',
        );
      },
    );

    test('a direct broken symlink entry is skipped, not thrown', () {
      Link(p.join(repo.path, 'broken'))
          .createSync(p.join(repo.path, 'missing.txt'));

      expect(
        artifacts.upload(
          name: 'broken',
          paths: <String>['broken'],
          repoRoot: repo.path,
        ),
        isEmpty,
        reason:
            'a broken link has no target to upload; it is skipped like any '
            'other missing entry, never a raw FileSystemException',
      );
    });

    test('a direct symlink loop entry is skipped, not thrown', () {
      // A self-referential link is a genuine resolution loop (ELOOP), unlike
      // a link to its own directory, which resolves to that directory.
      Link(p.join(repo.path, 'loop')).createSync(p.join(repo.path, 'loop'));

      expect(
        artifacts.upload(
          name: 'loop-direct',
          paths: <String>['loop'],
          repoRoot: repo.path,
        ),
        isEmpty,
        reason:
            'a looping link cannot resolve to a target; it is skipped instead '
            'of throwing a raw FileSystemException',
      );
    });
  });
}
