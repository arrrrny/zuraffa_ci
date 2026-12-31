import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory temp;
  late ExpressionContext context;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('zuraffa_ci_expr_');
    context = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      baseBranch: 'master',
      headBranch: 'feat/x',
      commit: 'abc123',
      eventName: 'pull_request',
      workflowFile: 'ci.yaml',
      matrix: const <String, String>{'sdk': '3.5'},
      env: const <String, String>{'PACKAGE': 'zorphy'},
      needsOutputs: const <String, Map<String, String>>{
        'scope': <String, String>{'sweep': 'true'},
      },
    );
  });

  tearDown(() => temp.deleteSync(recursive: true));

  test('expands the contexts a local run can supply', () {
    expect(context.expand(r'base=${{ github.base_ref }}'), 'base=master');
    expect(context.expand(r'head=${{ github.head_ref }}'), 'head=feat/x');
    expect(context.expand(r'sha=${{ github.sha }}'), 'sha=abc123');
    expect(context.expand(r'sdk=${{ matrix.sdk }}'), 'sdk=3.5');
    expect(context.expand(r'pkg=${{ env.PACKAGE }}'), 'pkg=zorphy');
    expect(context.expand(r'ws=${{ github.workspace }}'), 'ws=/repo');
    expect(context.expand(r'tmp=${{ runner.temp }}'), 'tmp=${temp.path}');
  });

  test('expands compound expressions bounded by function calls', () {
    expect(
      context.expand(r"${{ contains('ab', 'a') && contains('cd', 'c') }}"),
      'true',
    );
    expect(context.expand(r"${{ fromJSON('1') == fromJSON('1') }}"), 'true');
  });

  test('a top-level condition function expands as a value', () {
    // Only fromJSON/toJSON/hashFiles are evaluated on the direct function
    // path; contains/startsWith/endsWith/always belong to the condition
    // parser and must expand even when they are the whole expression.
    expect(context.expand(r"${{ contains('foobar', 'bar') }}"), 'true');
    expect(
      context.expand(r"${{ startsWith('refs/heads/main', 'refs/heads/') }}"),
      'true',
    );
    expect(context.expand(r"${{ endsWith('a/b.dart', '.dart') }}"), 'true');
    expect(context.expand(r'${{ always() }}'), 'true');
  });

  test('function arguments in run: expansion preserve operand values', () {
    final ctx = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      env: const <String, String>{'A': '{"k":1}', 'B': '{"k":2}'},
    );
    // Top level: the argument is re-expanded by _resolveArgument in value
    // mode, so the operand value survives.
    expect(ctx.expand(r"${{ fromJSON(env.A || env.B) }}"), '{"k":1}');
    // Nested in a compound: parseValue evaluates the call's arguments in
    // BOOL mode, collapsing `env.A || env.B` to true and feeding
    // fromJSON('true') — the operand values must survive instead.
    expect(
      ctx.expand(r"${{ contains(fromJSON(env.A || env.B), 'k') && true }}"),
      'true',
    );
  });

  test('expands a needs output the earlier job recorded', () {
    expect(
      context.expand(r'required=${{ needs.scope.outputs.sweep }}'),
      'required=true',
    );
  });

  test('names the matrix slot and the job total', () {
    expect(context.expand(r'index=${{ strategy.job-index }}'), 'index=0');
    expect(context.expand(r'total=${{ strategy.job-total }}'), 'total=1');
  });

  test('a needs/steps id may carry uppercase letters and digits', () {
    // The id class is [A-Za-z0-9_-]: a mutation that drops a range still
    // matches lowercase ids, so the test uses the characters that pin each
    // range: uppercase B and digit 1.
    final withOutputs = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      needsOutputs: const <String, Map<String, String>>{
        'B1': <String, String>{'out1': 'needs-value'},
      },
      stepsOutputs: const <String, Map<String, String>>{
        'B1': <String, String>{'out1': 'steps-value'},
      },
    );

    expect(withOutputs.expand(r'${{ needs.B1.outputs.out1 }}'), 'needs-value');
    expect(withOutputs.expand(r'${{ steps.B1.outputs.out1 }}'), 'steps-value');
  });

  test('runner.os names the host OS, not a hardcoded Linux', () {
    final expected = switch (Platform.operatingSystem) {
      'macos' => 'macOS',
      'windows' => 'Windows',
      _ => 'Linux',
    };
    expect(context.expand(r'os=${{ runner.os }}'), 'os=$expected');
  });

  test('resolves the event being simulated', () {
    expect(
      context.expand(r'event=${{ github.event_name }}'),
      'event=pull_request',
    );
  });

  test('reads an output the previous step of the same job wrote', () {
    final withSteps = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      stepsOutputs: const <String, Map<String, String>>{
        'emit': <String, String>{'run': 'true'},
      },
    );

    expect(withSteps.expand(r'run=${{ steps.emit.outputs.run }}'), 'run=true');
    // A step that never wrote the output is unsupported, not empty: an empty
    // value would silently look like "skip".
    expect(
      () => withSteps.expand(r'${{ steps.emit.outputs.absent }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('resolves the pushed range a scope decision keys on', () {
    final withRange = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      eventBefore: 'def456',
    );

    expect(
      withRange.expand(r'before=${{ github.event.before }}'),
      'before=def456',
    );
    // A pull_request run carries no `before`, so the field stays unsupported
    // rather than expanding to an empty range that would judge nothing.
    expect(
      () => ExpressionContext(
        repoRoot: '/repo',
        runnerTemp: temp,
      ).expand(r'${{ github.event.before }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('leaves text without an expression untouched', () {
    expect(context.expand('dart test'), 'dart test');
    expect(context.expand(r'a $ not an expression'), r'a $ not an expression');
  });

  test('an unsupplied context throws instead of expanding to nothing', () {
    expect(
      () => context.expand(r'shard=${{ matrix.shard }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r'pr=${{ github.event.pull_request.number }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r'absent=${{ needs.scope.outputs.other }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r'missing=${{ env.ABSENT }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('an id containing + is not a valid needs/steps id', () {
    // The id class is [A-Za-z0-9_-]: a mutation that widens it to include `+`
    // would resolve this key, so the key exists and must stay unreachable.
    final tricky = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      needsOutputs: const <String, Map<String, String>>{
        'a+b': <String, String>{'k': 'v'},
      },
      stepsOutputs: const <String, Map<String, String>>{
        'a+b': <String, String>{'k': 'v'},
      },
    );

    expect(
      () => tricky.expand(r'${{ needs.a+b.outputs.k }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => tricky.expand(r'${{ steps.a+b.outputs.k }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('expands several expressions in one string', () {
    expect(
      context.expand(r'${{ github.base_ref }}/${{ matrix.sdk }}'),
      'master/3.5',
    );
  });

  test('action_path exists only inside a composite action', () {
    expect(
      () => context.expand(r'${{ github.action_path }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    final inside = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      actionPath: '/repo/.github/actions/x',
    );
    expect(
      inside.expand(r'${{ github.action_path }}'),
      '/repo/.github/actions/x',
    );
  });

  test('inputs resolve, and an unsupplied one is the empty string', () {
    final withInputs = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      inputs: const <String, String>{'name': 'value'},
    );
    expect(withInputs.expand(r'${{ inputs.name }}'), 'value');
    expect(withInputs.expand(r'${{ inputs.missing }}'), '');
  });

  test('secrets resolve, and an unset one is recorded', () {
    expect(context.expand(r'${{ secrets.MISSING }}'), '');
    expect(context.unsetSecretsRead, contains('MISSING'));

    final withSecret = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      secrets: const <String, String>{'TOKEN': 'abc'},
    );
    expect(withSecret.expand(r'${{ secrets.TOKEN }}'), 'abc');
    expect(withSecret.unsetSecretsRead, isEmpty);
  });

  test('a secret name resolves case-insensitively, like GitHub Actions', () {
    final withSecret = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      secrets: const <String, String>{'Token': 'abc'},
    );

    expect(withSecret.expand(r'${{ secrets.token }}'), 'abc');
    expect(withSecret.expand(r'${{ secrets.TOKEN }}'), 'abc');
    expect(withSecret.unsetSecretsRead, isEmpty);
  });

  test('github.ref and github.ref_name follow the simulated event', () {
    expect(
      context.expand(r'ref=${{ github.ref }}'),
      'ref=refs/pull/local/merge',
    );
    expect(context.expand(r'name=${{ github.ref_name }}'), 'name=local/merge');

    final push = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      eventName: 'push',
      headBranch: 'feat/x',
    );
    expect(push.expand(r'${{ github.ref }}'), 'refs/heads/feat/x');
    expect(push.expand(r'${{ github.ref_name }}'), 'feat/x');

    // A run that names no branch has no ref: unsupported, never `refs/heads/`.
    final nameless = ExpressionContext(repoRoot: '/repo', runnerTemp: temp);
    expect(
      () => nameless.expand(r'${{ github.ref }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => nameless.expand(r'${{ github.ref_name }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('vars resolve, and an undefined one is the empty string', () {
    final withVars = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      vars: const <String, String>{'FLAVOR': 'prod'},
    );

    expect(withVars.expand(r'${{ vars.FLAVOR }}'), 'prod');
    expect(withVars.expand(r'${{ vars.MISSING }}'), '');
  });

  test('fromJSON decodes and toJSON re-encodes', () {
    expect(context.expand(r"${{ fromJSON('true') }}"), 'true');
    expect(context.expand(r"${{ fromJSON('3.5') }}"), '3.5');
    expect(context.expand(r"${{ fromJSON('null') }}"), 'null');
    expect(context.expand(r'''${{ fromJSON('["a","b"]') }}'''), '["a","b"]');
    expect(context.expand(r'''${{ fromJSON('{"k":1}') }}'''), '{"k":1}');
    // A JSON string is the string itself, not its JSON encoding.
    expect(context.expand(r'''${{ fromJSON('"plain"') }}'''), 'plain');
    // A JSON number can overflow to a non-finite double: jsonEncode rejects
    // Infinity, so the string form is kept (GitHub's JSON.parse also yields
    // Infinity for 1e400).
    expect(context.expand(r"${{ fromJSON('1e400') }}"), 'Infinity');
    expect(context.expand(r"${{ toJSON('true') }}"), 'true');
    expect(context.expand(r"${{ toJSON('plain') }}"), '"plain"');
  });

  test('a push that names only a base branch still has a ref', () {
    // The base branch is the fallback when no head is named: a flipped `&&`
    // or `if` there drops it and github.ref disappears.
    final push = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      eventName: 'push',
      baseBranch: 'master',
    );

    expect(push.expand(r'${{ github.ref }}'), 'refs/heads/master');
    expect(push.expand(r'${{ github.ref_name }}'), 'master');
  });

  test('a call name pins each range of its character class', () {
    // The name class is [A-Za-z_][A-Za-z0-9_-]: each range is pinned by the
    // character only it admits. A name-shaped call that is not one of the
    // direct functions resolves through the condition parser, whose unknown
    // name reports the whole expression.
    for (final name in <String>['Bfunc', 'a1func', 'a-bfunc']) {
      expect(
        () => context.expand('\${{ $name(absent.value) }}'),
        throwsA(
          isA<UnsupportedExpression>().having(
            (error) => error.expression,
            'expression',
            '$name(absent.value)',
          ),
        ),
        reason: '$name must be routed to the condition parser',
      );
    }
  });

  test('a comma inside quotes stays inside one argument', () {
    // The quote toggle is what makes the splitter ignore the comma: a quote
    // that stops short-circuiting the depth check would split here.
    expect(context.expand(r"${{ fromJSON('[1,2]') }}"), '[1,2]');
  });

  test('a nested call keeps its own arguments together', () {
    // hashFiles takes any number of patterns. The comma after a nested call
    // only splits when depth returned to 0, and a nested open only protects
    // the comma when depth accumulated to 2.
    expect(context.expand(r"${{ hashFiles(fromJSON('1'), 'b') }}"), '');
    expect(
      context.expand(r"${{ hashFiles(fromJSON(fromJSON('1')), 'b') }}"),
      '',
    );
  });

  test('only a fully quoted argument is a string literal', () {
    // The literal branch needs both quotes and at least two characters: an
    // unquoted, half-quoted or empty argument goes to the expression
    // resolver instead.
    expect(
      () => context.expand(r'${{ fromJSON(ab) }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r"${{ fromJSON(ab') }}"),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r"${{ fromJSON('') }}"),
      throwsA(isA<FormatException>()),
    );
    // One quote is one character: the floor is >= 2, or the literal branch
    // calls substring(1, 0) and dies with a RangeError.
    expect(
      () => context.expand(r"${{ fromJSON(') }}"),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('a malformed fromJSON argument is unsupported, not a crash', () {
    expect(
      () => context.expand(r"${{ fromJSON('not json') }}"),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => context.expand(r"${{ fromJSON('a', 'b') }}"),
      throwsA(isA<UnsupportedExpression>()),
    );
    expect(
      () => context.expand(r"${{ noSuchFunction('a') }}"),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  test('hashFiles hashes matching files, and no match is empty', () {
    final root = Directory.systemTemp.createTempSync('zci_hash_');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a');
    Directory(p.join(root.path, 'sub')).createSync();
    File(p.join(root.path, 'sub', 'b.txt')).writeAsStringSync('b');
    final hashing = ExpressionContext(repoRoot: root.path, runnerTemp: temp);

    final digest = hashing.expand(r"${{ hashFiles('**/*.txt') }}");
    expect(digest, hasLength(64));
    expect(
      hashing.expand(r"${{ hashFiles('**/*.txt') }}"),
      digest,
      reason: 'the same tree must hash the same',
    );
    File(p.join(root.path, 'a.txt')).writeAsStringSync('changed');
    expect(hashing.expand(r"${{ hashFiles('**/*.txt') }}"), isNot(digest));
    expect(hashing.expand(r"${{ hashFiles('**/*.md') }}"), '');
    expect(
      ExpressionContext(
        repoRoot: p.join(root.path, 'absent'),
        runnerTemp: temp,
      ).expand(r"${{ hashFiles('**') }}"),
      '',
    );
  });

  test('hashFiles skips .git unless a pattern names it', () {
    final root = Directory.systemTemp.createTempSync('zci_hash_git_');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a');
    final hashing = ExpressionContext(repoRoot: root.path, runnerTemp: temp);
    final before = hashing.expand(r"${{ hashFiles('**') }}");

    Directory(p.join(root.path, '.git')).createSync();
    File(p.join(root.path, '.git', 'config')).writeAsStringSync('hidden');
    Directory(p.join(root.path, 'sub', '.git')).createSync(recursive: true);
    File(p.join(root.path, 'sub', '.git', 'config'))
        .writeAsStringSync('nested');

    expect(
      hashing.expand(r"${{ hashFiles('**') }}"),
      before,
      reason: '.git is not part of the content identity, at any depth',
    );
    expect(
      hashing.expand(r"${{ hashFiles('.git/**') }}"),
      isNot(before),
      reason: 'an explicit .git pattern still matches',
    );
    expect(
      hashing.expand(r"${{ hashFiles('**/.git/**') }}"),
      isNot(before),
      reason: 'an explicit nested .git pattern still matches',
    );
  });

  test('hashFiles skips a .git file, as in a worktree checkout', () {
    final root = Directory.systemTemp.createTempSync('zci_hash_git_file_');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'a.txt')).writeAsStringSync('a');
    final hashing = ExpressionContext(repoRoot: root.path, runnerTemp: temp);
    final before = hashing.expand(r"${{ hashFiles('**') }}");

    File(p.join(root.path, '.git')).writeAsStringSync('gitdir: /elsewhere');

    expect(
      hashing.expand(r"${{ hashFiles('**') }}"),
      before,
      reason: 'in a worktree or submodule .git is a file, not content',
    );
  });

  test('hashFiles separates file boundaries and renames', () {
    final root = Directory.systemTemp.createTempSync('zci_hash_boundary_');
    addTearDown(() => root.deleteSync(recursive: true));
    final a = File(p.join(root.path, 'a.txt'))..writeAsStringSync('ab');
    final b = File(p.join(root.path, 'b.txt'))..writeAsStringSync('c');
    final hashing = ExpressionContext(repoRoot: root.path, runnerTemp: temp);
    final first = hashing.expand(r"${{ hashFiles('*.txt') }}");

    a.writeAsStringSync('a');
    b.writeAsStringSync('bc');
    expect(
      hashing.expand(r"${{ hashFiles('*.txt') }}"),
      isNot(first),
      reason: 'the concatenated bytes are identical, the file split is not',
    );

    a.writeAsStringSync('ab');
    b.writeAsStringSync('c');
    a.renameSync(p.join(root.path, 'renamed.txt'));
    expect(
      hashing.expand(r"${{ hashFiles('*.txt') }}"),
      isNot(first),
      reason: 'a rename with identical content is a different tree',
    );
  });

  test('hashFiles never follows a broken or cyclic symlink', () {
    final root = Directory.systemTemp.createTempSync('zci_hash_links_');
    addTearDown(() => root.deleteSync(recursive: true));
    final outside = Directory.systemTemp.createTempSync('zci_hash_outside_');
    addTearDown(() => outside.deleteSync(recursive: true));
    File(p.join(root.path, 'real.txt')).writeAsStringSync('real');
    final external = File(p.join(outside.path, 'external.txt'))
      ..writeAsStringSync('external');
    Link(p.join(root.path, 'broken.txt'))
        .createSync(p.join(root.path, 'missing.txt'));
    Link(p.join(root.path, 'cycle')).createSync(root.path);
    Link(p.join(root.path, 'linked')).createSync(outside.path);

    final hashing = ExpressionContext(repoRoot: root.path, runnerTemp: temp);
    final digest = hashing.expand(r"${{ hashFiles('**') }}");
    expect(digest, hasLength(64));

    external.writeAsStringSync('changed');
    expect(
      hashing.expand(r"${{ hashFiles('**') }}"),
      digest,
      reason: 'a linked tree outside the repo is not part of its identity',
    );
  });

  test('a ternary comparison picks the branch per the manifest profile', () {
    // reusable-dart.yml:150 / reusable-flutter.yml:107:
    //   `${{ inputs.manifest-profile == 'app' && '--app .' || '' }}`
    const ternary =
        r'''${{ inputs.manifest-profile == 'app' && '--app .' || '' }}''';
    final app = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      inputs: const <String, String>{'manifest-profile': 'app'},
    );
    final kernel = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      inputs: const <String, String>{'manifest-profile': 'kernel'},
    );
    expect(app.expand(ternary), '--app .');
    expect(kernel.expand(ternary), '');
  });

  test('the generated post-merge/daily mode ternary expands', () {
    // lib/src/init.dart:360 generates:
    //   `${{ github.event_name == 'push' && 'post-merge' || 'daily' }}`
    final push = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      eventName: 'push',
    );
    final schedule = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      eventName: 'schedule',
    );
    expect(
      push.expand(
        r"${{ github.event_name == 'push' && 'post-merge' || 'daily' }}",
      ),
      'post-merge',
    );
    expect(
      schedule.expand(
        r"${{ github.event_name == 'push' && 'post-merge' || 'daily' }}",
      ),
      'daily',
    );
  });

  test('a multiline expression and a JSON literal with a closing brace pair expand', () {
    final withInput = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      inputs: const <String, String>{'a': 'yes'},
    );
    // The scanner must span newlines inside `${{ ... }}`.
    final multiline =
        r'${{'
        '\n'
        'inputs.a'
        '\n'
        '}}';
    expect(withInput.expand(multiline), 'yes');
    // The scanner must not stop at the `}}` inside the quoted JSON string.
    expect(
      context.expand(r'''${{ fromJSON('{"a":{"b":1}}') }}'''),
      '{"a":{"b":1}}',
    );
  });

  test('github.job returns the job id, not the workflow file', () {
    final withJob = ExpressionContext(
      repoRoot: '/repo',
      runnerTemp: temp,
      workflowFile: 'ci.yaml',
      jobId: 'build',
    );
    expect(withJob.expand(r'${{ github.job }}'), 'build');
    // github.workflow keeps returning the workflow filename.
    expect(withJob.expand(r'${{ github.workflow }}'), 'ci.yaml');
  });

  test('an unknown context still throws instead of expanding to empty', () {
    expect(
      () => context.expand(r'${{ github.unknown_field }}'),
      throwsA(isA<UnsupportedExpression>()),
    );
  });

  group(
    'expression_condition: precedence, operators, short-circuit (#304)',
    () {
      test('! binds tighter than ==: !false == true is true', () {
        expect(evaluateCondition('!false == true', context), isTrue);
      });

      test('! binds tighter than ==: !true == false is true', () {
        expect(evaluateCondition('!true == false', context), isTrue);
      });

      test(
        '! binds tighter than == with distinct operands: !true == "x" is false',
        () {
          // Parsed as (!true) == 'x' -> false == 'x' -> false. The old grammar
          // read it as !(true == 'x') -> !false -> true, so this assertion is
          // red before the fix and green after it.
          expect(evaluateCondition("!true == 'x'", context), isFalse);
        },
      );

      test('contains is case-insensitive', () {
        expect(evaluateCondition("contains('Hello', 'ell')", context), isTrue);
        expect(evaluateCondition("contains('Hello', 'ELL')", context), isTrue);
      });

      test('startsWith is case-insensitive', () {
        expect(evaluateCondition("startsWith('Foo', 'fo')", context), isTrue);
      });

      test('endsWith is case-insensitive', () {
        expect(evaluateCondition("endsWith('Bar', 'AR')", context), isTrue);
      });

      test('an unquoted numeric literal compares as a number', () {
        final zero = ExpressionContext(
          repoRoot: '/repo',
          runnerTemp: temp,
          inputs: const <String, String>{'n': '0'},
        );
        expect(evaluateCondition('inputs.n != 0', zero), isFalse);
        final six = ExpressionContext(
          repoRoot: '/repo',
          runnerTemp: temp,
          inputs: const <String, String>{'n': '600'},
        );
        expect(evaluateCondition('inputs.n != 0', six), isTrue);
      });

      test('ordering operators evaluate numerically', () {
        expect(evaluateCondition('10 > 2', context), isTrue);
        expect(evaluateCondition('2 <= 2', context), isTrue);
        expect(evaluateCondition('2 >= 2', context), isTrue);
        expect(evaluateCondition('3 < 1', context), isFalse);
      });

      test('short-circuit && leaves an unevaluated secret unread', () {
        final c = ExpressionContext(repoRoot: '/repo', runnerTemp: temp);
        expect(evaluateCondition("false && secrets.MISSING != ''", c), isFalse);
        expect(
          c.unsetSecretsRead,
          isNot(contains('MISSING')),
          reason: 'the RHS of a short-circuited && must not be expanded',
        );
      });

      test('short-circuit || leaves an unevaluated secret unread', () {
        final c = ExpressionContext(repoRoot: '/repo', runnerTemp: temp);
        expect(evaluateCondition("true || secrets.MISSING != ''", c), isTrue);
        expect(
          c.unsetSecretsRead,
          isNot(contains('MISSING')),
          reason: 'the RHS of a short-circuited || must not be expanded',
        );
      });
    },
  );

  group('wave 2: expression contract parity (E3-E6)', () {
    test('E3: GHA truthiness and loose equality coerce across types', () {
      expect(evaluateCondition('0', context), isFalse);
      expect(evaluateCondition("'0'", context), isTrue);
      expect(evaluateCondition('false == 0', context), isTrue);
      expect(evaluateCondition("false == ''", context), isTrue);
      expect(evaluateCondition('null == 0', context), isTrue);
      expect(evaluateCondition('null == false', context), isTrue);
      expect(evaluateCondition("null == ''", context), isTrue);
      expect(evaluateCondition("'0' == 0", context), isTrue);
      expect(evaluateCondition("'' == 0", context), isTrue);
      expect(evaluateCondition('true == 1', context), isTrue);
    });

    test('CI-12: a boolean never equals its string spelling', () {
      // String-vs-bool is cross-type, so it goes through `toNumber`: the
      // boolean is 1/0, a non-numeric string is NaN, and NaN equals nothing.
      expect(evaluateCondition("true == 'true'", context), isFalse);
      expect(evaluateCondition("false == 'false'", context), isFalse);
      expect(evaluateCondition("true == '1'", context), isTrue);
      // Only two strings compare case-insensitively as strings.
      expect(evaluateCondition("'ABC' == 'abc'", context), isTrue);
      expect(evaluateCondition("'True' == 'true'", context), isTrue);
    });

    test(
      'E4: contains(List, item) checks element membership, not substring',
      () {
        expect(
          evaluateCondition(
            "contains(fromJSON('[\"foobar\"]'), 'foo')",
            context,
          ),
          isFalse,
        );
        expect(
          evaluateCondition(
            "contains(fromJSON('[\"foobar\"]'), 'FOOBAR')",
            context,
          ),
          isTrue,
        );
        expect(evaluateCondition("contains('foobar', 'foo')", context), isTrue);
      },
    );

    test('E5: doubled single-quote escapes survive argument splitting', () {
      // The comma sits inside the ''-escaped literal: a wrong split hides it.
      expect(
        evaluateCondition("contains('it''s, fine', ',')", context),
        isTrue,
      );
      expect(
        evaluateCondition("contains('it''s, fine', 's, f')", context),
        isTrue,
      );
      expect(
        evaluateCondition("contains('it''s, fine', 'x')", context),
        isFalse,
      );
    });

    test('E6: strict < and > comparisons dispatch as operators', () {
      expect(context.expand(r'${{ 1 < 2 }}'), 'true');
      expect(context.expand(r'${{ 2 > 3 }}'), 'false');
    });
  });
}
