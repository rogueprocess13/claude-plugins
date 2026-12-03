## Summary

Let support agents merge duplicate customer cases into one.

## Background / Motivation

Customers who write twice get two cases, and agents answer both without seeing the other.

## Proposed Behaviour

The case page gains a Merge action that moves the messages of a second case into the first and closes the second.

## Acceptance Criteria

- [ ] Merging a second case into the first shows the messages of both in date order on the first
- [ ] A case that is already closed offers no Merge action
- [ ] Two cases from different customers cannot be merged
- [ ] The Merge dialog asks for the number of the case to merge in
- [ ] A case that is assigned to another team cannot be merged without that team's lead

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | case-detail |
| BE | support-svc | CaseMergeController |

## Test User

`supportagent@example.com` — password `admin` (agent)

## Navigation Path

`Support > Cases`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | Merging a second case into the first shows the messages of both in date order on the first | agent | Support > Cases | two open cases from one customer, each with 2 messages (Source: seeded-by:support-test-data-pack) | 4 messages in date order on the first case | ✓ |
| 2 | A case that is already closed offers no Merge action | agent | Support > Cases | one case in Closed status (Source: seeded-by:support-test-data-pack) | Merge action absent | ✓ |
| 3 | Two cases from different customers cannot be merged | agent | Support > Cases | one open case from a second customer (Source: seeded-by:support-test-data-pack) | the merge is refused with a message | ✓ |
| 4 | The Merge dialog asks for the number of the case to merge in | agent | Support > Cases | none | a case number field | ✓ |
| 5 | A case that is assigned to another team cannot be merged without that team's lead | agent | Support > Cases | none | the merge is refused | ✓ |

## Test Data Prerequisites

- two open cases from one customer, each with 2 messages. Source: seeded-by:support-test-data-pack
- one case in Closed status. Source: seeded-by:support-test-data-pack
- one open case from a second customer. Source: seeded-by:support-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Add a Merge action to support cases
**Affected Services:** gateway, support-svc
**Target Symbols:** CaseMergeController:src/support/CaseMergeController.java:29
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
