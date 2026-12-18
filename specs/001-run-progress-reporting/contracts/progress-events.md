# Contract: Progress Events and Status

The command-line contract added by this feature. Existing contracts (the coverage result
JSON on stdout, the human report on stderr, the exit codes) are unchanged.

## CLI surface

Every adopting command accepts:

```text
--progress <auto|plain|json|none>   Progress rendering (default: auto)
--progress-file <path>              Also write the latest status snapshot to <path>
```

`zci coverage` additionally accepts:

```text
--no-fail-fast        Run the whole suite even after a test fails (default: stop at the
                      first failure, because a red suite has no coverage verdict)
--reuse-coverage      Reuse the previous measurement when every input is unchanged
```

## Stream contract

- Progress is written to the diagnostic stream (stderr) only.
- The result stream (stdout) is untouched: the coverage JSON report remains the only
  stdout document in `--json` mode.
- With `--progress none` no progress event is written: the result document and the
  exit code are those of the run itself. (The suite still stops at the first failure
  by default, so a red run's diagnostics differ from the pre-feature full-suite run:
  pass `--no-fail-fast` for the old behavior.)
- A sink failure (closed pipe, full disk) is swallowed and never changes the exit code.

## Human line grammar

```text
[<operation>] <phase>: <completed>[/<total>] <unit> - <elapsed> elapsed, <rate>, ETA <eta>|<unknown>[, <detail>]
[<operation>] heartbeat: still running, no output for <silence> (elapsed <elapsed>[, cpu <cpu>])[ - <detail>]
[<operation>] summary: <outcome> (exit <code>) after <duration> - <phase> <duration>, ...
```

Examples:

```text
[coverage] suite: 34/50 test files - 1m12s elapsed, 0.47 files/s, ETA 1m52s
[coverage] heartbeat: still running, no output for 45s (elapsed 2m30s, cpu 1m12s) - 34 passed, 0 failed, 2 skipped: test/a_test.dart
[coverage] summary: pass (exit 0) after 3m02s - prepare 2s, suite 2m45s, format 12s, measure 3s
```

## JSON event schema

One object per line:

```json
{"event":"progress","operation":"coverage","phase":"suite","completed":34,"total":50,"unit":"test files","elapsedMs":72000,"etaMs":112000,"detail":"test/coverage_command_test.dart"}
```

```json
{"event":"end","operation":"coverage","phase":"measure","elapsedMs":182000,"outcome":"pass","exitCode":0}
```

Field table:

| Field       | Type   | Present | Notes |
|-------------|--------|---------|-------|
| `event`     | string | always  | `start`, `progress` or `end` |
| `operation` | string | always  | `coverage`, `workspace`, `app-gate`, `publish-check`, `janitor` |
| `phase`     | string | always  | Current phase |
| `completed` | int    | optional | Omitted when the phase has no unit count |
| `total`     | int    | optional | Omitted when unknown |
| `unit`      | string | optional | With `completed` |
| `elapsedMs` | int    | always  | Monotonic elapsed milliseconds |
| `phaseElapsedMs` | int | optional | Elapsed milliseconds in the current phase; the denominator of the rate and the ETA |
| `silenceMs` | int    | heartbeat only | Milliseconds with no output on a heartbeat event |
| `cpuMs`     | int    | heartbeat only | CPU time the measured process tree consumed; omitted when unreadable |
| `etaMs`     | int    | optional | Omitted when unknown |
| `detail`    | string | optional | Free text |
| `outcome`   | string | end only | `pass`, `fail`, `inconclusive`, `interrupted` |
| `exitCode`  | int    | end only | The operation's exit code |

Guarantees:

- Every run emits exactly one `start` event and exactly one `end` event.
- The rate and the ETA divide the phase's `completed` count by `phaseElapsedMs`, never
  by the operation-wide `elapsedMs`.
- Every line parses as a single JSON object (no pretty printing, no trailing garbage).
- `elapsedMs` is non-decreasing.

## Snapshot contract

When `--progress-file <path>` is given:

- The file always contains the latest event as one complete JSON document.
- It is replaced atomically (temp file + rename); a reader never sees a partial write.
- It is written for every event, including the terminal one.
- Without the flag no snapshot file is written.
