## Summary

Remove the unused `legacy-report` build profile from the build file.

## Enables

**Enables:** O1 — the build has one supported profile.

The profile has had no user for a year and fails on a clean checkout.

## Background / Motivation

The build file carries a `legacy-report` profile that nothing calls. It pins an old plugin version and makes a clean build print a deprecation warning.

## Proposed Changes

Delete the `legacy-report` profile from `build/pom.xml` and the one script that names it.

## Errors and Edge Cases

- **Failure** — a failed build stops the change; nothing is released from a red build.
- **Check order** — Not applicable — no status rule changes.
- **Empty or malformed input** — Not applicable — no input handling changes.
- **Late or concurrent responses** — Not applicable — no behaviour changes.
- **Unauthorised viewer** — Not applicable — no page or endpoint changes.

## Acceptance Criteria

- [ ] [build] `make build` exits 0 on a clean checkout
- [ ] [build] `grep -c legacy-report build/pom.xml` prints 0

## Out of Scope

Any other build profile.

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| Infra | build   | build file |

## Test User

N/A — build-only check.

## Verify Mode

**Verify mode:** build-only — the build command passing is the check.

## Related Tickets

None
