// Child-process probe for `janitor_github_test.dart`: runs the real
// `gh auth token` lookup against a fake `gh` on PATH that never answers, and
// reports how long the lookup was allowed to hang and whether the child was
// reaped when the bound expired.
//
// `resolveGithubToken` falls back to `gh auth token` when GITHUB_TOKEN is
// empty. The fake `gh` writes its pid to `GH_PID_FILE` and blocks until this
// probe exits (so the test leaves no process behind), and the elapsed
// milliseconds tell a real bound from a missing (or negative) one: the token
// is null either way. `ghAlive` tells a bounded wait that leaked the child
// from one that killed and reaped it.
import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

Future<void> main() async {
  final watch = Stopwatch()..start();
  final token = await resolveGithubToken(environment: const <String, String>{});
  watch.stop();
  var ghAlive = 'unknown';
  final pidFile = Platform.environment['GH_PID_FILE'];
  if (pidFile != null && File(pidFile).existsSync()) {
    final pid = int.tryParse(File(pidFile).readAsStringSync().trim());
    if (pid != null) {
      ghAlive = Process.runSync('kill', <String>['-0', '$pid']).exitCode == 0
          ? 'true'
          : 'false';
    }
  }
  stdout.writeln(
    'token=${token ?? 'null'} elapsedMs=${watch.elapsedMilliseconds} '
    'ghAlive=$ghAlive',
  );
  await stdout.flush();
  // A leaked `gh` exits once this process is gone, but its open pipes would
  // keep this isolate alive: exit explicitly so the test observes the bound,
  // not a deadlock.
  exit(0);
}
