---
name: ticket-approve
description: Tells the user how to approve a Linear ticket held at the entry gate. Approval is a person's decision, so this skill never approves — it prints the command for the user to run in their own terminal. Use when the user says "/ticket-approve {ID}", "approve ticket {ID}", or "approve {ID}".
---

# Ticket Approve

An approval is recorded only by `approve.sh`, run by a person at a terminal. It, `flow.sh` and the manifest writer refuse an agent or fleetd-worker session and a missing terminal. Do **not** run the script, `flow.sh human-approve` or a manifest write yourself, and do not look for a way round the refusal.

## Usage

```
/ticket-approve <TICKET-ID>
```

## Execution

Print this, with the ticket id filled in, and stop:

```
Run this in your own terminal, from the tickets root:

  bash ~/.claude/skills/ticket-approve/approve.sh <TICKET-ID>

It shows the plan and any Regression Risk. One typed answer records both:
the risk id if a risk is shown, else the ticket id. Then re-run /ticket-auto <TICKET-ID>.
```

Remind the user to answer the appraisal comment's open questions first. Exits: 3 `REPOS_ROOT` not resolved (export it or run from the tickets root); 4 no terminal; 20 approved, risk not acknowledged (run the `regression-ack.sh` command printed).
