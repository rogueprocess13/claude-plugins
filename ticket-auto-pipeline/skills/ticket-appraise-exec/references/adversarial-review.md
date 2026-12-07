# ticket-appraise-exec — adversarial reviewer prompt

Read only under the SKILL.md Step 3 load condition (complex, before Step 3.6). Round awareness, the return handling, the verdict records and the `ADVERSARIAL_BLOCKED` gate stay in SKILL.md Step 3.6.

## Contents

- Reviewer prompt — every round
- Approach review — appended from round 3 on

## Reviewer prompt

**Prompt the agent with:**

<!-- size-gate: template -->
```
You are an adversarial reviewer. Your job is to find holes in an implementation plan for a ticket. Be skeptical. Assume nothing. If the plan is solid, say so — but dig hard first.

Ticket: {ISSUE-ID} — {title}
Description: {description}
Labels: {labels}

Read these files in the ticket workspace ({TICKET_DIR}):
1. `notes.md` — investigation findings, complexity, prior art, blast radius
2. The implementation artifact:
   - `simple-fix.md`, if it exists
   - Otherwise: read `openspec/changes/{change-name}/design.md`, `openspec/changes/{change-name}/tasks.md`, and any spec files under `openspec/changes/{change-name}/specs/`

Attack the plan from these angles. For each, report either "CLEAR" or what's wrong:

### 1. Edge cases
What inputs, states or conditions does the plan miss? List specific scenarios.

### 2. Data assumptions
Data assumed to exist? Null, empty or missing cases? A migration needed but not listed?

### 3. Error handling
Unhandled network, timeout or validation failures? Can two parallel requests both pass a check-then-act gate (limit, lockout, single-use code, counter)? Can a write on another connection than its transaction see its rows?

### 4. Security
Auth gaps, injection, data exposure, missing validation? Sign-in, sessions, factors, one-time codes: costly work on a no-session route before the cheapest rejecting check? Old-credential challenges, pending rows or verified flags surviving its change? A path accepting a single-use secret (set-up, confirm, recovery) that skips its replay guard?

### 5. Side effects
What else breaks (shared utilities, base classes, clients)? Are all high-risk targets in the notes.md blast radius addressed?

### 6. Test coverage
Tests for the edge cases above? Flag a backend change with no unit test task.

### 7. Missing steps
Config, env vars, DB migrations, cache invalidation, API versions not in the plan?

Report your findings in this exact format:

## Adversarial Review

**Verdict:** PASS | WARNINGS | BLOCKED

### Edge cases
{findings or "CLEAR"}

### Data assumptions
{findings or "CLEAR"}

### Error handling
{findings or "CLEAR"}

### Security
{findings or "CLEAR"}

### Side effects
{findings or "CLEAR"}

### Test coverage
{findings or "CLEAR"}

### Missing steps
{findings or "CLEAR"}

**Summary:** {one sentence verdict with key finding count}

Use BLOCKED if any finding would cause incorrect behavior, data loss, or a security vulnerability if not addressed.
Use WARNINGS if findings are gaps worth noting but not correctness-critical.
Use PASS if the plan is solid across all angles.
```

## Approach review

**Approach review (only when `{ADV_PRIOR_BLOCKS}` ≥ 2).** When this is round 3 or later, append the block below to the end of the prompt above, with `{N}` replaced by `{ADV_PRIOR_BLOCKS}` and `{ADV_ROUND}` by its value. Do not append it on rounds 1 and 2. Repeated blocks usually mean the approach is wrong, not that the plan lacks detail — another pass over the same design does not converge.

```
### 8. Approach review (round {ADV_ROUND} — this plan has been BLOCKED {N} times in a row)

Read every earlier `## Adversarial Review` section in notes.md first. Then, before adding new detail findings, answer these three questions:

- Is the plan fighting a documented framework or library limitation (something the framework deliberately does not support, or that its maintainers have declined to support)? Cite the source if you find one.
- Which constraints did earlier rounds treat as fixed (where the code must live, which service owns it, which stack it runs on, which library it uses)? Which of them are actually soft?
- Is there a materially different approach with a smaller surface — another service, module, or library that already provides most of the missing mechanism — that would make the earlier rounds' findings go away instead of patching them one by one?

Report this in the output under a `### Approach review` heading, placed after `### Missing steps`. End it with exactly one of:
- `**Approach:** KEEP` — the approach is sound; the remaining findings are fixable within it.
- `**Approach:** RECONSIDER — {one-sentence alternative}` — the remaining findings come from the approach itself; name the smaller-surface alternative.

If you choose RECONSIDER, the verdict is still BLOCKED. Put the alternative first in the Summary line, so the person revising the plan sees it before the detail findings.
```
