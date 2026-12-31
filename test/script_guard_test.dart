import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/script_guard.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  group('interceptDestructiveCacheCommands', () {
    test('skips a standalone flutter clean but keeps the rest of the step', () {
      final result = interceptDestructiveCacheCommands('''
echo before
flutter clean
echo after
''');

      expect(result.skipped, <String>['flutter clean']);
      expect(result.script, isNot(contains('\nflutter clean\n')));
      expect(result.script, contains('echo before'));
      expect(result.script, contains('echo after'));
      expect(result.script, contains('SKIPPED-DESTRUCTIVE-CACHE-CMD'));
    });

    test('skips dart pub cache clean and flutter pub cache clean', () {
      final result = interceptDestructiveCacheCommands('''
dart pub cache clean --force
flutter pub cache clean
''');

      expect(result.skipped, <String>[
        'dart pub cache clean --force',
        'flutter pub cache clean',
      ]);
    });

    test('a mention inside a quoted string or a comment is not a command', () {
      const script = '''
echo "flutter clean"
# flutter clean
echo 'dart pub cache clean'
''';
      final result = interceptDestructiveCacheCommands(script);

      expect(result.skipped, isEmpty);
      expect(result.script, script);
    });

    test('a command chained with && is not standalone and is left alone', () {
      const script = 'flutter clean && dart pub get\n';
      final result = interceptDestructiveCacheCommands(script);

      expect(result.skipped, isEmpty);
      expect(result.script, script);
    });

    test('allowClean keeps every command', () {
      const script = 'flutter clean\n';
      final result = interceptDestructiveCacheCommands(
        script,
        allowClean: true,
      );

      expect(result.skipped, isEmpty);
      expect(result.script, script);
    });

    test('a destructive line inside a heredoc body is data, not a command', () {
      const script = "cat > notes.txt <<'EOF'\nflutter clean\nEOF\n";
      final result = interceptDestructiveCacheCommands(script);

      expect(result.skipped, isEmpty);
      expect(result.script, script);
    });

    test('the line after a heredoc closes is code again', () {
      const script =
          "cat > notes.txt <<'EOF'\nflutter clean\nEOF\nflutter clean\n";
      final result = interceptDestructiveCacheCommands(script);

      expect(result.skipped, <String>['flutter clean']);
      expect(result.script, contains('cat > notes.txt'));
      expect(result.script.split('\n')[1], 'flutter clean');
    });
  });

  group('applyTestConcurrency', () {
    test('caps a bare dart test', () {
      expect(applyTestConcurrency('dart test', 2), 'dart test -j 2');
    });

    test('caps a bare flutter test', () {
      expect(
        applyTestConcurrency('flutter test test/foo_test.dart', 2),
        'flutter test --concurrency=2 test/foo_test.dart',
      );
    });

    test('an explicit flag is not doubled', () {
      expect(applyTestConcurrency('dart test -j 4', 2), 'dart test -j 4');
      expect(applyTestConcurrency('dart test -j4', 2), 'dart test -j4');
      expect(
        applyTestConcurrency('flutter test --concurrency=4', 2),
        'flutter test --concurrency=4',
      );
      expect(applyTestConcurrency('flutter test -j 2', 2), 'flutter test -j 2');
      expect(applyTestConcurrency('flutter test -j2', 2), 'flutter test -j2');
    });

    test('a dart test line inside a heredoc is left alone', () {
      const script = "cat <<'EOF'\ndart test\nEOF\n";
      expect(applyTestConcurrency(script, 2), script);
    });

    test('other commands are untouched', () {
      expect(applyTestConcurrency('dart analyze', 2), 'dart analyze');
    });

    test('quoted separators ride along while both real runners get capped', () {
      const line =
          "echo \"a && b\" && dart test && echo 'c | d' && flutter test";

      expect(
        applyTestConcurrency(line, 2),
        'echo "a && b" && dart test -j 2 && echo \'c | d\' && '
        'flutter test --concurrency=2',
      );
    });
  });

  group('in the runner', () {
    late Directory repo;
    late Directory runnerTemp;

    const workflow = r'''
name: clean guard
on:
  pull_request:
jobs:
  clean:
    runs-on: ubuntu-latest
    steps:
      - name: clean then continue
        run: |
          flutter() { echo fake-clean > cleaned.txt; }
          flutter clean
          echo survived > survived.txt
''';

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_clean_');
      runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_cleant_');
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(workflow);
    });

    tearDown(() {
      repo.deleteSync(recursive: true);
      runnerTemp.deleteSync(recursive: true);
    });

    Future<JobResult> run({bool allowClean = false}) async {
      final parsed = WorkflowLoader(repo.path).loadAll().single;
      final plan = PlanBuilder(
        includeMutationSweeps: false,
        hostOs: 'linux',
      ).buildForWorkflow(parsed);
      final results = await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
        allowClean: allowClean,
      ).runPlan(plan);
      return results.single;
    }

    test(
      'the destructive line is skipped without making the job PARTIAL',
      () async {
        final result = await run();

        expect(result.status, 'PASS');
        expect(result.gaps, isEmpty);
        expect(File(p.join(repo.path, 'survived.txt')).existsSync(), isTrue);
        expect(File(p.join(repo.path, 'cleaned.txt')).existsSync(), isFalse);
        expect(
          result.steps.single.output.join('\n'),
          contains('SKIPPED-DESTRUCTIVE-CACHE-CMD'),
        );
      },
    );

    test('--allow-clean lets the line run', () async {
      final result = await run(allowClean: true);

      expect(File(p.join(repo.path, 'cleaned.txt')).existsSync(), isTrue);
      expect(result.status, 'PASS');
    });
  });

  group('applyTestTimeout', () {
    test('adds the timeout to a bare dart test and a flutter test', () {
      expect(applyTestTimeout('dart test', '90s'), 'dart test --timeout 90s');
      expect(
        applyTestTimeout('flutter test --concurrency=2', '90s'),
        'flutter test --timeout 90s --concurrency=2',
      );
    });

    test('keeps the rest of the command, flags included', () {
      expect(
        applyTestTimeout('dart test --coverage=cov -j 2 test', '90s'),
        'dart test --timeout 90s --coverage=cov -j 2 test',
      );
    });

    test('a command that already names its timeout is respected', () {
      for (final line in <String>[
        'dart test --timeout=30s',
        'dart test --timeout 30s',
        'flutter test --timeout=2x',
      ]) {
        expect(applyTestTimeout(line, '90s'), line, reason: line);
      }
    });

    test('a quoted command is not a command', () {
      expect(applyTestTimeout('echo "dart test"', '90s'), 'echo "dart test"');
      expect(applyTestTimeout('# dart test', '90s'), '# dart test');
    });

    test('a quoted literal is not rewritten when real code follows it', () {
      expect(
        applyTestTimeout('echo "dart test" && dart test', '90s'),
        'echo "dart test" && dart test --timeout 90s',
      );
    });

    test('a multi-segment line caps each real runner once', () {
      const line =
          "echo \"a && b\" && dart test && echo 'c | d' && flutter test";

      expect(
        applyTestTimeout(line, '90s'),
        'echo "a && b" && dart test --timeout 90s && echo \'c | d\' && '
        'flutter test --timeout 90s',
      );
    });

    test('a heredoc body is data, not code', () {
      const script = 'cat <<EOF\ndart test\nEOF\ndart test\n';
      final rewritten = applyTestTimeout(script, '90s');
      expect(rewritten.split('\n')[1], 'dart test');
      expect(rewritten.split('\n')[3], 'dart test --timeout 90s');
    });

    test('a line naming no test command is left alone', () {
      expect(applyTestTimeout('dart analyze', '90s'), 'dart analyze');
      expect(applyTestTimeout('dart run test', '90s'), 'dart run test');
    });

    test('a non-positive or empty timeout is no rewrite', () {
      expect(applyTestTimeout('dart test', ''), 'dart test');
      expect(applyTestTimeout('dart test', '   '), 'dart test');
    });
  });

  group('mutation edges', () {
    group('quoting and comments', () {
      test('a quoted command is not a command', () {
        expect(applyTestConcurrency('echo "dart test"', 2), 'echo "dart test"');
        expect(applyTestConcurrency("echo 'dart test'", 2), "echo 'dart test'");
      });

      test('a quoted literal is not rewritten when real code follows it', () {
        expect(
          applyTestConcurrency('echo "dart test" && dart test', 2),
          'echo "dart test" && dart test -j 2',
        );
        expect(
          applyTestConcurrency("echo 'flutter test' ; flutter test", 2),
          "echo 'flutter test' ; flutter test --concurrency=2",
        );
      });

      test('an escaped quote does not close a double-quoted string', () {
        const script = r'echo "a \" dart test"';
        expect(applyTestConcurrency(script, 2), script);
      });

      test('a comment is not code', () {
        expect(
          applyTestConcurrency('echo x # dart test', 2),
          'echo x # dart test',
        );
        expect(applyTestConcurrency('# dart test', 2), '# dart test');
      });

      test('a hash inside a word is literal', () {
        expect(
          applyTestConcurrency('echo x# dart test', 2),
          'echo x# dart test -j 2',
        );
      });

      test('code after a closed string is code again', () {
        expect(
          applyTestConcurrency('echo "x" dart test', 2),
          'echo "x" dart test -j 2',
        );
      });

      test('a backslash escapes the next character', () {
        expect(
          applyTestConcurrency(r'echo \# dart test', 2),
          r'echo \# dart test -j 2',
        );
      });
    });

    group('heredocs', () {
      test(
        'a heredoc body is data, however long, and ends at its delimiter',
        () {
          const script = 'cat <<EOF\nfoo\nflutter clean\nEOF\nflutter clean\n';
          final result = interceptDestructiveCacheCommands(script);
          expect(result.skipped, <String>['flutter clean']);
          expect(result.script.split('\n')[2], 'flutter clean');
        },
      );

      test('a tab-stripped heredoc closes on a tab-indented delimiter', () {
        const script = 'cat <<-EOF\n\tflutter clean\n\tEOF\nflutter clean\n';
        final result = interceptDestructiveCacheCommands(script);
        expect(result.skipped, <String>['flutter clean']);
      });

      test('a quoted heredoc delimiter opens the same heredoc', () {
        for (final opener in <String>["<<'EOF'", '<<"EOF"']) {
          final script = 'cat $opener\nflutter clean\nEOF\n';
          expect(
            interceptDestructiveCacheCommands(script).skipped,
            isEmpty,
            reason: opener,
          );
        }
      });

      test('a delimiter ends at a separator', () {
        for (final separator in <String>[';', '|', '&', '(', ')', '<', '>']) {
          final script = 'cat <<EOF${separator}echo done\nflutter clean\nEOF\n';
          expect(
            interceptDestructiveCacheCommands(script).skipped,
            isEmpty,
            reason: separator,
          );
        }
      });

      test('a heredoc inside a string or a comment does not open one', () {
        for (final line in <String>['echo "cat <<EOF"', '# cat <<EOF']) {
          final script = '$line\nflutter clean\n';
          expect(interceptDestructiveCacheCommands(script).skipped, <String>[
            'flutter clean',
          ], reason: line);
        }
      });

      test('a delimiter keeps a character a separator list once lacked', () {
        const script = 'cat <<E!OF\nflutter clean\nE\nflutter clean\nE!OF\n';
        expect(interceptDestructiveCacheCommands(script).skipped, isEmpty);
      });
    });

    group('standalone destructive commands', () {
      test('flags after the command are allowed', () {
        final result = interceptDestructiveCacheCommands(
          'flutter clean --verbose\nflutter pub cache clean -v\n',
        );
        expect(result.skipped, <String>[
          'flutter clean --verbose',
          'flutter pub cache clean -v',
        ]);
      });

      test('an extra word makes it not standalone', () {
        const script = 'dart pub cache clean --force extra\n';
        expect(interceptDestructiveCacheCommands(script).skipped, isEmpty);
      });

      test('surrounding whitespace does not stop the match', () {
        expect(
          interceptDestructiveCacheCommands('  flutter clean  \n').skipped,
          <String>['flutter clean'],
        );
      });
    });
  });

  group('issue 325: arithmetic shift and chained test commands', () {
    test('an arithmetic bit-shift is not a heredoc: the dart test after it is capped', () {
      expect(
        applyTestConcurrency('(( x = 1 << 4 ))\ndart test', 2),
        '(( x = 1 << 4 ))\ndart test -j 2',
      );
    });

    test('a flutter clean after an arithmetic bit-shift is still skipped', () {
      final result = interceptDestructiveCacheCommands(
        '(( x = 1 << 4 ))\nflutter clean\n',
      );
      expect(result.skipped, <String>['flutter clean']);
      expect(
        result.script,
        contains('SKIPPED-DESTRUCTIVE-CACHE-CMD: flutter clean'),
      );
      expect(result.script, contains('(( x = 1 << 4 ))'));
    });

    test('dart test && dart test caps both segments', () {
      expect(
        applyTestConcurrency('dart test && dart test', 2),
        'dart test -j 2 && dart test -j 2',
      );
      expect(
        applyTestTimeout('dart test && dart test', '90s'),
        'dart test --timeout 90s && dart test --timeout 90s',
      );
    });

    test('an explicit -j on the first segment does not leak to the second', () {
      expect(
        applyTestConcurrency('dart test -j 1 && dart test', 2),
        'dart test -j 1 && dart test -j 2',
      );
    });

    test('dart test && flutter test caps each with its own runner flag', () {
      expect(
        applyTestConcurrency('dart test && flutter test', 2),
        'dart test -j 2 && flutter test --concurrency=2',
      );
    });

    test('a real heredoc body is still untouched (negative control)', () {
      const script = 'cat <<EOF\ndart test\nEOF\n';
      expect(applyTestConcurrency(script, 2), script);
      expect(applyTestTimeout(script, '90s'), script);
    });

    test('chained with ; || and | caps each segment', () {
      expect(
        applyTestConcurrency('dart test ; dart test', 2),
        'dart test -j 2 ; dart test -j 2',
      );
      expect(
        applyTestConcurrency('dart test || dart test', 2),
        'dart test -j 2 || dart test -j 2',
      );
      expect(
        applyTestConcurrency('dart test | dart test', 2),
        'dart test -j 2 | dart test -j 2',
      );
    });

    test('an escaped separator is not a command separator', () {
      expect(
        applyTestConcurrency(r'dart test \; dart test', 2),
        r'dart test -j 2 \; dart test',
      );
    });

    test('a heredoc after arithmetic on the same line still closes (arithDepth decrements)', () {
      const script = '(( x = 1 )) <<EOF\ndart test\nEOF\n';
      expect(applyTestConcurrency(script, 2), script);
      expect(applyTestTimeout(script, '90s'), script);
    });
  });
}
