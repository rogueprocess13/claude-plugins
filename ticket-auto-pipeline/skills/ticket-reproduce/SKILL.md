---
name: ticket-reproduce
description: Derives a concrete browser reproduction plan from a Linear ticket, writes it to reproduce.md in the ticket directory, then navigates UAT step-by-step using playwright-cli to confirm the bug. Use when the user says "/ticket-reproduce {ID}", "reproduce ticket {ID}", or "verify bug {ID}". Accepts optional --from-auto and --from-step flags.
---

# Ticket Reproduce

You have been given a ticket ID as the argument (e.g. `ABC-123`), with optional flags:
- `--from-auto` — called by ticket-auto. Suppresses all user prompts. Missing credentials or nav failures produce a diagnostic BLOCKED instead of asking the user. Enables pipeline logging and heartbeat.
- `--from-step <step>` — resume from a specific sub-step after a crash. See Step Dispatch below.

Parse the arguments before proceeding. Set `FROM_AUTO=true` if `--from-auto` is present. Set `FROM_STEP` if `--from-step` is provided.

## Pipeline Preamble

If `--from-auto` is present in the arguments, follow the auto-pipeline preamble in `~/.claude/skills/lib/skill-preamble-auto.md` with parameters: TICKET_ID=<from args>, PHASE=REPRODUCE, HAS_LINEAR_ACCESS=true, LINEAR_OPS=save_comment, HAS_LOGGING=true, HAS_HEARTBEAT=true. Before starting, source the project context: `source ~/.claude/skills/lib/ticket-env.sh {TICKET_ID}`. Otherwise, follow the full pipeline preamble in `~/.claude/skills/lib/skill-preamble.md` with parameters: TICKET_ID=<from args>, PHASE=REPRODUCE, FROM_FLAG=none, HAS_LINEAR_ACCESS=true, LINEAR_OPS=save_comment, HAS_GUARD=true, HAS_PROJECT_CONTEXT=false, HAS_LOGGING=true, HAS_HEARTBEAT=true, HAS_STEP_DISPATCH=true, HAS_TASK_TRACKER=false

When `--from-auto` is set, source `~/.claude/skills/lib/heartbeat.sh` and write pipeline log entries.

### Heartbeat points
- **Reproduce start**: on skill entry with `--from-auto`, write `hb-wrap.sh heartbeat "reproduce-start" "start" "reproduction attempt begins"`
- **Reproduce result**: after final determination, write `hb-wrap.sh heartbeat "reproduce-result" "{REPRODUCED|NOT_REPRODUCED|BLOCKED}" "reproduction complete" '{"result":"...","assertion_field":"...","blocker":"..."}'`
- **Sufficiency fail**: if Step 3b blocks on missing info, write `hb-wrap.sh heartbeat "reproduce-blocked" "fail" "insufficient detail to reproduce" '{"gaps":["..."]}'`

### Step dispatch
| `--from-step` value | Skip to |
|---------------------|---------|
| `reproduce` | Step 2 (load app knowledge) |
| `execute` | Step 6 (execute in browser) |
| `record` | Step 7 (record result) |
| *(empty)* | Step 1 (setup workspace) |

---

## Guard — Verify working directory

Run `basename "$(pwd)"`. If the result is NOT `tickets`, abort immediately and tell the user to `cd` to the tickets workspace and re-run.

### No-browser hosts

Run `bash ~/.claude/skills/lib/verify-mode.sh browser-check reproduce {--from-auto, when set}`. On a non-zero exit this host forbids the browser (`VERIFY_NO_BROWSER=true`): show the printed text and stop. It has logged `BLOCKED` itself.

### Pipeline log entry (--from-auto)
When `--from-auto` is set, write the start log entry before proceeding:

```bash
bash ~/.claude/skills/lib/plog.sh REPRODUCE reproduce start
```

---

## Credentials

Read `$HOME/.claude/skills/ticket-reproduce/credentials.md` to look up the password for the user and environment before any login attempt. The credentials file is the source of truth — never assume a default password.

---

## Step 1 — Set up local workspace

Call ticket-setup's script, never the slash command (no phase agent holds the Skill tool, #667): `bash ~/.claude/skills/ticket-setup/setup.sh "{TICKET-ID}"`. A non-zero exit is a broken workspace: stop. Otherwise read `context.md` in its JSON's `ticket_dir`; continue to Step 2.

### Sub-step log (--from-auto)
```bash
bash ~/.claude/skills/lib/plog.sh REPRODUCE setup done
```

---

## Step 1.5 — Create task tracker

Interactive runs only (no phase agent holds a task tool): one tracker task per step, 2 to 8. Every run writes this trace file at session end:

```bash
cat > {ticket-dir}/reproduce-session.md << 'TRACE'
# reproduce session — {ISSUE-ID}
**Date:** {today}
**Result:** {REPRODUCED|NOT REPRODUCED|BLOCKED}

## Step trace
- [x] Step 2: Load app knowledge — done
- [x] Step 3: Derive plan — {N} steps
- [x] Step 3b: Sufficiency check — {pass|gaps found}
- [x] Step 4: Write reproduce.md — done
- [x] Step 5: Present plan — confirmed
- [x] Step 6: Execute in browser — {N} steps navigated
- [x] Step 7: Record result — {outcome}
- [x] Step 8: Report — done
TRACE
```

