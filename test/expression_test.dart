import 'dart:io';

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

    expect(
      withOutputs.expand(r'${{ needs.B1.outputs.out1 }}'),
      'needs-value',
    );
    expect(
      withOutputs.expand(r'${{ steps.B1.outputs.out1 }}'),
      'steps-value',
    );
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
    expect(context.expand(r'event=${{ github.event_name }}'),
        'event=pull_request');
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

    expect(withRange.expand(r'before=${{ github.event.before }}'),
        'before=def456');
    // A pull_request run carries no `before`, so the field stays unsupported
    // rather than expanding to an empty range that would judge nothing.
    expect(
      () => ExpressionContext(repoRoot: '/repo', runnerTemp: temp)
          .expand(r'${{ github.event.before }}'),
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
}
