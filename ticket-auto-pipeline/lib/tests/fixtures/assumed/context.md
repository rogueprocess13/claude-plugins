# T-1: The lantern panel says when a save worked

**Linear:** https://tracker.example/T-1
**Labels:** Bug, Lantern Panel

---

## Description

The lantern panel should tell the keeper that a save worked, in one short line.

## Technical Context

The lantern panel already has three live regions. Change only the save line, keeping one `role="status"` region for the save message and leaving the other two as they are.

### Notes for the builder

The *save line* lives in the panel footer, next to the wick counter.

## Scope

- The lantern panel footer component and its test.
- Nothing in the wick counter.

## Acceptance Criteria

1. The page has exactly one element with `role="status"` after a save.
2. The save line reads "Lantern saved" for three seconds.
- [ ] The wick counter does not change.

## Out of Scope

Retiring the old ember banner.

---

## Links & Attachments

None

---

## Comments

**Keeper** (2026-01-02T10:00:00Z):
Please retire the old ember banner in the same change.
