# Spec: order-detail

## Title
Staff can open one order

## Labels
feature, blocked-by:app-shell, blocked-by:order-list

## Description

## Summary

Add the order detail page, built from the shared layout shell and components.

## Outcome

**Serves:** O1
**Who:** staff
**Need:** find and open an order
**Outcome:** staff can find and open an order.

## Background / Motivation

Staff have no order detail page today.

## Proposed Behaviour

The order detail page shows the order data inside the shared layout shell.

## Technical Context

- The page is `web/src/pages/OrderDetail.tsx`; it uses the shell in `web/src/layout/AppShell.tsx`.

## Errors and Edge Cases

- **Failure:** a failed load shows an error text on the page.
- **Check order:** Not applicable — the page calls one endpoint with one check.
- **Empty or malformed input:** Not applicable — the page takes no input.
- **Late or concurrent responses:** Not applicable — the page loads once.
- **Unauthorised viewer:** Not applicable — access does not change.

## Acceptance Criteria

- [ ] [live] The order detail shows the order number, the customer name and each order line.
- [ ] [live] An order detail that fails to load shows the error Could not load the order.
- [ ] [live] At 390px the Back button stays fixed to the bottom.

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | web     | `web/src/pages/OrderDetail.tsx`, `web/src/layout/AppShell.tsx` (read-only) |

## Test User

`staff` — password `staff`

## Navigation Path

1. Sign in as a staff user.
2. Open **Orders** in the header.
3. Select an order row.

## Design reference

**Design:** `order-detail.png`

| Region | Decision |
| ------ | -------- |
| Header | match |
| Content area | match |

## Verify Mode

**Verify mode:** browser — a staff user opens the order detail page.

## Verification Notes

| Criterion | Role | Test data | Source | Expected | Verifiable |
|-----------|------|-----------|--------|----------|------------|
| [live] The order detail shows the order number, the customer name and each order line. | staff | none | — | as stated | yes |
| [live] An order detail that fails to load shows the error Could not load the order. | staff | none | — | as stated | yes |
| [live] At 390px the Back button stays fixed to the bottom. | staff | none | — | as stated | yes |

## Writes

None.

## Reads

| Key | Source |
|-----|--------|
| `user.id` | framework:auth_user |

## Signals

```json
{"services_identified": 1, "symbols_resolved": 2, "prior_art_found": false, "complexity": "simple", "exploration_depth": "standard", "Strategy": "Balanced", "Decision": "The order detail page inside the shared shell", "AffectedServices": "web", "TargetSymbols": "", "Kind": "business", "Serves": ["O1"], "Enables": []}
```
