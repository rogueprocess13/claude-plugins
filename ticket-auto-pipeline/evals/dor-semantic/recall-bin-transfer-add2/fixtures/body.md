## Summary

Let warehouse operators move stock between bins from the bin detail page.

## Background / Motivation

Operators record a bin-to-bin move as one stock adjustment out and one in, which loses the link between the two.

## Proposed Behaviour

The bin detail page gains a Transfer action that moves a quantity of one item to another bin in a single step.

## Acceptance Criteria

- [ ] Transferring 10 units from one bin to another lowers the source bin by 10 and raises the target bin by 10
- [ ] An item flagged as discontinued cannot be transferred and the form says why
- [ ] A bin marked as quarantined cannot be chosen as the target
- [ ] The Transfer form has fields for item, quantity and target bin
- [ ] A transfer to a bin in another warehouse creates an in-transit record instead of an immediate move

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | bin-detail |
| BE | stock-svc | TransferController |

## Test User

`operator@example.com` — password `admin` (operator)

## Navigation Path

`Warehouse > Bins`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | Transferring 10 units from one bin to another lowers the source bin by 10 and raises the target bin by 10 | operator | Warehouse > Bins | two bins in one warehouse, the first holding 40 units of one item (Source: seeded-by:warehouse-test-data-pack) | source 30, target 10 | ✓ |
| 2 | An item flagged as discontinued cannot be transferred and the form says why | operator | Warehouse > Bins | one stocked item with the discontinued flag set (Source: seeded-by:warehouse-test-data-pack) | the transfer is refused with a reason | ✓ |
| 3 | A bin marked as quarantined cannot be chosen as the target | operator | Warehouse > Bins | one bin with the quarantined flag set (Source: seeded-by:warehouse-test-data-pack) | the bin is not offered as a target | ✓ |
| 4 | The Transfer form has fields for item, quantity and target bin | operator | Warehouse > Bins | none | the three fields are present | ✓ |
| 5 | A transfer to a bin in another warehouse creates an in-transit record instead of an immediate move | operator | Warehouse > Bins | none | an in-transit record | ✓ |

## Test Data Prerequisites

- two bins in one warehouse, the first holding 40 units of one item. Source: seeded-by:warehouse-test-data-pack
- one stocked item with the discontinued flag set. Source: seeded-by:warehouse-test-data-pack
- one bin with the quarantined flag set. Source: seeded-by:warehouse-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Add a bin-to-bin Transfer action
**Affected Services:** gateway, stock-svc
**Target Symbols:** TransferController:src/stock/TransferController.java:31
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
