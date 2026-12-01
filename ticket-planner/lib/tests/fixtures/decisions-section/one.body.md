## Summary

Export step one, in plain language.

## Outcome

**Serves:** O1

**Outcome:** Invoices can be exported.

## Technical Context

- Route `GET /api/export/one`.

## Acceptance Criteria

- [ ] The export finishes

## Scope

| Layer | Service | Area |
|---|---|---|
| FE | web | invoices |

- Assumption: The export keeps the current column order.

## Test Data Prerequisites

- None — no acceptance criterion needs test data.

## Decisions

- assumed — "The export keeps the current column order.", chosen by the planner in review; not confirmed.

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
