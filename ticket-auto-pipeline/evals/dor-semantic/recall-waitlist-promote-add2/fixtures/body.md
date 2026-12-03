## Summary

Promote the first waitlisted student when an enrolled student drops a course.

## Background / Motivation

Course administrators watch for dropped seats and enrol waitlisted students by hand, often days late.

## Proposed Behaviour

When a student drops a full course, the first student on the waitlist is enrolled and told about it.

## Acceptance Criteria

- [ ] Dropping a student from a full course enrols the first student on its waitlist
- [ ] Dropping a student from a course with an empty waitlist leaves one seat free
- [ ] A waitlisted student who is already enrolled in a course at the same time is skipped
- [ ] The roster page shows the waitlist length next to the seat count
- [ ] Promotion into a course that has a prerequisite checks the student has passed it

## Scope

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | course-roster |
| BE | enrolment-svc | WaitlistService |

## Test User

`courseadmin@example.com` — password `admin` (administrator)

## Navigation Path

`Courses > Roster`

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|-----------|------------|-----------------|------------------|-------------------|------------|
| 1 | Dropping a student from a full course enrols the first student on its waitlist | administrator | Courses > Roster | one full course with 3 students on its waitlist (Source: seeded-by:course-test-data-pack) | the first waitlisted student is on the roster | ✓ |
| 2 | Dropping a student from a course with an empty waitlist leaves one seat free | administrator | Courses > Roster | one full course with no waitlist (Source: seeded-by:course-test-data-pack) | the roster shows one free seat | ✓ |
| 3 | A waitlisted student who is already enrolled in a course at the same time is skipped | administrator | Courses > Roster | a waitlisted student enrolled in another course with the same timetable slot (Source: seeded-by:course-test-data-pack) | the next waitlisted student is enrolled | ✓ |
| 4 | The roster page shows the waitlist length next to the seat count | administrator | Courses > Roster | none | a waitlist count beside the seat count | ✓ |
| 5 | Promotion into a course that has a prerequisite checks the student has passed it | administrator | Courses > Roster | none | a student without the prerequisite is skipped | ✓ |

## Test Data Prerequisites

- one full course with 3 students on its waitlist. Source: seeded-by:course-test-data-pack
- one full course with no waitlist. Source: seeded-by:course-test-data-pack
- a waitlisted student enrolled in another course with the same timetable slot. Source: seeded-by:course-test-data-pack

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** TKT-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Promote from the waitlist automatically on a drop
**Affected Services:** gateway, enrolment-svc
**Target Symbols:** WaitlistService:src/enrolment/WaitlistService.java:118
**Pre-approved:** true
**Generated:** 2026-10-12T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1
