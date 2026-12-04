# Spec: app-shell

## Title
Add the shared theme, layout shell and base components

## Labels
chore, ui-foundation

## Description

## Summary

Add the one theme, the layout shell and the shared components that every screen of the order pages is built from.

## Enables

**Enables:** O1 — staff can find and open an order.

The order list and the order detail are separate tickets. Without one owner for the theme, the shell and the shared components, each of them would build its own.

## Background / Motivation

The web app has no theme file, no page layout and no shared button or table component today. Two screens are planned, and both need them.

## Proposed Changes

Add the theme tokens, a layout shell with a header and a content area, and the shared `Button` and `DataTable` components. No screen is added by this ticket.

## Technical Context

- Theme tokens live in `web/src/theme/tokens.css`.
- The layout shell is `web/src/layout/AppShell.tsx`; it renders the header and one content slot.
- Shared components are `web/src/components/Button.tsx` and `web/src/components/DataTable.tsx`.
- The component tests run with `npm test` in `web/`.

## Acceptance Criteria

- [ ] [unit] `npm test` in `web/` exits 0 with a test that renders `AppShell` and finds the header and the content slot.
- [ ] [unit] A test renders `Button` with the label Save and finds a button named Save.
- [ ] [unit] A test renders `DataTable` with two rows and finds two table rows below the header row.
- [ ] [unit] `npm run build` in `web/` exits 0.

## Out of Scope

Any screen, route or page content. The order list and the order detail are their own tickets.

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | web     | `web/src/theme/tokens.css`, `web/src/layout/AppShell.tsx`, `web/src/components/Button.tsx`, `web/src/components/DataTable.tsx` |

## Test User

N/A — no screen; the build and the component tests are the check.

## Verify Mode

**Verify mode:** build-only — no screen exists yet; the build and the component tests passing are the check.

## Verification Notes

| Criterion | Role | Test data | Source | Expected | Verifiable |
|-----------|------|-----------|--------|----------|------------|
| [unit] `npm test` in `web/` exits 0 with a test that renders `AppShell` and finds the header and the content slot. | n/a | none | — | the test command exits 0 | yes |
| [unit] A test renders `Button` with the label Save and finds a button named Save. | n/a | none | — | the test passes | yes |
| [unit] A test renders `DataTable` with two rows and finds two table rows below the header row. | n/a | none | — | the test passes | yes |
| [unit] `npm run build` in `web/` exits 0. | n/a | none | — | the build command exits 0 | yes |

## Writes

None.

## Reads

None.

## Signals

```json
{"services_identified": 1, "symbols_resolved": 0, "prior_art_found": false, "complexity": "simple", "exploration_depth": "standard", "Strategy": "Balanced", "Decision": "One theme file, one layout shell and two shared components, built before any screen", "AffectedServices": "web", "TargetSymbols": "", "Kind": "enabler", "Serves": [], "Enables": ["O1"]}
```
