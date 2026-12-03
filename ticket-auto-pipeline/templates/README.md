# Linear Ticket Templates

Five templates for creating well-structured Linear tickets that work cleanly with the ticket-auto pipeline.

| Template | Label to set | Use when |
| -------- | ------------ | -------- |
| `bug.md` | `bug` | Something that worked before is now broken |
| `feature.md` | `feature` | Net-new capability that doesn't exist yet |
| `improvement.md` | `improvement` | Improving or extending an existing feature |
| `security.md` | `security` + `bug` or `improvement` | Vulnerability, auth bypass, data exposure, or hardening |
| `chore.md` | `chore` | Maintenance tasks — dependency updates, refactoring, tooling, infra changes |

> **Note:** Task type is set via the Linear `Type` label (`bug`, `feature`, `improvement`, `security`, `chore`), not a field within the template body. The `Type` label drives template selection and body validation at the pipeline entry gate.

## Why These Fields

Each field maps to a specific pipeline phase:

| Field | Used by |
| ----- | ------- |
| **Acceptance Criteria** (atomic checkboxes) | `ticket-verify` — each item becomes one browser assertion |
| **Test User** | `ticket-verify` pre-flight — avoids fallback guessing |
| **Navigation Path** (click-by-click) | `ticket-verify` — Angular loses session on direct URL navigation. The readiness check needs a real click path here; the heading alone, a `TBD`, or a Verification Plan column header does not count |
| **Scope table** | `ticket-appraise` — fires multi-service / cross-layer complexity axes |
| **Steps to Reproduce** | `ticket-verify` — used verbatim during reproduction runs |
| **Test Data Prerequisites** | `ticket-verify` pre-flight — gates whether the run can start |
| **Verify Mode** (`**Verify mode:** <shape>`) | `ticket-verify` and the entry gate — an explicit `browser`, `api-only`, `diff-only`, `build-only` or `live-backend` overrides the pipeline's own guess from the ticket text (`lib/verify-mode.sh`) |
| **Design reference** (feature, improvement with a screen) | `ticket-verify` compares each changed screen at 1280px and 390px with the design and marks every region; `ticket-pr-review` fails a `match` region verify found missing or different. The readiness check flags a UI ticket without it (`DESIGN_REF_MISSING`: advisory, blocking when the project sets `DESIGN_ROOT`). `**Design:** none — <reason>` says a screen has no design (`lib/design-ref.sh`) |
| **Errors and Edge Cases** (feature, improvement) | `ticket-implement` — failure, check order, bad input, late responses and unauthorised viewers are stated instead of guessed; each stated behaviour needs its own criterion |

## Key Rules

- **Acceptance criteria must be atomic** — one observable fact per line, no "and"
- **No raw URLs in Navigation Path** — always `Menu > Submenu > Page` click paths
- **Test User must be explicit** — `gerhard.steyn` / `admin`, not just "a logged-in user"
- **Scope table must list all affected layers** — FE + BE entries trigger cross-layer complexity scoring
- **Criteria hold on the PR branch** — never "on `develop`" or "once merged"; group the fields of one response or page into one criterion
