import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The activation contract adapters share: `scripts/zci_engine.sh`.
///
/// Each case runs a real `sh` harness with a fake `dart` first on PATH, so the
/// contract's decisions (activate or not, what it names when it fails) are
/// observed as a process would see them -- no network, no global pub cache.
void main() {
  late Directory sandbox;
  late Directory fakeBin;

  setUp(() {
    sandbox = Directory.systemTemp.createTempSync('zci_engine_contract_');
    fakeBin = Directory(p.join(sandbox.path, 'bin'))..createSync();
    File(p.join(fakeBin.path, 'dart')).writeAsStringSync(_fakeDart);
    Process.runSync('chmod', <String>['+x', p.join(fakeBin.path, 'dart')]);
  });

  tearDown(() {
    if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
  });

  File state(String name) => File(p.join(sandbox.path, name));

  void given(String name, String value) => state(name).writeAsStringSync(value);

  List<String> calls() => state('calls.log').existsSync()
      ? state('calls.log').readAsLinesSync()
      : <String>[];

  /// Sources the contract in a real shell and runs the guard.
  Future<ProcessResult> guard({String pin = ''}) {
    final harness = File(p.join(sandbox.path, 'harness.sh'))
      ..writeAsStringSync('''
set -eu
. "${p.absolute('scripts/zci_engine.sh')}"
zci_engine_guard
''');
    return Process.run(
      'sh',
      <String>[harness.path],
      environment: <String, String>{
        'PATH': '${fakeBin.path}:${Platform.environment['PATH']}',
        'FAKE_DIR': sandbox.path,
        // Hermetic engine lookup: the guard finds the precompiled snapshot
        // under PUB_CACHE, so the sandbox (not the host's pub cache) decides.
        'PUB_CACHE': sandbox.path,
        // Through the environment, so a pin carrying shell metacharacters
        // (`<2.0.0`) reaches the contract as one word.
        if (pin.isNotEmpty) 'ZURAFFA_CI_VERSION': pin,
      },
    );
  }

  test('nothing activated: activates the default pin ^1.0.0', () async {
    given('activate_to', '1.1.0');
    given('activate_answer', 'yes');

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      calls(),
      contains('pub global activate zuraffa_ci ^1.0.0'),
      reason: 'the pin is activated, not a stranger',
    );
  });

  test('an activated engine that satisfies the pin is kept', () async {
    given('activated', '1.1.0');
    given('probe_answer', 'yes');

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      calls().where((call) => call.startsWith('pub global activate')),
      isEmpty,
      reason: 'a satisfying engine must not be re-activated',
    );
  });

  test('an activated engine below the pin is replaced, not kept', () async {
    given('activated', '1.0.0');
    given('probe_answer', 'no');
    given('activate_to', '2.0.0');
    given('activate_answer', 'yes');

    final result = await guard(pin: '^2.0.0');

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls(), contains('pub global activate zuraffa_ci ^2.0.0'));
  });

  test('a stale engine that cannot answer the probe is replaced', () async {
    // 0.5.0 predates `zci version --satisfies`: the probe fails with a usage
    // error, and the pin's floor is what decides.
    given('activated', '0.5.0');
    given('activate_to', '1.1.0');
    given('activate_answer', 'yes');

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls(), contains('pub global activate zuraffa_ci ^1.0.0'));
  });

  test('a pin with no lower bound is never silently satisfied', () async {
    // `<2.0.0` has no lower bound to read: awk would coerce it to 0.0.0 and
    // every probe-less engine would pass. An unreadable floor is unsatisfied.
    given('activated', '0.3.0');
    given('activate_to', '1.1.0');
    given('activate_answer', 'yes');

    final result = await guard(pin: '<2.0.0');

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls(), contains('pub global activate zuraffa_ci <2.0.0'));
  });

  test('an engine at the pin floor that cannot answer keeps running', () async {
    // The bootstrap window: 1.0.0 has no probe yet but is at the floor. It is
    // not a stranger, so it must not be replaced (and cannot be, when the
    // registry has nothing newer).
    given('activated', '1.0.0');

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      calls().where((call) => call.startsWith('pub global activate')),
      isEmpty,
    );
  });

  test('an activation that fails names the remedy', () async {
    given('activate_fails', '1');

    final result = await guard();

    expect(result.exitCode, isNot(0));
    expect(
      result.stderr,
      contains('dart pub global activate zuraffa_ci ^1.0.0'),
    );
  });

  test('an engine still unsatisfied after activation fails loudly', () async {
    given('activate_to', '0.5.0');

    final result = await guard();

    expect(result.exitCode, isNot(0));
    expect(
      result.stderr,
      contains('dart pub global activate zuraffa_ci ^1.0.0'),
    );
  });

  test('a custom pin is honored', () async {
    given('activate_to', '0.5.0');
    given('activate_answer', 'yes');

    final result = await guard(pin: '^0.5.0');

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls(), contains('pub global activate zuraffa_ci ^0.5.0'));
  });

  test('a pre-release never satisfies the release floor', () async {
    // 1.0.0-dev.4 sorts below 1.0.0: a probe-less fallback must not read it
    // as the floor.
    given('activated', '1.0.0-dev.4');
    given('activate_to', '1.1.0');
    given('activate_answer', 'yes');

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls(), contains('pub global activate zuraffa_ci ^1.0.0'));
  });

  /// Place the engine's precompiled snapshot under the sandbox PUB_CACHE, the
  /// way a global activation leaves it. With `stale`, the fake `dart` refuses
  /// to load it (the SDK-hash misfire) until the guard re-activates and
  /// rebuilds it.
  void givenSnapshot({bool stale = false}) {
    final dir = Directory(
      p.join(sandbox.path, 'global_packages/zuraffa_ci/bin'),
    );
    dir.createSync(recursive: true);
    File(
      p.join(
        sandbox.path,
        'global_packages/zuraffa_ci/bin/local_ci.dart-3.14.0.snapshot',
      ),
    ).writeAsStringSync('fake snapshot');
    if (stale) {
      File(p.join(sandbox.path, 'stale_snapshot')).writeAsStringSync('');
    }
  }

  test('a stale precompiled snapshot is rebuilt by re-activation, not kept', () async {
    // The version satisfies the pin, but the precompiled snapshot was built
    // for another SDK hash: the VM refuses it and a bare `zci` dies before any
    // code runs, with no fallback. The guard must re-activate and rebuild the
    // snapshot, not keep a satisfying-but-unrunnable engine.
    given('activated', '1.5.14');
    given('probe_answer', 'yes');
    givenSnapshot(stale: true);

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      calls(),
      contains('pub global activate zuraffa_ci ^1.0.0'),
      reason: 'a stale snapshot must trigger re-activation, not a silent keep',
    );
    expect(
      File(p.join(sandbox.path, 'stale_snapshot')).existsSync(),
      isFalse,
      reason: 're-activation rebuilds the snapshot (the stale flag is cleared)',
    );
  });

  test('a fresh precompiled snapshot is not re-activated', () async {
    // Over-correction guard: a snapshot the active SDK loads fine must not
    // trigger a re-activation just because it exists.
    given('activated', '1.5.14');
    given('probe_answer', 'yes');
    givenSnapshot(stale: false);

    final result = await guard();

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      calls().where((call) => call.startsWith('pub global activate')),
      isEmpty,
      reason: 'a loadable snapshot must not be rebuilt',
    );
  });
}

