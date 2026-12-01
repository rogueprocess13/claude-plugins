# Proposal: Conduit-lite

Recall fixture for planner-open-gap-overlap (slice C2, task 2.4). The two
`policy` rows below are the real root-cause rows of the R4 defect: both were
closed by an `architecture:` quote although the sealed intent lists them under
Open Gaps. Wording reduced to the public Conduit/RealWorld vocabulary.

## Parameters

| Name | Key | Kind | Default | Value | Source |
|------|-----|------|---------|-------|--------|
| API port | `backend.port` | fixed | 3000 | 3000 | intent:"Express API port 3000" |
| Limit or offset that is not a non-negative integer | `list-invalid-paging` | policy | the default is used and no error is returned | the default is used and no error is returned | architecture:"A value that is not a non-negative integer falls back to the default (20 / 0). No error." |
| Title that leaves an empty slug | `slug-empty-title` | policy | rejected with the blank-title error | rejected with the blank-title error | architecture:"Title that slugifies to an empty string" |
| Password hash cost | `auth.bcrypt_cost` | fixed | 10 | 10 | architecture:"bcrypt with a cost of 10" |
| Article author on a profile page | `ui.profile_articles` | policy | the author's own articles | the author's own articles | discovery:"the profile page lists the author's own articles" |
