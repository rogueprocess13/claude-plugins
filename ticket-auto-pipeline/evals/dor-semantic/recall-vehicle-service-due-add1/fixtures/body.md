## Summary

Show fleet managers which vehicles are due for service and let them book it.

## Background / Motivation

Managers keep service dates in a spreadsheet, and vehicles run past their service distance unnoticed.

## Proposed Behaviour

The vehicle list gains a Service due view, and a vehicle's page gains a Book service action.

## Acceptance Criteria

- [ ] The Service due view lists every vehicle whose distance since the last service is above its service interval
- [ ] A vehicle that already has a service booking shows the booked date instead of the Book service action
- [ ] A vehicle marked as sold never appears in the Service due view
- [ ] The Service due view has columns for registration, distance since service and interval
- [ ] A vehicle with a service booking that was cancelled returns to the Service due view

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | vehicle-list |
| BE | vehicle-svc | ServiceController |

## Test User

`fleetmanager@example.com` — password `admin` (manager)

## Navigation Path

`Vehicles > Service due`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | The Service due view lists every vehicle whose distance since the last service is above its service interval | manager | Vehicles > Service due | 8 vehicles, 3 of them past their service interval (Source: seeded-by:fleet-vehicle-test-data-pack) | 3 rows | ✓ |
| 2 | A vehicle that already has a service booking shows the booked date instead of the Book service action | manager | Vehicles > Service due | one vehicle with a service booked for a date next week (Source: seeded-by:fleet-vehicle-test-data-pack) | the booked date is shown and Book service is absent | ✓ |
| 3 | A vehicle marked as sold never appears in the Service due view | manager | Vehicles > Service due | one sold vehicle that is past its service interval (Source: seeded-by:fleet-vehicle-test-data-pack) | the vehicle is not listed | ✓ |
| 4 | The Service due view has columns for registration, distance since service and interval | manager | Vehicles > Service due | none | the three columns are present | ✓ |
| 5 | A vehicle with a service booking that was cancelled returns to the Service due view | manager | Vehicles > Service due | none | the vehicle is listed under Service due again | ✓ |

## Test Data Prerequisites

- 8 vehicles, 3 of them past their service interval. Source: seeded-by:fleet-vehicle-test-data-pack
- one vehicle with a service booked for a date next week. Source: seeded-by:fleet-vehicle-test-data-pack
- one sold vehicle that is past its service interval. Source: seeded-by:fleet-vehicle-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Add a Service due view and a Book service action
**Affected Services:** gateway, vehicle-svc
**Target Symbols:** ServiceController:src/vehicle/ServiceController.java:44
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
