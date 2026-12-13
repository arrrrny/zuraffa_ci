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
      final result =
          interceptDestructiveCacheCommands(script, allowClean: true);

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
    });

    test('a dart test line inside a heredoc is left alone', () {
      const script = "cat <<'EOF'\ndart test\nEOF\n";
      expect(applyTestConcurrency(script, 2), script);
    });

    test('other commands are untouched', () {
      expect(applyTestConcurrency('dart analyze', 2), 'dart analyze');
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
      final plan = PlanBuilder(includeMutationSweeps: false, hostOs: 'linux')
          .buildForWorkflow(parsed);
      final results = await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
        allowClean: allowClean,
      ).runPlan(plan);
      return results.single;
    }

    test('the destructive line is skipped without making the job PARTIAL',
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
    });

    test('--allow-clean lets the line run', () async {
      final result = await run(allowClean: true);

      expect(File(p.join(repo.path, 'cleaned.txt')).existsSync(), isTrue);
      expect(result.status, 'PASS');
    });
  });
}
