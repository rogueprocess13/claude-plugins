# Spec: order-list

## Title
Staff can see the list of orders

## Labels
feature, ui-foundation:existing

## Description

## Summary

Add the order list page, built from the shared layout shell and components.

## Outcome

**Serves:** O1
**Who:** staff
**Need:** find and open an order
**Outcome:** staff can find and open an order.

## Background / Motivation

Staff have no order list page today. The theme, the layout shell and the shared components already exist in `web/src/layout/` and `web/src/theme/`.

## Proposed Behaviour

The order list page shows the order data inside the shared layout shell.

## Technical Context

- The page is `web/src/pages/OrderList.tsx`; it uses the shell in `web/src/layout/AppShell.tsx`.

## Errors and Edge Cases

- **Failure:** a failed load shows an error text on the page.
- **Check order:** Not applicable — the page calls one endpoint with one check.
- **Empty or malformed input:** Not applicable — the page takes no input.
- **Late or concurrent responses:** Not applicable — the page loads once.
- **Unauthorised viewer:** Not applicable — access does not change.

## Acceptance Criteria

- [ ] [live] The order list shows one row per order with its number and customer name.
- [ ] [live] An order list with no orders shows the text No orders yet.
- [ ] [live] At 1280px the filter bar is above the order table.

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | web     | `web/src/pages/OrderList.tsx`, `web/src/layout/AppShell.tsx` (read-only) |

## Test User

`staff` — password `staff`

## Navigation Path

1. Sign in as a staff user.
2. Open **Orders** in the header.

## Design reference

**Design:** `order-list.png`

| Region | Decision |
| ------ | -------- |
| Header | match |
| Content area | match |

## Verify Mode

**Verify mode:** browser — a staff user opens the order list page.

## Verification Notes

| Criterion | Role | Test data | Source | Expected | Verifiable |
|-----------|------|-----------|--------|----------|------------|
| [live] The order list shows one row per order with its number and customer name. | staff | none | — | as stated | yes |
| [live] An order list with no orders shows the text No orders yet. | staff | none | — | as stated | yes |
| [live] At 1280px the filter bar is above the order table. | staff | none | — | as stated | yes |

## Writes

None.

## Reads

| Key | Source |
|-----|--------|
| `user.id` | framework:auth_user |

## Signals

```json
{"services_identified": 1, "symbols_resolved": 1, "prior_art_found": false, "complexity": "simple", "exploration_depth": "standard", "Strategy": "Balanced", "Decision": "The order list page inside the shared shell", "AffectedServices": "web", "TargetSymbols": "", "Kind": "business", "Serves": ["O1"], "Enables": []}
```
