## Summary

Let finance clerks void draft invoices and filter the invoice list by overdue.

## Background / Motivation

Clerks cannot remove an invoice raised by mistake, and they find overdue invoices by sorting the whole list by hand.

## Proposed Behaviour

The invoice detail page gains a Void action for draft invoices, and the invoice list gains an Overdue filter.

## Acceptance Criteria

- [ ] The invoice list filtered by Overdue shows only invoices whose due date has passed
- [ ] Voiding a draft invoice from its detail page sets its status to Void
- [ ] A posted invoice shows no Void action on its detail page
- [ ] The invoice list page offers an Overdue option in its filter menu
- [ ] Exporting the filtered list downloads a CSV with invoices in two currencies, one row each

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | invoice-list |
| BE | billing-svc | InvoiceController |

## Test User

`clerk@example.com` — password `admin` (clerk)

## Navigation Path

`Finance > Invoices`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | The invoice list filtered by Overdue shows only invoices whose due date has passed | clerk | Finance > Invoices | 12 invoices for one customer, 5 of them past their due date (Source: seeded-by:invoice-test-data-pack) | 5 rows, all past due | ✓ |
| 2 | Voiding a draft invoice from its detail page sets its status to Void | clerk | Finance > Invoices | one invoice in Draft status (Source: seeded-by:invoice-test-data-pack) | the status badge reads Void | ✓ |
| 3 | A posted invoice shows no Void action on its detail page | clerk | Finance > Invoices | one invoice in Posted status (Source: seeded-by:invoice-test-data-pack) | Void action absent | ✓ |
| 4 | The invoice list page offers an Overdue option in its filter menu | clerk | Finance > Invoices | none | Overdue is listed in the filter menu | ✓ |
| 5 | Exporting the filtered list downloads a CSV with invoices in two currencies, one row each | clerk | Finance > Invoices | none | a CSV with one row per invoice | ✓ |

## Test Data Prerequisites

- 12 invoices for one customer, 5 of them past their due date. Source: seeded-by:invoice-test-data-pack
- one invoice in Draft status. Source: seeded-by:invoice-test-data-pack
- one invoice in Posted status. Source: seeded-by:invoice-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Add a Void action and an Overdue filter to invoices
**Affected Services:** gateway, billing-svc
**Target Symbols:** InvoiceController:src/billing/InvoiceController.java:52
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
