// Child-process probe for `janitor_github_test.dart`: runs the real
// `gh auth token` lookup against a fake `gh` on PATH that never answers, and
// reports how long the lookup was allowed to hang.
//
// `resolveGithubToken` falls back to `gh auth token` when GITHUB_TOKEN is
// empty. The fake `gh` blocks until this probe exits (so the test leaves no
// process behind), and the elapsed milliseconds tell a real bound from a
// missing (or negative) one: the token is null either way.
import 'dart:io';

import 'package:zuraffa_ci/zuraffa_ci.dart';

Future<void> main() async {
  final watch = Stopwatch()..start();
  final token = await resolveGithubToken(environment: const <String, String>{});
  watch.stop();
  stdout.writeln(
    'token=${token ?? 'null'} elapsedMs=${watch.elapsedMilliseconds}',
  );
  await stdout.flush();
  // The timed-out lookup leaves its `gh` child running (it exits once this
  // process is gone), and that child's open pipes would keep this isolate
  // alive: exit explicitly so the test observes the bound, not a deadlock.
  exit(0);
}
