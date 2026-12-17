# Quickstart: Observable Progress, Status and ETA

Validation scenarios that prove the feature end to end. They run in the repository root.

## Prerequisites

```sh
dart pub get
```

No new dependency is needed; everything uses the Dart SDK.

## 1. Live progress on the reported pain (coverage)

```sh
dart run bin/zci.dart coverage --progress plain --progress-file /tmp/zci-status.json
```

While the suite runs:

- the diagnostic stream shows `[coverage] suite: ...` lines with counts, elapsed, rate and
  either an ETA or `ETA unknown`;
- after ~30 s without new output a `[coverage] heartbeat: ...` line appears;
- `cat /tmp/zci-status.json` answers "what is it doing right now?" at any moment;
- the run ends with a `summary:` line naming the verdict and every phase duration.

Expected exit codes are unchanged: `0` pass, `1` below the floor, `2` usage, `3` red suite.

## 2. Machine-readable stream

```sh
dart run bin/zci.dart coverage --progress json --json 2>/tmp/progress.jsonl >/tmp/report.json
python3 - <<'PY'
import json
events = [json.loads(line) for line in open('/tmp/progress.jsonl')]
assert events[0]['event'] == 'start'
assert events[-1]['event'] == 'end' and 'exitCode' in events[-1]
assert all(e['elapsedMs'] >= 0 for e in events)
report = json.load(open('/tmp/report.json'))
print('progress lines:', len(events), '| coverage percent:', report['percent'])
PY
```

The result document on stdout parses independently of the progress stream.

## 3. Compatibility escape hatch

```sh
dart run bin/zci.dart coverage --progress none --json >/tmp/today.json
```

The output must be byte-identical to the pre-feature run (same report, same exit code).

## 4. The shortcut

On a package with a red suite:

```sh
dart run bin/zci.dart coverage            # stops at the first failure
dart run bin/zci.dart coverage --no-fail-fast
```

The first run must end noticeably earlier and still exit `3`, naming the failing test. The
second runs the whole suite.

## 5. Reuse

```sh
dart run bin/zci.dart coverage --reuse-coverage   # second run, unchanged inputs
```

The second run reports that the previous measurement was reused. Touching any file under
`lib/` or `test/` must force a real run.

## 6. Other adopting commands

```sh
dart run bin/zci.dart workspace analyze --progress plain
dart run bin/zci.dart app-gate --skip coverage --skip mutation --progress json
dart run bin/zci.dart janitor --dry-run --progress plain
```

Each emits at least a `start`, a phase event and an `end` event with the same schema.

## 7. The repository gate

```sh
dart analyze --fatal-infos
dart format --set-exit-if-changed .
dart test -j 2
```

All three must pass for the change (the pre-existing help-golden failures recorded at setup,
if still present, are reported separately and are not caused by this feature).
