## Summary

Export step legacy, in plain language.

## Outcome

**Serves:** O1

**Outcome:** Invoices can be exported.

## Technical Context

- Reads `export.max_rows`.

## Acceptance Criteria

- [ ] The export finishes

## Scope

| Layer | Service | Area |
|---|---|---|
| FE | web | invoices |

## Test Data Prerequisites

Five invoices exist for the finance account.

## Decisions

- defaulted — Export row limit (`export.max_rows`): 500, the planner's default.

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | The export finishes | not recorded in spec | n/a | not recorded in spec | not recorded in spec |  |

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