---

## Step 2 — Load app knowledge and credentials

Read the credentials (above), and the two files whose paths come from one script, never from you:

```bash
eval "$(bash ~/.claude/skills/lib/app-knowledge-path.sh)"; echo "NAV=$APP_NAV_FILE KNOWLEDGE=$APP_KNOWLEDGE_FILE"; cat "$APP_KNOWLEDGE_FILE" "$APP_NAV_FILE" 2>/dev/null
if [ "$APP_KNOWLEDGE_REASON" = not-moved ]; then bash ~/.claude/skills/lib/plog.sh REPRODUCE setup warning "App knowledge not moved to WIKI_ROOT/app: using the tickets-folder files"; fi
```

Knowledge: roles, states, quirks by feature area. Navigation: click paths per area. Either may be empty (never assume role rules). Their `## Errata` entries count too.

From the ticket-setup output (or context.md), extract:
- **User** to log in as (look for a "User:" or "Log in as" field in the description)
- **Steps to Reproduce** — numbered list of user actions
- **Bug observation** — what is wrong / what to look for at the assertion point

---

## Step 3 — Derive the reproduction plan

Using context.md's steps and the two files, make each step a concrete navigation action.

For each original step, produce:
- **Action**: what to do in the browser (navigate to URL, click element by label, fill field, select option)
- **Path/selector hint**: known URL path or UI element label
- **Prerequisite** (if any): what state the system must be in first

Apply these navigation rules:
- **Never use `page.goto()` for in-app navigation** — the app loses session state on a full reload. Always click through the UI.
- Use the navigation file (entries and errata) for known area → click paths. If the area isn't listed, derive navigation from the knowledge file if it records any, else from the UI itself.
- If the nav bar is missing menu items this user's role should see after login, navigate to the root URL (`/`) to restore the session, then log in again

For the **assertion step** (the final "observe" step), be explicit about:
- What value is currently shown (the bug)
- What value should be shown (the expected)
- Where exactly to look in the UI (page, section, field name)

If any step is ambiguous or requires a specific record that may not exist, note it as a **prerequisite gap**.

---

## Step 3b — Sufficiency check

Before writing the plan, assess whether the ticket provides enough detail to actually execute the reproduction without guessing.

**Required information checklist:**
- [ ] Which specific record to use (e.g. which order, which case, which customer) — OR explicit instruction to create a new one
- [ ] Which user to log in as
- [ ] Clear assertion: what to observe and where (page/section/field)
- [ ] Any prerequisite state the record must be in (e.g. order state = SHIPPED)

**Missing info that blocks reproduction**, e.g.: "Open the orders list" with no order named (reference, customer); "Record a payment" without saying new or existing; "Observe the entry" without saying which; no user.

**If any required information is missing:**

1. List every gap clearly.
2. Post a comment on the Linear ticket. Use the standard Linear access strategy:
   - If `$LINEAR_API_KEY` is set: `source ~/.claude/skills/lib/linear-api.sh && save_comment "{TICKET-ID}" "<comment body>"`
   - Otherwise (no Linear MCP tool in a phase agent): put the comment body in your report and say it was not posted

   Comment body:
   ```
   **Reproduction blocked — additional information required**

   To reproduce this issue I need the following details:

   - {gap 1: e.g. "Which order should I use? Please provide the reference number or customer name."}
   - {gap 2: e.g. "Should I record a new payment or look at an existing one? If existing, which one?"}
   - {gap 3: etc.}

   Once these details are provided I can proceed with the reproduction.
   ```

3. When `--from-auto`:
   - Write `bash ~/.claude/skills/lib/plog.sh REPRODUCE reproduce done "BLOCKED"`
   - Fire `hb-wrap.sh heartbeat "reproduce-result" "BLOCKED" "insufficient detail" '{"gaps":["..."]}'`
   - Output `REPRODUCE_RESULT=BLOCKED` and stop. Do NOT prompt the user.

4. When interactive (no `--from-auto`), report to the user:
   ```
   ## {TICKET-ID} — Reproduction blocked

   Insufficient detail to reproduce. Comment posted on Linear requesting:
   - {gap 1}
   - {gap 2}

   Waiting for reporter to respond before proceeding.
   ```

5. **Stop. Do not proceed to Step 4.**

**If all required information is present:** proceed to Step 4.

---

## Step 4 — Write reproduce.md

Write the plan to `{ticket-dir}/reproduce.md`:

