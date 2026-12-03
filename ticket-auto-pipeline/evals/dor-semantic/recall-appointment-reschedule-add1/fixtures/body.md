## Summary

Let reception staff reschedule a booked appointment without cancelling it.

## Background / Motivation

Reception cancels and re-books to move an appointment, which sends the patient two confusing messages.

## Proposed Behaviour

The appointment detail page gains a Reschedule action that moves the appointment to another free slot and sends one message.

## Acceptance Criteria

- [ ] Rescheduling a booked appointment to a free slot moves it and keeps the same appointment number
- [ ] An appointment that has already started cannot be rescheduled
- [ ] A slot that another patient holds is not offered as a new time
- [ ] The Reschedule dialog shows the current date and time of the appointment
- [ ] Rescheduling an appointment that belongs to a recurring series moves only that one occurrence

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | appointment-detail |
| BE | booking-svc | AppointmentController |

## Test User

`reception@example.com` — password `admin` (receptionist)

## Navigation Path

`Clinic > Appointments`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | Rescheduling a booked appointment to a free slot moves it and keeps the same appointment number | receptionist | Clinic > Appointments | one booked appointment and one free slot with the same practitioner (Source: seeded-by:clinic-test-data-pack) | the appointment shows the new time and the same number | ✓ |
| 2 | An appointment that has already started cannot be rescheduled | receptionist | Clinic > Appointments | one appointment whose start time is in the past (Source: seeded-by:clinic-test-data-pack) | Reschedule action absent | ✓ |
| 3 | A slot that another patient holds is not offered as a new time | receptionist | Clinic > Appointments | one slot already booked by a second patient (Source: seeded-by:clinic-test-data-pack) | the slot is not listed | ✓ |
| 4 | The Reschedule dialog shows the current date and time of the appointment | receptionist | Clinic > Appointments | none | the current date and time are shown | ✓ |
| 5 | Rescheduling an appointment that belongs to a recurring series moves only that one occurrence | receptionist | Clinic > Appointments | none | the other occurrences keep their times | ✓ |

## Test Data Prerequisites

- one booked appointment and one free slot with the same practitioner. Source: seeded-by:clinic-test-data-pack
- one appointment whose start time is in the past. Source: seeded-by:clinic-test-data-pack
- one slot already booked by a second patient. Source: seeded-by:clinic-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Add a Reschedule action to appointments
**Affected Services:** gateway, booking-svc
**Target Symbols:** AppointmentController:src/booking/AppointmentController.java:77
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
