import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The repo declares its local-gate budget in the adapter header so external
/// gate runners (`gate-run.sh`) never fall back to a guessed timeout (issue
/// #407).
///
/// The committed gate is genuinely ~60 min — `analyze` (~20s) + the full
/// coverage suite (~29m under host load) + the `dogfood` re-run — which the
/// 3600s floor kills mid-`dogfood`. The header must declare 5400s (90 min).
/// The regex mirrors the consumer's parse in `scripts/gate-run.sh`:
/// `^# *gate-timeout: *[0-9]+` → first number on the line.
void main() {
  late String root;

  setUpAll(() async {
    final resolved = await Isolate.resolvePackageUri(
      Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
    );
    root = Directory(resolved!.toFilePath()).parent.parent.path;
  });

  test('scripts/local_ci.sh declares the gate budget', () {
    final adapter = File(p.join(root, 'scripts', 'local_ci.sh'));
    expect(
      adapter.existsSync(),
      isTrue,
      reason: 'scripts/local_ci.sh is missing',
    );

    final header = RegExp(
      r'^# *gate-timeout: *([0-9]+)',
      multiLine: true,
    ).firstMatch(adapter.readAsStringSync());

    expect(
      header,
      isNotNull,
      reason:
          'scripts/local_ci.sh must declare `# gate-timeout: <seconds>` '
          'so external gate runners never fall back to a guessed timeout',
    );
    expect(
      int.parse(header!.group(1)!),
      5400,
      reason:
          'the committed gate (~60 min) exceeds the 3600s floor; '
          'declare 5400s (90 min)',
    );
  });
}
