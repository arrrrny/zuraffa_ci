# Plan: Refresh the AppGate API golden for macOS release acceptance

## Components

- `lib/src/app_gate.dart`: already exposes `offPlatformOs` from merged PR #162; no source change is needed.
- `api.txt`: regenerate the public contract golden and inspect every changed line.
- `.github/workflows/ci.yml`: already runs `dart run api_summary --check`; keep this enforcement unchanged.
- `scripts/release.sh`: run the complete staging flow from a committed clean checkout; do not use `--skip`.

## Contract

The API golden is generated evidence for the existing public API. The existing API check is the RED/GREEN acceptance test for AC-1. AC-2 is proved by the real macOS staging command, including its final publish dry-run.

## Verification

1. Reproduce the original API-check failure at merged master `6358e0a`.
2. Regenerate and inspect `api.txt`; rerun `dart run api_summary --check`.
3. Run the complete staging gate without environment overrides or skipped checks.
4. Commit before the final staging run so `dart pub publish --dry-run` starts from a clean Git state.
5. Record actual local macOS results; do not claim a GitHub Actions result.