```markdown
# Reproduction Plan — {TICKET-ID}

**Environment:** UAT — {UAT_URL}
**User:** {email}
**Generated:** {today's date}

---

## Prerequisites

- {List any required system state — e.g. "An order in SHIPPED state must exist and belong to the user's organisation"}

---

## Steps

| # | Action | Detail | Assert |
|---|--------|--------|--------|
| 1 | Log in | Navigate to {UAT_URL}, fill username = {email} and the password from credentials.md (never written into this plan), submit the login form | Nav bar shows the authenticated-session marker (from app-knowledge, if recorded) |
| 2 | ... | ... | — |
| N | Observe bug | Navigate to {page}, find {field} | **BUG:** Shows "{actual value}" — Expected: "{expected value}" |

---

## Expected vs Actual

| Field | Expected | Actual (bug) |
|-------|----------|--------------|
| {field name} | {correct value} | {wrong value shown} |

---

## Result

<!-- Filled in after navigation -->
**Status:** PENDING
**Reproduced:** —
**Notes:** —
**Screenshot:** —
```

### Sub-step log (--from-auto)
```bash
bash ~/.claude/skills/lib/plog.sh REPRODUCE plan done
```

---

## Step 5 — Present plan and confirm

When `--from-auto`: auto-proceed without user confirmation. Log the plan summary and continue to Step 6.

When interactive (no `--from-auto`):

Show the user the reproduction plan in a concise summary:

```
## Reproduction Plan — {TICKET-ID}

**User:** {email}
**Environment:** UAT

**Steps:**
1. {step}
2. {step}
...

**Assertion:** At step N, {field} should show "{expected}" but bug shows "{actual}".

**Prerequisite gaps:** {any gaps found, or "None"}

---
Ready to navigate UAT and execute these steps?
```

**Wait for user confirmation before proceeding.**

---

## Step 6 — Execute in browser via playwright-cli

Open a browser and navigate UAT step by step.

### Login
```bash
playwright-cli open {UAT_URL}
playwright-cli snapshot
# Fill login form
playwright-cli fill [username field ref] "{email}"
playwright-cli fill [password field ref] "{password from credentials.md}"
playwright-cli click [sign in button ref]
playwright-cli snapshot
```

Confirm login success: the nav bar must show the app's authenticated-session marker (as app-knowledge records it, if it does). If login fails or the nav bar is incomplete, note it and reload the app root once — the root URL is the one direct navigation the session rules allow, because it re-runs the app's own auth bootstrap — then reach the feature area by clicking through the UI:
```bash
playwright-cli goto {UAT_URL}/
playwright-cli snapshot
```

### Execute each step

For each step in the plan:
1. Perform the action using playwright-cli commands
2. Take a snapshot after each significant action
3. Note what is visible — if a step fails (element not found, access denied, missing data), record the blocker and continue where possible

### Assertion step

At the assertion point:
```bash
playwright-cli snapshot
playwright-cli screenshot --filename={ticket-id}-assertion.png
```

Read the snapshot carefully. Compare the actual value shown against the expected value from the plan.

### Sub-step log (--from-auto)
```bash
bash ~/.claude/skills/lib/plog.sh REPRODUCE execute done
```

---

## Step 7 — Record result

Update `reproduce.md` — fill in the Result section:
- `Status`: REPRODUCED or NOT REPRODUCED or BLOCKED
- `Reproduced`: yes / no / blocked
- `Notes`: what was observed at the assertion point (exact text seen)
- `Screenshot`: path to screenshot file (relative to ticket dir)

Also append to `{ticket-dir}/notes.md`:

```markdown
### {today's date} — Reproduction run
- **Result:** REPRODUCED / NOT REPRODUCED / BLOCKED
- **Observed:** "{exact value seen at assertion point}"
- **Expected:** "{correct value}"
- **Screenshot:** attachments/{ticket-id}-assertion.png
```

Move the screenshot to `{ticket-dir}/attachments/` if captured.

---

## Step 8 — Report result and handoff

When `--from-auto`, write pipeline log and heartbeat before the report:

```bash
bash ~/.claude/skills/lib/plog.sh REPRODUCE reproduce done "{REPRODUCED|NOT_REPRODUCED|BLOCKED}"
hb-wrap.sh heartbeat "reproduce-result" "{result}" "reproduction complete" '{"result":"{REPRODUCED|NOT_REPRODUCED|BLOCKED}","assertion_field":"{field}","screenshot":"{path}"}'
```

Then output the orchestrator handoff block (both `--from-auto` and interactive):

```
REPRODUCE_RESULT={REPRODUCED|NOT_REPRODUCED|BLOCKED}
REPRODUCE_ASSERTION_FIELD={field name}
REPRODUCE_EXPECTED={expected value}
REPRODUCE_OBSERVED={actual value}
REPRODUCE_SCREENSHOT={path or "not captured"}
```

{If BLOCKED: also output `REPRODUCE_BLOCKER={reason}`}

Then report to the user:

```
## {TICKET-ID} — Reproduction Result

**Status:** REPRODUCED ✓ / NOT REPRODUCED / BLOCKED

**Assertion:**
- Field: {field name}
- Expected: "{expected}"
- Observed: "{actual}"

**Screenshot:** {path or "not captured"}

{If BLOCKED: explain what prevented reproduction and what prerequisite is missing}

{If NOT REPRODUCED: note whether the bug may be fixed already or environment-specific}
```
