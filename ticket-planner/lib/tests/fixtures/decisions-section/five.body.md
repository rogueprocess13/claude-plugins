## Summary

Export step five, in plain language.

## Outcome

**Serves:** O1

**Outcome:** Invoices can be exported.

## Technical Context

- Uses `auth.session_idle_minutes`, `payments.retry_attempts`, `export.max_rows` and `billing.refund_policy`.

## Acceptance Criteria

- [ ] The export finishes

## Scope

| Layer | Service | Area |
|---|---|---|
| FE | web | invoices |

- Assumption: Exports run in the browser time zone.

## Test Data Prerequisites

- None — no acceptance criterion needs test data.

## Decisions

- open — Refund policy (`billing.refund_policy`): no decision yet.
- assumed — "Exports run in the browser time zone.", chosen by the planner in review; not confirmed.
- defaulted — Export row limit (`export.max_rows`): 500, the planner's default.
- sourced — Payment retries (`payments.retry_attempts`): 3 attempts, quoted from architecture.md.
- confirmed — Idle session timeout (`auth.session_idle_minutes`): 30 minutes, owner answer, round 2.

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | The export finishes | finance user | n/a | none | done | ✓ |

## Related Tickets

None.

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-1700000000-0401
**Epic:** CRE-10
**Confidence:** 0.73
**Strategy:** Balanced
**Decision:** Export
**Affected Services:** web
**Target Symbols:** x:web/x.ts:1
**Pre-approved:** false
**Generated:** 2026-12-01T00:00:05Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