/// A `dart` that answers from files in `$FAKE_DIR` and records every call.
const String _fakeDart = r'''#!/bin/sh
# Fake `dart` for the activation-contract tests.
dir="$FAKE_DIR"
printf '%s\n' "$*" >> "$dir/calls.log"
# A precompiled snapshot the active SDK cannot load is the stale-snapshot
# misfire: the VM refuses the kernel and a bare `zci` dies before any code
# runs. Model it while the snapshot is stale; the guard's re-activation
# rebuilds it (clears the flag) and the snapshot runs again.
case "$1" in
  *.snapshot)
    if [ -f "$dir/stale_snapshot" ]; then
      printf 'Can'"'"'t load Kernel binary: Invalid SDK hash.\n' >&2
      exit 70
    fi
    exit 0 ;;
esac
case "$1 $2 $3" in
  "pub global list")
    if [ -f "$dir/activated" ]; then
      printf 'zuraffa_ci %s\n' "$(cat "$dir/activated")"
    fi
    exit 0 ;;
  "pub global activate")
    [ -f "$dir/activate_fails" ] && exit 1
    [ -f "$dir/activate_to" ] && cat "$dir/activate_to" > "$dir/activated"
    [ -f "$dir/activate_answer" ] && cat "$dir/activate_answer" > "$dir/probe_answer"
    [ -f "$dir/stale_snapshot" ] && rm -f "$dir/stale_snapshot"   # re-activation rebuilds it
    exit 0 ;;
  "pub global run")
    # `zci version --satisfies <constraint>`: an engine without the command
    # exits 2 (usage), one with it answers yes/no.
    if [ -f "$dir/probe_answer" ]; then
      [ "$(cat "$dir/probe_answer")" = yes ] && exit 0
      exit 1
    fi
    exit 2 ;;
esac
exit 0
''';
