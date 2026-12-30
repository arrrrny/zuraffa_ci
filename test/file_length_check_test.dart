import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory root;
  late List<String> lines;

  /// Writes [content] to [rel] under [root], creating parents.
  void write(String rel, String content) {
    final file = File(p.join(root.path, rel));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  /// A file of exactly [count] newline characters (the POSIX wc -l count).
  String fileWithLines(int count) => List.filled(count, 'x\n').join();

  FileLengthCheck check() => FileLengthCheck(root: root.path, emit: lines.add);

  String output() => lines.join('\n');

  /// Runs the check with [args] and returns the exit code.
  Future<int> run(List<String> args) => check().run(args);

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_file_length_');
    lines = <String>[];
  });

  tearDown(() => root.deleteSync(recursive: true));

  group('boundary: the ceiling', () {
    test('exactly 600 lines passes the default ceiling', () async {
      write('lib/ok.dart', fileWithLines(600));
      expect(await run(<String>[]), 0, reason: output());
      expect(output(), contains('OK'));
    });

    test('601 lines fails the default ceiling', () async {
      write('lib/over.dart', fileWithLines(601));
      expect(await run(<String>[]), 1, reason: output());
      expect(output(), contains('lib/over.dart'));
      expect(output(), contains('601 lines exceeds the 600-line ceiling'));
    });

    test('a custom ceiling: N passes, N+1 fails', () async {
      write('lib/exactly.dart', fileWithLines(10));
      write('lib/over.dart', fileWithLines(11));
      expect(await run(<String>['--max-lines', '10']), 1, reason: output());
      lines.clear();
      write('lib/over.dart', fileWithLines(10));
      expect(await run(<String>['--max-lines', '10']), 0, reason: output());
    });

    test('a file of exactly N with a custom ceiling passes at N', () async {
      write('lib/exactly.dart', fileWithLines(7));
      expect(await run(<String>['--max-lines', '7']), 0, reason: output());
    });
  });

  group('counting rule: POSIX wc -l (newline count)', () {
    test('a file without a trailing newline counts one line fewer', () async {
      // 5 visual lines, 4 newlines -> wc -l says 4.
      write('lib/no-trailing.dart', 'a\nb\nc\nd\ne');
      expect(await run(<String>['--max-lines', '4']), 0, reason: output());
      expect(await run(<String>['--max-lines', '3']), 1, reason: output());
    });

    test('a file with a trailing newline counts every line', () async {
      write('lib/trailing.dart', 'a\nb\nc\nd\ne\n');
      expect(await run(<String>['--max-lines', '5']), 0, reason: output());
      expect(await run(<String>['--max-lines', '4']), 1, reason: output());
    });
  });

  group('default excludes skip generated output', () {
    test('generated suffixes are skipped by default', () async {
      write('lib/model.dart', fileWithLines(10));
      write('lib/model.g.dart', fileWithLines(5000));
      write('lib/model.zorphy.dart', fileWithLines(5000));
      write('lib/model.zorphy2.dart', fileWithLines(5000));
      write('lib/model.g.theme.dart', fileWithLines(5000));
      write('lib/model.freezed.dart', fileWithLines(5000));
      write('lib/oss_licenses.dart', fileWithLines(5000));
      expect(await run(<String>[]), 0, reason: output());
      expect(output(), contains('scanned=1 excluded=6'));
    });

    test('a hand-written file is never silently excluded', () async {
      write('lib/handwritten.dart', fileWithLines(900));
      write('lib/thing.g.dart', fileWithLines(900));
      expect(await run(<String>[]), 1, reason: output());
      expect(output(), contains('lib/handwritten.dart'));
      expect(output(), isNot(contains('lib/thing.g.dart')));
    });

    test('--exclude adds patterns on top of the defaults', () async {
      write('lib/keep.dart', fileWithLines(10));
      write('lib/vendor.dart', fileWithLines(5000));
      expect(
        await run(<String>['--exclude', 'lib/vendor.dart']),
        0,
        reason: output(),
      );
      expect(output(), contains('scanned=1 excluded=1'));
    });
  });

  group('roots and globs', () {
    test('default root is lib', () async {
      write('lib/in.dart', fileWithLines(3));
      write('outside/out.dart', fileWithLines(3));
      expect(await run(<String>[]), 0, reason: output());
      expect(output(), contains('scanned=1'));
    });

    test('a glob root expands across packages', () async {
      write('packages/a/lib/a.dart', fileWithLines(3));
      write('packages/b/lib/b.dart', fileWithLines(3));
      expect(
        await run(<String>['--roots', 'packages/*/lib']),
        0,
        reason: output(),
      );
      expect(output(), contains('scanned=2'));
    });

    test('a csv root list is scanned', () async {
      write('lib/a.dart', fileWithLines(3));
      write('other/b.dart', fileWithLines(3));
      expect(await run(<String>['--roots', 'lib,other']), 0, reason: output());
      expect(output(), contains('scanned=2'));
    });

    test('a single-file root is accepted', () async {
      write('lib/one.dart', fileWithLines(3));
      expect(
        await run(<String>['--roots', 'lib/one.dart']),
        0,
        reason: output(),
      );
      expect(output(), contains('scanned=1'));
    });

    test('a symlinked root scans its target instead of exiting 2', () async {
      write('lib/a.dart', fileWithLines(10));
      write('lib/over.dart', fileWithLines(701));
      Link(p.join(root.path, 'linklib')).createSync(p.join(root.path, 'lib'));
      expect(await run(<String>['--roots', 'linklib']), 1, reason: output());
      expect(output(), contains('scanned=2'));
      expect(output(), contains('lib/over.dart'));
      expect(output(), contains('701 lines exceeds the 600-line ceiling'));
    });

    test('a ? glob root matches files with one character per ?', () async {
      write('scratch/lib/a.dart', fileWithLines(3));
      write('scratch/lib/b.dart', fileWithLines(3));
      expect(
        await run(<String>['--roots', 'scratch/lib/?.dart']),
        0,
        reason: output(),
      );
      expect(output(), contains('scanned=2'));
    });

    test('a ? glob root matches exactly one character per ?', () async {
      write('scratch/lib/a.dart', fileWithLines(3));
      write('scratch/lib/ab.dart', fileWithLines(3));
      expect(
        await run(<String>['--roots', 'scratch/lib/?.dart']),
        0,
        reason: output(),
      );
      expect(output(), contains('scanned=1'));
    });
  });

  group('exit 2: fail closed on config errors and empty scans', () {
    test('a missing literal root exits 2', () async {
      expect(
        await run(<String>['--roots', 'does/not/exist']),
        2,
        reason: output(),
      );
    });

    test(
      'a glob root matching nothing exits 2 when it is the only root',
      () async {
        expect(
          await run(<String>['--roots', 'no/such/dir/*']),
          2,
          reason: output(),
        );
      },
    );

    test('a root with no non-excluded files exits 2', () async {
      write('lib/only.g.dart', fileWithLines(5000));
      expect(await run(<String>[]), 2, reason: output());
    });

    test('an empty root directory exits 2', () async {
      Directory(p.join(root.path, 'empty')).createSync();
      expect(await run(<String>['--roots', 'empty']), 2, reason: output());
    });

    test('--max-lines 0 exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      expect(await run(<String>['--max-lines', '0']), 2, reason: output());
    });

    test('--max-lines negative exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      expect(await run(<String>['--max-lines', '-1']), 2, reason: output());
    });

    test('--max-lines non-integer exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      expect(await run(<String>['--max-lines', 'abc']), 2, reason: output());
    });

    test('an invalid --format exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      expect(await run(<String>['--format', 'yaml']), 2, reason: output());
    });

    test('a missing allowlist file exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      expect(
        await run(<String>['--allowlist', 'nope.txt']),
        2,
        reason: output(),
      );
      expect(output(), contains('is missing'));
      expect(output(), isNot(contains('or unreadable')));
    });

    test('a malformed allowlist exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      write('allowlist.txt', 'this-is-not-two-columns\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
      expect(output(), contains('is malformed'));
    });

    test('--help exits 0 and mentions the ceiling', () async {
      final code = await check().run(<String>['--help']);
      expect(code, 0);
      expect(output(), contains('--max-lines'));
    });
  });

  group('allowlist is a ratchet: stale, shrunk, over-baseline', () {
    test('a file over the ceiling inside its baseline passes', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', 'lib/big.dart 700\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        0,
        reason: output(),
      );
    });

    test('a non-allowlisted file over the ceiling fails', () async {
      write('lib/big.dart', fileWithLines(700));
      expect(await run(<String>[]), 1, reason: output());
      expect(output(), contains('lib/big.dart'));
    });

    test('a stale allowlist entry (file gone) exits 1', () async {
      write('lib/other.dart', fileWithLines(3));
      write('allowlist.txt', 'lib/gone.dart 500\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        1,
        reason: output(),
      );
      expect(output(), contains('stale'));
    });

    test(
      'an allowlisted file now at or below the ceiling exits 1 (shrink)',
      () async {
        write('lib/big.dart', fileWithLines(100));
        write('allowlist.txt', 'lib/big.dart 700\n');
        expect(
          await run(<String>['--allowlist', 'allowlist.txt']),
          1,
          reason: output(),
        );
        expect(output(), contains('remove the allowlist entry'));
      },
    );

    test(
      'a file that grows past its baseline exits 1 (over-baseline)',
      () async {
        write('lib/big.dart', fileWithLines(701));
        write('allowlist.txt', 'lib/big.dart 700\n');
        expect(
          await run(<String>['--allowlist', 'allowlist.txt']),
          1,
          reason: output(),
        );
        expect(output(), contains('exceeds its allowlist baseline of 700'));
      },
    );

    test(
      'an allowlisted file over the ceiling but within baseline passes',
      () async {
        write('lib/big.dart', fileWithLines(650));
        write('lib/ok.dart', fileWithLines(4));
        write('allowlist.txt', 'lib/big.dart 700\n');
        expect(
          await run(<String>['--allowlist', 'allowlist.txt']),
          0,
          reason: output(),
        );
      },
    );

    test('allowlist comments and blank lines are ignored', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', '# ratchet\n\nlib/big.dart 700\n   \n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        0,
        reason: output(),
      );
    });

    test('a malformed allowlist line (one column) exits 2', () async {
      write('lib/a.dart', fileWithLines(3));
      write('allowlist.txt', 'lib/a.dart\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
    });
  });

  group('deterministic output', () {
    test('json is identical across runs and sorted by path', () async {
      write('lib/z.dart', fileWithLines(701));
      write('lib/a.dart', fileWithLines(702));
      write('lib/m.dart', fileWithLines(3));
      expect(await run(<String>['--format', 'json']), 1, reason: output());
      final first = output();
      lines.clear();
      expect(await run(<String>['--format', 'json']), 1, reason: output());
      expect(output(), first, reason: 'json must be deterministic');
      final paths = _jsonPaths(first);
      expect(paths, [
        'lib/a.dart',
        'lib/z.dart',
      ], reason: 'issues sorted by path; clean file m.dart omitted');
      expect(paths, paths..sort());
    });

    test('json contains no absolute paths or timestamps', () async {
      write('lib/a.dart', fileWithLines(701));
      await run(<String>['--format', 'json']);
      final out = output();
      expect(out.contains(root.path), isFalse, reason: 'no absolute paths');
      expect(
        RegExp(r'\d{4}-\d{2}-\d{2}').hasMatch(out),
        isFalse,
        reason: 'no timestamps',
      );
    });

    test('text output lists issues sorted by path', () async {
      write('lib/z.dart', fileWithLines(701));
      write('lib/a.dart', fileWithLines(702));
      await run(<String>[]);
      final z = output().indexOf('lib/z.dart');
      final a = output().indexOf('lib/a.dart');
      expect(a, lessThan(z));
    });
  });

  group('exit 0 with a clean tree', () {
    test('all files within the ceiling exits 0', () async {
      write('lib/a.dart', fileWithLines(10));
      write('lib/sub/b.dart', fileWithLines(20));
      expect(await run(<String>[]), 0, reason: output());
      expect(output(), contains('OK: all 2 file(s)'));
    });
  });

  group('hardening: allowlist entries', () {
    test('a duplicate allowlist entry exits 2', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', 'lib/big.dart 700\nlib/big.dart 700\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
      expect(output(), contains('contains duplicate entry "lib/big.dart"'));
    });

    test('a zero baseline exits 2', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', 'lib/big.dart 0\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
      expect(
        output(),
        contains('has non-positive baseline for "lib/big.dart"'),
      );
    });

    test('a negative baseline exits 2', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', 'lib/big.dart -5\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
      expect(
        output(),
        contains('has non-positive baseline for "lib/big.dart"'),
      );
    });

    test('an allowlist entry that escapes the root exits 2', () async {
      write('lib/big.dart', fileWithLines(700));
      write('allowlist.txt', '../outside.dart 700\n');
      expect(
        await run(<String>['--allowlist', 'allowlist.txt']),
        2,
        reason: output(),
      );
      expect(output(), contains('escapes repository root: "../outside.dart"'));
    });

    test(
      'an allowlist entry that is a symlink to a file outside the root exits 2',
      () async {
        final outsideDir = Directory(
          p.join(root.parent.path, 'outside_${root.path.hashCode}'),
        )..createSync();
        addTearDown(() => outsideDir.deleteSync(recursive: true));
        File(p.join(outsideDir.path, 'escape.dart'))
            .writeAsStringSync(fileWithLines(700));
        write('lib/big.dart', fileWithLines(700));
        Link(p.join(root.path, 'lib', 'escape_link.dart'))
            .createSync(p.join(outsideDir.path, 'escape.dart'));
        write('allowlist.txt', 'lib/big.dart 700\nlib/escape_link.dart 700\n');
        expect(
          await run(<String>['--allowlist', 'allowlist.txt']),
          2,
          reason: output(),
        );
        expect(
          output(),
          contains('escapes repository root: "lib/escape_link.dart"'),
        );
      },
    );
  });

  group('hardening: overlapping roots and symlink cycles', () {
    test('overlapping roots scan and report each file once', () async {
      write('lib/a.dart', fileWithLines(700));
      write('lib/src/b.dart', fileWithLines(700));
      expect(
        await run(<String>['--roots', 'lib,lib/src']),
        1,
        reason: output(),
      );
      expect(output(), contains('scanned=2'));
      expect(output(), contains('lib/a.dart'));
      expect(output(), contains('lib/src/b.dart'));
      expect(
        output().split('lib/src/b.dart').length - 1,
        1,
        reason: 'lib/src/b.dart reported once, not once per overlapping root',
      );
    });

    test(
      'a symlink cycle inside lib terminates and does not follow the link',
      () async {
        write('lib/a.dart', fileWithLines(3));
        Link(p.join(root.path, 'lib', 'loop'))
            .createSync(p.join(root.path, 'lib'));
        expect(await run(<String>[]), 0, reason: output());
        expect(output(), contains('scanned=1'));
        expect(output(), isNot(contains('lib/loop')));
      },
    );
  });

  group(
    'the repository gate: this checkout\'s own lib/src is within the ceiling',
    () {
      test('the real lib/src passes the 600-line ceiling', () async {
        final packageRoot = await _packageRoot();
        lines.clear();
        final code = await FileLengthCheck(
          root: packageRoot,
          emit: lines.add,
        ).run(<String>['--roots', 'lib/src', '--format', 'text']);
        expect(code, 0, reason: output());
        expect(output(), contains('OK'));
      });
    },
  );
}

/// The package root, resolved from the package URI rather than the process
/// working directory (tests may run with a different cwd).
Future<String> _packageRoot() async {
  final resolved = await Isolate.resolvePackageUri(
    Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
  );
  return Directory(resolved!.toFilePath()).parent.parent.path;
}

/// The `path` fields of the JSON issues array, in output order.
List<String> _jsonPaths(String json) {
  final decoded = jsonDecode(json) as Map<String, Object?>;
  final issues = decoded['issues'] as List;
  return [for (final issue in issues) issue['path'] as String];
}
