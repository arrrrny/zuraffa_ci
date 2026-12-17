# Data Model: Observable Progress, Status and ETA

## ProgressMode

`auto | plain | json | none`

- `auto`: plain text (a human line on a terminal, plain lines in a captured log).
- `plain`: human-readable lines on the diagnostic stream.
- `json`: one JSON object per line on the diagnostic stream.
- `none`: no progress output; today's exact behavior.

## ProgressKind

`start | progress | end` — the lifecycle of one operation.

## ProgressEvent

| Field       | Type      | Required | Meaning |
|-------------|-----------|----------|---------|
| `kind`      | ProgressKind | yes  | start, progress or end |
| `operation` | String    | yes      | `coverage`, `workspace`, `app-gate`, `publish-check`, `janitor` |
| `phase`     | String    | yes      | Current phase (`prepare`, `suite`, `format`, `measure`, a package name, a step id, ...) |
| `completed` | int?      | no       | Units done in this phase |
| `total`     | int?      | no       | Units expected in this phase, when known |
| `unit`      | String?   | no       | `tests`, `files`, `packages`, `steps`, `repos` |
| `elapsed`   | Duration  | yes      | Monotonic time since the operation started |
| `eta`       | Duration? | no       | Estimated time left; null means unknown |
| `detail`    | String?   | no       | Free text (current test, package, reason) |
| `outcome`   | String?   | end only | `pass`, `fail`, `inconclusive`, `interrupted` |
| `exitCode`  | int?      | end only | The operation's exit code |

Validation rules:

- `completed <= total` when both are present.
- `eta` is only ever a number when a denominator or a recorded previous run exists.
- An `end` event carries `outcome` and `exitCode`; `start`/`progress` never do.
- `elapsed` never decreases; it comes from a monotonic clock.

## PhaseRecord

Internal bookkeeping for the summary: `name`, `duration`. Phases are recorded when they
close (a phase change or the end of the operation).

## RunSummary

Rendered on the `end` event: operation, outcome, exit code, total duration, and the
duration of every phase in order. Example:

```text
[coverage] summary: fail (exit 3) after 2m14s - prepare 2s, suite 2m05s, format 5s, measure 2s
```

## HistoryEntry

Persisted in `.dart_tool/zci/progress-history.json` (best-effort, corrupt entries ignored):

```json
{"coverage": {"durationMs": 745000, "recordedAt": "2026-12-17T10:00:00.000Z"}}
```

Used only as the ETA fallback when no denominator exists.

## Snapshot

The latest `ProgressEvent` serialized as one JSON object, written to `--progress-file` by
write-to-temp-then-rename. A reader always observes either the previous complete document
or the new one, never a partial write.

## ReuseCacheEntry

The opt-in coverage reuse: a directory under `.dart_tool/zci/coverage-cache/<key>/`
containing `lcov.info` and `meta.json` (`key`, `createdAt`, `runner`). `<key>` is the
hex digest of `pubspec.yaml`, `pubspec.lock`, every `lib/**` and `test/**` file (path +
contents, sorted) and the runner choice.

## Relationships

- One operation owns one `ProgressReporter`, which emits a stream of `ProgressEvent`s.
- A reporter holds a list of phase records and at most one active phase.
- Any number of sinks (plain renderer, JSON renderer, snapshot) consume the same event.
- The reuse cache is independent of the progress stream: it changes whether the suite
  phase happens at all, never how it is reported.
