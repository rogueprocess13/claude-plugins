## Decisions

- `param:session_timeout` = 30 min — defaulted (planner default, no rule asks)
- [ ] acceptance criteria wording kept — confirmed; see ## Acceptance in the plan
- test user `admin` — log in as admin, email: qa-owner@example.com, **User:** admin — confirmed
- testdata — seed data prerequisite fixture: confirmed (test data before testing)
- outcome:O2 — steps to reproduce, to reproduce the bug go to settings — assumed
- **Scope:** backend worker queue only — sourced; was ## Scope in the brief
- | Layer | API | worker | — assumed
- `Settings > Profile` is the page — open; **Navigation Path:** Settings > Profile
- retry limit 5 attempts on the `billing/worker` service endpoint, cron job, database migration — deferred
- moved from ## Test User and ## Test Data in an earlier draft — open
1. Go to Settings
2. Click Save
3. Verify that the toast should appear

| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | page |

| Navigation path | Expected behavior |
| --------------- | ----------------- |
| Settings > Profile | saved |
