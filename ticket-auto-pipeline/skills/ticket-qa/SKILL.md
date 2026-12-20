---
name: ticket-qa
description: Runs one independent QA pass on a bug ticket that already passed VERIFY, with a fresh agent that never saw the fix, then asks the person to label each finding. Changes nothing on the ticket. Use when the user says "/ticket-qa {ID}", "QA ticket {ID}", "independent QA on {ID}", or "/ticket-qa report". Started by a person, never by the pipeline.
---

# Ticket QA

A trial. It answers one question: does a tester who never saw the fix find real defects that VERIFY missed? After 10 tickets `report` says whether the numbers support an automatic step.

```
/ticket-qa <TICKET-ID> [--user EMAIL | --no-login]
/ticket-qa report
```

Run it from the tickets root, in a session that has not run `/ticket-auto`. `report`: run `bash ~/.claude/skills/lib/qa-explore.sh report`, show its output and stop.

Rules for you:
- Never read the ticket's plan, notes or diff, and never tell the agent anything about them.
- Never file a ticket, comment, or fire a trigger. The person decides what to do with a finding.
- Never ask for a password in the chat.
- After `prepare` succeeded, every way out that is not `done` runs `bash ~/.claude/skills/lib/qa-explore.sh stop --run "{QA_RUN}"`. This also holds when a step fails or the person stops the run.

## Step 1: Ask

Tell the person, then wait for a yes: this restarts the local app stack from the ticket's branch and resets this ticket's verify worktrees. Anything else they have running on those ports stops. It can leave test rows in the local database. The test data VERIFY loaded is not loaded again, so an `env-start.sh` that rebuilds the database leaves QA without it.

## Step 2: Prepare

```bash
bash ~/.claude/skills/lib/qa-explore.sh prepare {TICKET-ID} {--user EMAIL | --no-login, as given}
```

On a non-zero exit show the message and stop. Keep the printed values. If `QA_LINES_REMOVED` is not 0, tell the person how many lines of the ticket text and the two pages the agent does not see, because they may hold a password.

## Step 3: Plan, then seal

Spawn `ticket-auto-pipeline:ticket-qa-agent` with exactly this prompt:

> PLAN. Folder: {QA_AGENT_DIR}. Write {QA_AGENT_DIR}/checklist.md.

```bash
bash ~/.claude/skills/lib/qa-explore.sh seal --run "{QA_RUN}"
```

If `seal` refuses the checklist, spawn the agent once more with the same prompt plus the message. A second refusal: stop.

## Step 4: Start the app

Use a Bash timeout of 600000 ms:

```bash
bash ~/.claude/skills/lib/qa-explore.sh up --run "{QA_RUN}"
```

`QA_SERVED=unchecked`: tell the person that the script could not prove that the app serves this branch.

## Step 5: Run

Spawn a new `ticket-auto-pipeline:ticket-qa-agent` with exactly this prompt:

> RUN. Folder: {QA_AGENT_DIR}. App: {QA_LOCAL_URL}. Write {QA_AGENT_DIR}/findings.md.

```bash
bash ~/.claude/skills/lib/qa-explore.sh done --run "{QA_RUN}"
```

`done` releases the stack and deletes the private folder. On a non-zero exit the run does not count: say why.

## Step 6: Label

Show every `FINDING` line. Then ask the person for one label each. Do not suggest one.

| Label | Meaning |
|-------|---------|
| `new` | a real defect that VERIFY did not note |
| `known` | real, but VERIFY noted it: see "Observations" in the ticket's verdict comment (`QA_VERIFY_OBSERVATIONS` is their number) |
| `noise` | not a defect |

```bash
bash ~/.claude/skills/lib/qa-explore.sh label "{QA_RUN_ID}" {ROW} {new|known|noise}
bash ~/.claude/skills/lib/qa-explore.sh report
```

A finding the person does not want to label now stays unlabelled; give them the command. End with the report, the path in `QA_FILE`, and one line: the local stack still serves {TICKET-ID}, and it tested the ticket's branch, not the merged result.
