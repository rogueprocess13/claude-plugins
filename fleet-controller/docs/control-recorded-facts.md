# Control-recorded facts

Phase 9 of the trusted-control-plane programme (openspec change
`control-recorded-facts`). This page describes what is shipped.

**Status.** Slices 1 to 7 are merged (fleet-controller 0.115.3,
ticket-auto-pipeline 0.212.0). The setting is off by default. The sections
named "(slice N)" and "Known limits of slice N" are the detail of each
slice. For a quick view, read "The setting", "What fleetd records",
"Pauses and their bounds", "The operator's directive step", "Rollback",
"A rewritten facts file" and "Not a security boundary".

| Slice | fleet-controller | What it adds |
|---|---|---|
| 1 | 0.104.0 | the setting `FLEET_CONTROL_FACTS`, its start checks, the ledger ready for a writer (`docs/decision-ledger.md`) |
| 2 | 0.105.0 | fleetd records the facts, the phase spawns and the policy approvals. |
| 7 | 0.107.0 | fleetd records its own deciding log lines as notes, and its own readers of those lines decide from the notes. Every line is still written. |
| 3 | 0.108.0 (pipeline 0.206.0) | the pipeline's scripts and fleetd read the facts; a reader only makes a decision stricter. Questions are not read yet (slice 4). |
| 4a | 0.109.0 | the `branch` fact; pull requests split into *seen* and *verified*, verified by fleetd's own GitHub read; `CONTROL_PRS` lists verified pairs only. Nothing merges or holds on it yet (slices 5 and 4c). |
| 5 | 0.111.0 (pipeline 0.208.0) | the merge rule takes the stricter of fleetd's record and the worker's files; a pull request is merged, read for feedback or closed as Done only when fleetd verified it. |
| 4b | 0.112.0 (pipeline 0.209.0) | question keys are released only by a person's act; a person's rejection resets the class; a policy approval follows the plan. |
| 4c | 0.113.0 (pipeline 0.210.0) | contradictions (looser worker-written text) give a note, a notice and a short pause that ends by itself; watched brackets with a hash check. |
| 6a | 0.114.0 (pipeline 0.211.0) | the directive as a fact: fleetd fetches each child's parent epic and its Branch Directive and records it per epic. Nothing decides from it yet (slice 6b). |
| 6b | 0.115.0 (pipeline 0.212.0) | the directive decides: a looser change of an epic's Branch Directive holds the epic's children until a person confirms it (`bin/fleet-directive-confirm.sh`) or puts it back; a tighter one takes effect at once; the merge rule and `branch-resolve.sh` read the directive fleetd holds. |

**It is not a security boundary.** fleetd and its workers run as one Linux
user. A worker can write the ledger, the pending file and the facts files.
The facts are fleetd's own record of what it saw, so a later change to a
worker-written file becomes visible. The first sight of a class or of a
question is still the worker's claim (trust on first use).

## Contents

- [The setting](#the-setting)
- [What fleetd records](#what-fleetd-records)
- [When fleetd records](#when-fleetd-records)
- [Policy records](#policy-records)
- [Epochs and baselines](#epochs-and-baselines)
- [Nothing waits on the ledger](#nothing-waits-on-the-ledger)
- [Enforcement](#enforcement)
- [The facts file](#the-facts-file)
- [Health and the dashboard](#health-and-the-dashboard)
- [fleetd's own deciding lines (slice 7)](#fleetds-own-deciding-lines-slice-7)
- [Readers (slice 3)](#readers-slice-3)
- [Pull requests and the branch fact (slice 4a)](#pull-requests-and-the-branch-fact-slice-4a)
- [The merge rule and the merge observation (slice 5)](#the-merge-rule-and-the-merge-observation-slice-5)
- [The reviewed commit (merge-at-reviewed-commit)](#the-reviewed-commit-merge-at-reviewed-commit)
- [Questions, the class reset and the approval's plan (slice 4b)](#questions-the-class-reset-and-the-approvals-plan-slice-4b)
- [The control hold and contradictions (slice 4c)](#the-control-hold-and-contradictions-slice-4c)
- [The directive as a fact (slice 6a)](#the-directive-as-a-fact-slice-6a)
- [The directive hold and the confirm (slice 6b)](#the-directive-hold-and-the-confirm-slice-6b)
- [approve.sh and the switch file](#approvesh-and-the-switch-file)
- [With the setting off](#with-the-setting-off)
- [Pauses and their bounds](#pauses-and-their-bounds)
- [The operator's directive step](#the-operators-directive-step)
- [Rollback](#rollback)
- [A rewritten facts file](#a-rewritten-facts-file)
- [Not a security boundary](#not-a-security-boundary)
- [Known limits of slice 2](#known-limits-of-slice-2)
- [Known limits of slice 7](#known-limits-of-slice-7)
- [Known limits of slice 3](#known-limits-of-slice-3)
- [Known limits of slice 4a](#known-limits-of-slice-4a)
- [Known limits of slice 5](#known-limits-of-slice-5)
- [Known limits of slice 4b](#known-limits-of-slice-4b)
- [Known limits of slice 4c](#known-limits-of-slice-4c)
- [Known limits of slice 6a](#known-limits-of-slice-6a)
- [Known limits of slice 6b](#known-limits-of-slice-6b)

## The setting

`FLEET_CONTROL_FACTS` is `true` or `false`; the default is `false`. fleetd
reads it once at start. The start checks of slice 1 still apply
(`CONTROL_FACTS_NEEDS_PHASE_DISPATCH`, `CONTROL_FACTS_PIPELINE_TOO_OLD`,
`CONTROL_FACTS_ROOT_STALE`): see `docs/decision-ledger.md`, "The setting
`FLEET_CONTROL_FACTS`". In 0.105.0 the setting was observe only (0.107.0 added fleetd's own line notes). Since
0.108.0, with ticket-auto-pipeline 0.206.0 (the flag's minimum in
`requires-flags.tsv`), the readers below use the facts; each one only makes
a decision stricter.

**Before you turn it on.** fleetd refuses to start with the setting on
(one stderr line, exit 1; `fleetd/control_facts_flag.py`) when:

- phase dispatch is off: `FLEET_PHASE_DISPATCH_ENABLE` is not `true`
  (`CONTROL_FACTS_NEEDS_PHASE_DISPATCH`). Phase dispatch itself needs
  `FLEET_ROUTER_STEP_SHELL=true`. A whole-ticket run has no fleetd
  boundary to record at.
- the installed ticket-auto-pipeline is below the `FLEET_CONTROL_FACTS`
  line of `fleet-controller/requires-flags.tsv` (0.212.0 today), cannot be
  read, or that file or line is missing (`CONTROL_FACTS_PIPELINE_TOO_OLD`).
  The shared `requires.tsv` line is not raised for the setting.
- `FLEET_SCRIPT_ROOT` is set and the root lacks `lib/control-facts.sh` or
  `lib/directive-fetch.sh`, or was built from a pipeline below that line
  (`CONTROL_FACTS_ROOT_STALE`). Build the root again after the update.

A person who runs `approve.sh`, `reject.sh` or
`bin/fleet-directive-confirm.sh` needs a shell that finds fleetd's control
root ("approve.sh and the switch file"). To turn the setting off again,
read "Rollback".

Start fleetd through `bin/fleetd-start.sh`, or as
`python3 <folder>/fleetd/__main__.py`. Those scripts do not see a fleetd
started as `python -m fleet-controller.fleetd` (same section), so with the
setting on fleetd refuses that start (`CONTROL_FACTS_START_NOT_SEEN`).

With the setting on, fleetd loads `fleetd/facts.py` and starts one
background thread. The main loop hands that thread what each boundary saw
and goes on at once. The thread opens the ledger
(`<control root>/control-ledger/`), applies the observations, writes the
facts files and appends the records.

## What fleetd records

Six facts per ticket (five since slice 2; `branch` since slice 4a). fleetd
also keeps one fact per epic, its Branch Directive (slice 6a, "The
directive as a fact"), and the policy records below. Each change of a fact is one ledger `note` record
with topic `ticket-fact`. The record's `ext` holds `ticket`, `fact`,
`value`, `from` (the value before), `source`, `generation`, `position`,
`epoch` and `intent` (a random id that makes the append idempotent). A
`ticket-fact` note with any other shape changes no fact when the ledger is
read back; it is counted (`skipped_notes`).

| Fact | Read from | Rule |
|---|---|---|
| `mode` | at first sight: the stricter of an explicit `FLEET_WORKER_AUTONOMY` and the preamble's `AUTONOMY`, and the strictest `META\|autonomy` line; later: the strictest `META\|autonomy` line | only stricter (`auto` < `semi-auto` < `manual`); an unknown value is `manual` |
| `class` | `notes.md`, the `**Score:**` line within three lines of `## Complexity` (as `get_complexity`), from the first entry gate on | `complex` wins; `simple` never replaces `complex` |
| `questions` | the `[needs-human]` bullets of the `## Open Questions` sections of `notes.md` (as `get_open_needs_human_count`), from the first entry gate on | one key per question (sha256 of the normalised text); a key once seen stays `open` |
| `outcome` | every `META\|outcome-label` line | a list; a label once seen stays (at most 64, an odd label reads `other`) |
| `pull-requests` | `META\|pr-created` lines inside the bracket of a reaped `STEP_4_5` or `PR_ITERATE` worker; the whole log for a ticket with no facts in its epoch (a true baseline); since slice 4a also the whole log's candidates where fleetd reads pull requests on GitHub (start, dispatch, the reaps of `STEP_4_5`, `PR_ITERATE`, `STEP_4_6`) | two sets of (repository, number): *seen*, and *verified* (slice 4a, below) |
| `branch` | slice 4a: the first `META\|branch-context` line of the log for the first epoch and a baseline; the preamble's `TICKET_BRANCH`, `BASE_BRANCH`, `INTEGRATION_BRANCH` at a later epoch's first dispatch | one record (`ticket`, `base`, `integration`) per epoch; the first stands, a later differing one is a `branch-changed` note |

**Class and questions start at the first entry gate** (`STEP_2_5`), or at the
first boundary past it for a ticket fleetd never saw at its gate. What the
appraisal writes and changes before the gate (`STEP_1` to `STEP_2_2`) is
its draft: a `[needs-human]` bullet struck before the gate never becomes a
key. A restart's rebuild sets these first-gate marks for the current epoch
from a `class` fact (both marks) or a `questions` fact (the questions'
mark), and since 0.115.5 (F18e) from a `gate-seen` note (`ticket`, `epoch`,
`generation`, `position`), written only when the gate or boundary that set
a mark wrote no `class` fact; a `class-reset` note clears the class's mark
and a new epoch both, as live.

`source` is `first-sight` (the first value fleetd sees in an epoch),
`boundary` (a later change seen at a reap or a gate) or `baseline` (a value
taken at start for a ticket fleetd did not watch, below). Since slice 4a a
`pull-requests` note may also have the source `verified` (fleetd's own
GitHub read matched it; no other fact may).

**Question keys.** A bullet whose text extends a stored open question (at
least 12 characters in common, ending at a word boundary) is that question:
its text is updated in the record, the key stays. Two stored questions that
match equally well match neither, and the bullet is a new key. A struck-out
bullet with a tail (`~~question~~ Decision: x`) is the same question. In
slice 2 a key never leaves `open`: the release of a question is slice 4
("Questions, the class reset and the approval's plan (slice 4b)").

All reads of `notes.md` and of the pipeline log go through the hardened
reader (`fleetd/worker_file.py`).

## When fleetd records

| Boundary | Code | What is recorded |
|---|---|---|
| before the first preamble | `_dispatch_phase_locked` | the facts file, empty (`CONTROL_FACTS_REV=0`) |
| after the first preamble | `_dispatch_phase_locked` | the mode (and outcome labels) from the whole log; pull requests from the whole log only as a true baseline; a new epoch when fleetd recorded a `done` terminal at a lower generation |
| a dispatch that spawns nothing (a deferral, a preamble failure) | `_dispatch_phase_locked` | the facts file is removed again unless a worker runs |
| every step spawn | `spawn_phase` (also `PR_ITERATE`) | a `phase-spawn` policy record; a `plan-changed` policy record when the plan moved (below) |
| every step worker's reap | `_reap_children_locked` | facts from the log, the step's bracket and `notes.md`; a late `phase-spawn` record if the spawn's record is missing |
| an adopted worker's exit | `_poll_adopted_workers_locked` | a late `phase-spawn` record at the store's position and the worker's generation when missing; no pull requests (no bracket) |
| entry gate (`STEP_2_5`) | `_dispatch_step_locked` | facts; a `plan-approval` policy record when the gate passed and fleetd's rule gives `policy` |
| reapprove gate | `_advance_phase_dispatch_locked` | the same, rule `reapprove-gate` |
| a terminal fleetd finalizes | `NEXT_TERMINAL`, a preamble gate-stop | a `ticket-terminal` note with the generation and `done` or `stopped`; the facts file is removed |
| fleetd start | `run_observe` | a baseline for every ticket with a live worker or a hold |

No record is written for an inspector or prescan worker, or for a
synchronous bash step (`STEP_2_5`, `STEP_3`, `STEP_6`); the next spawn or
reap covers them. `docs/phase-transitions.md` lists the steps.

## Policy records

**`phase-spawn`.** One `policy` record per step spawn: type `phase-spawn`,
scheme `position-v1`, content `{ticket, position, plan_id}` (the position as
the store records it, `STEP_5#<i>` for a sequence sub-step; `plan_id` is the
plan's `plan-v1` id, or null without a readable plan), rule
`phase-dispatch`, answer `allow`, the spawn's generation. A second spawn
record of the same position and generation is not appended. A worker reaped
without its record (fleetd stopped between the spawn and the append) gets
the record at the reap, with `ext.late: true`; so does a worker this fleetd
adopted at start. The plan id is read at the spawn (`Recorder.spawned`, on
the main thread), not when the record is appended; a late record reads the
plan at the reap. A queued `phase-spawn` job keeps only that id; a queued
`plan-approval` job keeps the plan's copies for the ledger's `blobs/`, at
most 64 MiB over all queued jobs, past which a job reads the plan when it is
appended.

**`plan-approval`.** When `gate-check.sh` exits 0 at the entry or reapprove
gate, fleetd works out whose approval the ticket needs with its own rule,
`facts.approval_need`, from the control facts (mode, class, open question
count). `fleetd/tests/fixtures/approval-need.tsv` is the one case table it
and the bash rule `_gate_approval_need` are both held to. When the answer is
`policy`, fleetd appends a `plan-approval` policy record (rule `entry-gate`
or `reapprove-gate`) bound to the plan's `plan-v1` id read at the gate, computed without a
display (`content_id.compute(..., display=False)`): a plan larger than the
256 KiB display limit still gets a record. At each later spawn, when the
plan's id differs from the latest policy record and the rule still gives
`policy`, fleetd appends a fresh record with rule `plan-changed`. No hold
in either case.

- A plan fleetd cannot read (a link, a single file over 1 MiB, more than
  512 files, no plan) gets a `plan-unreadable` note. Nothing waits.
- When the gate passed on a policy approval in the manifest and fleetd's
  rule says a person is needed, fleetd appends a `rule-mismatch` note (one
  per gate run) and sends one notice per ticket, gate and plan, posted
  once a cycle from the main loop, outside the supervisor lock, never from the recorder's thread. In slice 2 that is
  all: no hold.
- The same plan approved again at the same generation writes nothing new;
  a new epoch has a higher generation and gets its own record.
- A person's approval is not recorded by fleetd in slice 2 (slice 3,
  `approve.sh`).

## Epochs and baselines

The rules only tighten within an epoch. A new epoch starts only when fleetd
recorded a `ticket-terminal` note with outcome `done` for the ticket and
later dispatches it at a higher generation. A `stopped` terminal (a
failure, a gate-stop) is recorded and ends no epoch, and a `/ticket-cancel`
starts none either: the facts of such a ticket stay as strict as they
were.

fleetd takes a **baseline** (source `baseline`, still only stricter) at
start for each ticket with a live worker or a hold, when it has no facts for
it, or when the ticket's generation moved by more than one spawn since the
last `phase-spawn` record (fleetd did not watch it in between). A ticket
fleetd watched the whole time gets no baseline.

Since 0.115.5 (F13) a ticket's generation moves by one at every phase
spawn under phase dispatch: `_resolve_generation` reads the per-phase run
records (`{tid}-<phase>-run.json`) as well as `{tid}-run.json`, and the
last-generation record keeps the highest generation. Before, every spawn
of a ticket had the same generation, so the gap never showed and a flag
on, off, on took no baseline. An inspector or prescan worker records no
`phase-spawn` and runs at the ticket's current generation, so it opens no
gap.

## Nothing waits on the ledger

A spawn, reap, gate or terminal never waits for the ledger, and a ledger
fault never stops one (design D4). A managed deployment is the exception:
see [Enforcement](#enforcement).

- **Busy** (another process holds the lock): the records wait in memory and
  in the pending file `<control root>/ledger-pending.jsonl`; the next drain
  appends them in order.
- **Faulted** (the ledger fails its check, a torn tail, a head behind the
  file): one notice, `GET /health` `control_facts.ledger.state: fault`, the
  facts keep working from memory, up to 10,000 waiting records and then a
  `gap` count. A fleetd that starts with a faulted ledger writes each facts
  file with `CONTROL_FACTS_STATE=unavailable`. A person runs
  `python3 -m fleetd.ledger verify --root <control root>/control-ledger`,
  repairs the ledger or moves it aside, and restarts fleetd. On the next
  good open fleetd appends what waited and one `gap` note for what it
  dropped.

**The pending file holds intents, not records.** After a restart fleetd
takes back only `phase-spawn` lines, and only when its store holds a worker
of that ticket and generation and the store's position matches. Every other
line (a fact, a policy approval, a decision, a line that does not parse) is
dropped and counted (`dropped_intents`); fleetd derives those again from the
files at the next boundary. A taken-back line must also name the store's
newest generation for the ticket, and its record is always written with
`ext.late: true`: nothing but the ticket, position and generation of the
line is used. While the ledger has not opened, at most 10,000 observations
wait in memory; more are dropped and counted the same way.

## Enforcement

Managed deployments only: a trusted deployment file with `managed: true`
(openspec change `control-enforcement`, slices E2a to E4, fleet-controller 0.134.0 to 0.139.0,
pipeline 0.223.0).
Everywhere else nothing in this section happens.

**Everything in place.** The self-check item `enforcement` asks the running
process, at start and then with every self-check (`fleetd/enforce_check.py`):
each part gets a question with a known answer. While one is missing, or cannot
be asked, nothing starts and the code names it, for example
`ENFORCEMENT_INCOMPLETE_ROUTES`. `ENFORCEMENT_INCOMPLETE` alone: the check
itself failed.

| Part | What is asked |
|---|---|
| `RULE` | `enforce.judge`, `ready` and `merge_code` give the right answers to a list of cases |
| `GUARD` | both guards refuse a ticket that nobody started, and the functions that start a worker call them |
| `JUDGE` | the judge waits for a ticket it knows nothing of, and each way to a phase's worker asks it |
| `ROUTES` | the running server is on a Unix socket, belongs to this fleetd, and each route of the decision interface is there and refuses a call without the token |
| `SPAWNER` | workers start through the spawner, and it answers |

Limit of `GUARD` and `JUDGE`: "call them" and "asks it" are a read of the
function's code for the name. A function that names the guard or the judge
and does not call it before the start passes.

It is a check against a build or a start with a part missing, not against
somebody who changes fleetd's code.

**Ready.** fleetd starts a worker, merges or closes only when all of this is
true: the deployment file is trusted, the self-check passed, the recorder has
read the ledger and it has no fault, and `control-holds.json` can be read. A
deployment file that is there and cannot be trusted counts as "not ready" too.
A ledger that faults before fleetd has read it once does not bring today's
inputs back.

**Who approves.** Before a step that starts a worker, before each worker of a
sequence and before a repeated start, fleetd asks the rule
(`fleetd/enforce.py`, `judge`):

| Answer | fleetd |
|---|---|
| start | goes on to the guard |
| policy | writes the approval of this plan for this run (rule `enforce`) and asks once more. Not written: the step waits with `DECISION_NOT_RECORDED` |
| hold | stores the place, then a hold of the kind `decision` |
| back | stores the earlier step and goes on there. A place past the plan with no record that it was implemented in this run goes back to the gate |
| wait | the step waits in the queue with its code |

The policy approves in mode `auto`, and in mode `semi-auto` when the class is
`simple`. Every other plan needs a person.
A ticket in mode `auto` never holds here for its class, score, outcome or risk.
It waits for an open question, and for a person who said no. A changed plan
gets a fresh policy approval and no wait.

**The request.** The pass over the holds writes one request per hold to the
ledger (type `plan-approval`, options `approve` and `reject`, scheme
`plan-v1`). Its `ext` has `hold`, `epoch`, `reason`, `mode`, `class` and
`other_plan`: the name of a second plan of the ticket, which is not used. And
`same_as_rejected`: the plan is one that a person rejected, because the
reconcile changed nothing or failed, or it was changed back; the notice says
so. Then
a person gets one notice, also over a restart. There is no limit on how long or
how often a person is asked. A new request, with a notice, takes the place of
the open one when

- the plan was changed. Not sooner than five minutes after the last one; until
  then an answer is refused with `CONTENT_CHANGED`;
- it expired;
- it names another hold or run.

| `hold_reason` | Why a person is asked |
|---|---|
| `approval-missing` | nobody approved a plan in this run |
| `approval-stale` | the plan is not the one that was approved |
| `approval-rejected` | the last answer was no |
| `approval-unclear` | the last decision does not say which plan it was about |

**The answer.** A hold ends only on a decision that names it, in its own `ext`
or in the request's. The next place is stored and queued first, then the hold
is cleared. An approval leads to `STEP_4`, a rejection to `STEP_3_5`; after that
step the rule holds the ticket again, because the rejection still stands, and
the person is asked about the changed plan. Whether an approval counts is asked
again before the worker, so a plan changed after the click holds again. Nothing
else releases: not the manifest's approval fields, not a line in the pipeline
log, not what the reconcile agent writes. A rejection stands against every
earlier approval, for any plan, until a later approval, and it does not reset
the class.

While a hold waits, the codes `PLAN_UNREADABLE`, `PLAN_NOT_SHOWABLE`,
`DECISION_NOT_RECORDED` and `FACTS_PENDING` (below) say why nobody was asked yet.
An answer is looked for in every cycle. On a slow ledger the pass over the
queue and the pass over these holds take turns, and a hold that was not reached
gets `FACTS_PENDING`. A ticket that the manifest calls
cancelled is not asked about, is told once and keeps its hold.

**How a person answers (0.139.0).** On the dashboard, through the routes of
`docs/decision-interface.md`. That page is the contract: what is shown, what
is bound and what each refusal says. A decision counts in a managed deployment
only when it came in there (channel `dashboard`). fleetd begins to act on it
within about a second. A "no" can also be given without a request
(Withdraw): it ends an approval, and it ends the hold that waits for a
decision on the plan.

**Earlier wordings of a risk (0.139.0).** The request for a plan has every
version of the regression risk in the ticket's manifest that is not the one in
the plan (`ext.risks`, with the text as a stored copy), and says when the
ticket has a risk section outside the approved plan (`ext.risk_aside`). A new
version makes a new request. Before the implement step fleetd writes the
hashes the approval showed in the exchange folder (`<tid>.plan/approved-risks`),
and `regression-risk.sh check` passes an earlier version only when it is in
there. An approval by the policy passes them all, as in `auto` today: they are
recorded and shown to nobody. The list is one a worker can write: a version
that it never recorded, or took out, is not seen. At most 50 versions and 256
KiB; more is `PLAN_NOT_SHOWABLE`.

**A changed Branch Directive (0.139.0)** is decided there too. The answer is
bound to the exact change (its episode, the old and the new values). `confirm`
lets the tickets go on; after `reject` they stay held until the old values are
back in the tracker, and the request is asked again, so `confirm` stays
possible.

**A stopped initiative (0.139.0)** goes on with `POST /resume`: it removes the
stop file of exactly that epic, under the epic's dispatch lock, and starts
nothing. Then one note (topic `epic-resumed`: the epic, `by: dashboard`, the
tickets the stop held) goes to the ledger. A note that cannot be written is
logged and does not undo the resume.

**Open questions (0.137.0).** From `STEP_3_5` on an open question holds the
ticket in every mode, before each worker, at `STEP_6` and before fleetd's
merge. The hold is of the kind `decision` too, with the `hold_reason`
`question-open`. Questions come first, then the plan.

- **What is a question.** An open `[needs-human]` bullet, and each question of
  a worker's hold block (`META|human-hold`); a block that names none asks its
  reason. They become keys of the fact `questions`. A key is the hash of the
  exact text: an edited bullet is another question and the first one stays
  open. A bullet with no text gets a name of its own. While the plan is
  written (`STEP_1` to `STEP_2_2`) only a hold block holds.
- **The same block question again.** A worker that stops with a question that
  was answered is asked about again, under a key of its own (`ext.again_of`,
  `ext.answered_before`), and the notice names the answer from before. The
  same block read twice is one question. A bullet stays in the file after its
  answer, so it is never asked again.
- **The request.** Type `open-question-answer`, scheme `question-v1` over
  control's own copy of the text and the section, one at a time: the first
  bullet of the file, then the others. `ext` has `hold`, `epoch`, `reason`,
  `key`, `text` (secrets taken out, cut and cleaned), `block` (the name of the
  hold block, or ''), and `options_by: worker` when the options before the
  last one are the worker's (never `approve` or `reject`). The last option is always
  `answered`; the person's text is in the decision's `ext.text`. A request
  expires after 72 hours and gets a successor with a notice, with no limit.
- **The answer.** An `enforced`, not revoked decision on a request of this
  run releases the key that the request names (`decisions.answers`). Nothing
  else does: not a deleted or ticked bullet, an approval of the plan, or a
  tracker comment. It is looked for in every cycle and by the run, so one
  given while fleetd was down, or before the store was lost, counts.
- **Where it leads.** When no question is open: to the step that asked, if
  the question was asked after `STEP_4` ran and the plan is the one the
  request names; else to `STEP_3_5`. A step that writes the plan runs again.
- **A hold block counts**, from the ledger, since the last start by a person.
  One more than `FLEET_HOLD_MAX_ATTEMPTS` ends the run with
  `HUMAN_HOLD_EXHAUSTED`; the notice has the question. A new start in the same
  run asks it. A new run asks it only when the worker does. When
  all its questions are answered fleetd clears `needs-info` and writes
  `META|human-hold-released`, at the release or at the next intake. The intake
  runs before the queue pass.
- **Merged.** When control itself saw every pull request of the run merged
  (the merge poll, or fleetd's own read right at the merge, recorded as
  `observed: merged by <who> <owner>/<repo>#<n>`), a later question or notes
  that cannot be read no longer hold. The rest of `STEP_5` is left out with
  one log line, the run ends as `done`, and a person is told once what is
  open. A worker's line, or fleetd's merge call alone, is no such proof. The
  merge-poll sweep also reads the verified pull requests of a ticket that
  waits for an answer or for readable notes at `STEP_4_6` or later. So a
  person can merge instead of answering. They share the limit of given-up
  pairs (`MERGE_POLL_GIVEN_UP_PER_SWEEP`, default 2 in a sweep). When managed
  fleetd chooses which ones are read, the one not read for the longest time
  first. One whose read failed (it is gone, or GitHub gave no answer) waits 10
  minutes, then twice as long each time, at most an hour.
- **Not merged.** The run ends only when fleetd knows that no question is
  open. Notes that cannot be read, or a ledger that is busy, make it wait with
  a code (`NOTES_UNREADABLE`, `FACTS_PENDING`). The same is asked after the
  retro worker.
- **Every stop is told.** The notice of a stop names the run and the
  generation, since a notice goes out once per code and text. A stop with no
  code of its own is told as `RUN_STOPPED`. The text is on disk before the run
  ends, so a kill does not lose it. It stays in the list `over` of
  `fleetd-spawn-hold.json`, like a question left open, until the notifier ran,
  did not fail and Slack took the message. No later code and no new start
  removes it (at most 100; past that the oldest goes, with a log line). After
  a timeout a person can be told twice.

**The last step.** `STEP_6` is asked about only for open questions (above) and
when a retro worker would start. When that worker may not start, or its start is refused for good, the
run ends as `done` without it, with one log line (`META|retro|skip`). Only what
goes away by itself is waited for: a spawner with no room or no answer, or a
fleetd that is not ready.

**The detectors** (`lib/fleet-detect.sh`) ask fleetd's store, read only, which
tickets are held, because a decision hold writes no line in the log. A store
that gives no answer holds nothing.

**The other holds.** The gate intake, which made a hold from an event of the
outbox, does not run: a worker can write that event. A `gate` or `human` hold
that is released puts its ticket back in the queue first.

**The guard.** Every worker start goes through one check directly before the
fork: is there a start record of the ticket's run, and does the rule
(`fleetd/enforce.py`) allow the step? Then the `phase-spawn` record is written
to the ledger. Only after that does the worker start. An inspector or a
prescan passes a smaller check and gets no record.

**Who starts a run.** Only a person. Each pass over the queue asks for an
entry, after the waiting list and before the held check:

| The ticket in this ledger | The entry | Then |
|---|---|---|
| its run has begun and is not over | a person's new click | a new start record in the same run; the place stays and the loop limits begin again |
| the same | any other | the run goes on |
| never started, or its run is over | a person's new click | run number plus one, at the entry gate (`STEP_3`) at the latest |
| its run is over | `merge-waits`, `reap-resume` | it finishes that run |
| its run is over | any other | dropped, with a line in fleetd's output |
| never started | any other | dropped, and the ticket is in `dropped` |
| any | a person's, not new and not the one of the last start | dropped, and the ticket is in `dropped` |

A person's entry says `by: person`. It is "new" when its `timestamp`
(`YYYY-MM-DDTHH:MM:SSZ`) is later than the entry of the last start record, and
not older than the ledger or than the end of the last run. The pipeline log is
not asked: a worker can write it, so no line in it ends a run, removes an entry
or keeps a click from being a start (`override_terminal` means nothing here).
One reader is left, the reconcile: it does not queue a ticket whose log says it
is finished. Such a ticket is told (`RUN_LEFT_ALONE`, below). The start record (a `ticket-start` note) is written before the preamble, so three
failed preambles are one start. A run begins nowhere else: a worker, a restart
and a reconcile cannot begin one.

**Dropped.** `GET /health` has `dropped`: `[{tid, code, since}]`, at most 200,
kept in `fleetd-spawn-hold.json`. A person gets one notice per ticket and code,
and one for each click of a person that is dropped. Only the very click that
the last start used is removed without a word. The row goes at the next start
record.

| Code | Why |
|---|---|
| `NO_START_RECORD` | the ledger was set aside while the store or the queue was kept: `<ticket> was started under another ledger. Start it again.` A merge that still waited is given up |
| `START_NOT_ACCEPTED` | a person's entry whose time is not new or cannot be read: click again, or check the clock of the dashboard's host |
| `TICKET_CANCELLED` | the manifest says `Canceled`. A worker can write the manifest, so it is told. The manifest is read again directly before an entry is dropped |
| `RUN_LEFT_ALONE` | after a reconcile: the ledger does not say that the run is over, and the ticket has no worker, queue entry, hold or stop. The log says it is finished, automatic restarts are off, or the run was stopped. Also when it truly ended and fleetd was killed before the ledger had it: start it again, and fleetd finishes it. The row also goes when the ticket runs, ends, is held or is cancelled |

The mark is on the disk before the entry is removed. When it cannot be written
the entry stays, so a restart or a full disk loses no ticket. A hold row of a
ticket with no start record is cleared in the same way, before fleetd asks
anybody about it, and no new one is made.

**Waiting for other tickets.** An entry with `wait_for_blockers: true` (a click
on an initiative) gets its start record only when every ticket of `blocked_by`
in its manifest is done. Done is fleetd's own record: the run ended with
`done`, and its verified pull requests were seen merged in that run. One that
was closed does not count when another one was merged. The merge poll looks at
each of them, not only at the one the worker named last. A blocker that is in
the queue or in `dropped` has not started, so it is not done. Any other one
with no start in this ledger is asked about with
`ticket_pipeline_merge_state`, at most once a minute. Without the mark nothing
is checked: a person may start a blocked ticket. `GET /health` `blocked` is
`[{tid, blockers: [{tid, code}]}]`:

| Code | Meaning |
|---|---|
| `NOT_DONE` | its run goes on |
| `NOT_MERGED` | its run is over, the merge was not seen |
| `CANCELLED` | it will never be done: start the waiting ticket itself, cancel it, or plan again |
| `PR_CLOSED`, `PR_OTHER_BASE` | its pull request was closed, or went to another branch |
| `EPIC_STOPPED` | the ticket's epic (`tid`) is stopped; it starts when the stop is lifted |
| `WAIT_CIRCLE` | the tickets wait for each other, or one for itself |
| `NOT_KNOWN` | the script gave no answer |
| `BLOCKERS_UNREADABLE` | the waiting ticket's own list cannot be read |
| `NOT_LOOKED_AT` | this pass had no time left; the next one looks |

`CANCELLED`, `PR_CLOSED`, `PR_OTHER_BASE`, `BLOCKERS_UNREADABLE`,
`EPIC_STOPPED` and `WAIT_CIRCLE` end only when a person does something. They get
one notice per ticket and code (one per circle), also over a restart, that says
what to do.

A worker can make a ticket start early: `blocked_by` is in a file it can write,
and so is the log the script reads of a blocker that this ledger does not know.
A blocker whose worker never names its pull request counts as one that has
none. The ticket still needs a person's click, and every other rule holds. The
other way round, a ticket of another ledger that is in `dropped` is not done
even when it was merged: start the waiting ticket itself.

**Not only when managed** (dispatch-faults-everywhere, fleet 0.139.16 and
0.139.17). A fleetd that is not managed also holds an entry with
`wait_for_blockers: true` until its blockers are done. There is no ledger
then, so every blocker is asked about with `ticket_pipeline_merge_state`, at
most once a minute; a blocker that is itself queued is not done, with no
call. A pass spends at most 5 seconds on this (10 when managed), under the
supervisor's lock. The codes and notices above are the same, except
`EPIC_STOPPED`: a stop purges the epic's entries instead. Not managed,
`blocked` rows also have `since`, the entry's own `timestamp`, and a ticket
that waits more than 24 × `FLEET_ABANDON_WARN_HOURS` gets one `LONG_WAIT`
notice. A cancelled waiting ticket is dropped with one `TICKET_CANCELLED`
notice. `fleet_dispatch_initiative` writes waiting entries itself when the
running fleetd says it can hold them (`docs/fleet-controller.md`, "Waiting
children"). The way past a wait is
`bash fleet-controller/bin/fleet-start.sh <TID>` from a person's terminal; a
managed deployment refuses it and names the dashboard. Not managed, "done"
rests on the blocker's log and the merge observations, both files a worker
can write, as the dispatch script's own check always did.

**Initiatives** are started in the dashboard, which queues the tickets it has
shown. `POST /dispatch` answers 409 `USE_DASHBOARD`, and
`fleet_dispatch_initiative` returns 4; neither writes anything. Both could also
lift the stop of an epic (`--resume`). Until the dashboard can, a person
removes `stop-<epic>.json` from the state directory.

**`python3 -m fleetd.clear_holds <state-dir> [--dry-run]`** clears every hold
row of a stopped fleetd and prints the ticket ids. Use it on the way into a
managed deployment and on the way back to a version that does not know a kind
of hold. Nothing but the hold columns changes; in a managed deployment
(0.139.3) each cleared ticket that the ledger has no start record of and
that no person's queue entry starts also gets
fleetd's own `NO_START_RECORD` mark in the spawn-hold file first, so once
fleetd runs it is in `dropped` and its person is told to start it again, as
after fleetd's hold pass (exit 1, nothing cleared, when that mark cannot be
written). Exit 3: a fleetd runs, or that
is not known. Exit 4: there is no store in that directory. Run it as the owner
of the state directory, and do not start fleetd meanwhile: it would find its
lock taken and stop. The command looks at the pidfile's places, at fleetd's
switch file and at the lock of the store (`fleet-state.db.lock` beside the
store), which a running fleetd holds whatever its pidfile is, and it holds
that lock itself while it writes. A fleetd from before that lock, started
with a pidfile at another place and with no switch file, is not found.

**The ledger is kept and the state directory is lost.** A worker's generation
goes on from the highest one in the ledger. Each ticket waits for a person's
click, unless the ledger has its run as not over; then the ticket is started
again by any entry, at `STEP_3` at the latest.

**A step that waits** keeps its place in the queue and is in the list of held
starts (`GET /health`, the dashboard, the monitor). A person gets one notice
per ticket and code. The hold clears by itself. Codes marked "brief" are tried
every cycle and told after 30 minutes; the others are tried after 1, 5, then
every 15 minutes.

| Code | What fleetd waits for |
|---|---|
| `NOT_READY` (brief) | fleetd is not ready (above) |
| `FACTS_PENDING` (brief) | the recorder is busy, or the ledger is locked |
| `HOLD_STATE_UNKNOWN` (brief) | fleetd's store does not say whether the ticket is held |
| `STEP_NOT_STORED` (brief) | fleetd could not write down where the ticket goes on, or could not finish the step before, and keeps it in memory (below) |
| `JUDGE_AGAIN` (brief) | the rule gave another answer than "start" at the guard. |
| `NO_START_RECORD` | no person started this run |
| `SPAWN_NOT_RECORDED` | the start or spawn record could not be written: a locked ledger or a full disk |
| `DECISION_NOT_RECORDED` | the same for a policy approval or a request |
| `NOTES_UNREADABLE`, `PLAN_UNREADABLE` | the file cannot be read. With a detail `changes.<a>.<b>` the ticket has several openspec changes and no `simple-fix.md` |
| `PLAN_NOT_SHOWABLE` | the plan is too large to show to the person who must decide |
| `JUDGE_INPUT` | a fact has a value the rule does not know |
| `FILES_NOT_PLACED` | a file for the worker could not be placed (no writer yet) |

On a full disk the queue cannot be written either. The step then waits in
memory and is queued when there is room. The same for a finished step whose
post-dispatch record (its merge, its trigger) cannot be written: the rest of
its reap waits. fleetd tries again every cycle, the queue pass leaves the
ticket alone, and after 30 minutes the list of held starts shows
`STEP_NOT_STORED`. fleetd does not restart itself for a new version in that
time. A restart by a person loses what is in memory; the start-up reconcile
then queues the ticket at its stored position, which can be the finished step.
A kept reap waits for a control hold and an unreadable log like any other. When
it fails for another reason, no part of it runs twice: the ticket goes on from
the queue, or, when it was to stop, stays in the list until a person restarts,
stops or cancels it.

**A worker with no record.** When a phase worker ends and the ledger has no
record of its start from before the fork, its result is not used and the
ticket stops with `SPAWN_RECORD_MISSING`. A person starts it again and that
step runs again. A managed fleetd writes no late record, neither at the reap
nor from the pending file.

**The merge.** fleetd asks, before anything else and once more directly before
the merge call:

| Code | Meaning | Then |
|---|---|---|
| `NOT_READY` | fleetd is not ready, or the recorder is busy | the merge waits |
| `QUESTION_OPEN` | a question of the ticket is open, or `notes.md` cannot be read | the merge waits; an open question holds the ticket at its next step (above), and the review runs again after the answer |
| `PERSON_MERGES` | the ticket is not in mode `auto` | a person merges |

The two waits have no age limit: the merge is made when the cause is gone,
also after a restart, and a person gets one notice a day that says what to
do. A `QUESTION_OPEN` wait also ends when the merge poll observed the merge of
its pull request in this run: a person merged it instead of answering. The
stage `Done` alone does not end it, because the review sets it before the
merge. `PR_UNVERIFIED` and
`DIRECTIVE_CHANGED` keep their own age. With no such answer the shared merge
rule decides as before.

**`control-holds.json` that cannot be read** is kept as it is and stops
everything (`ledger`: `CONTROL_HOLDS_UNREADABLE`). Look at the file, repair it
or move it aside, and restart fleetd.

## The facts file

`<control root>/ticket-facts/<tid>.facts`, one `NAME=value` line each, in
this order: `CONTROL_FACTS_V` (`1`), `CONTROL_FACTS_STATE` (`ok`,
`unavailable`), `CONTROL_FACTS_REV`, `CONTROL_FACTS_GEN`, `CONTROL_MODE`,
`CONTROL_CLASS`, `CONTROL_OPEN_UNRELEASED`, `CONTROL_POSITION`,
`CONTROL_WORKER_RUNNING`, `CONTROL_APPROVAL` (`policy`, `human`,
`human-observed` or `none`), `CONTROL_APPROVAL_CONTENT_ID`, `CONTROL_OUTCOMES` (comma-separated labels), `CONTROL_PRS` (comma-separated `owner/repo:number`; verified pairs only since slice 4a),
`CONTROL_DIRECTIVE_STATE` (`none`, `unverified`, `verified`),
`CONTROL_MERGE_POLICY`, `CONTROL_UAT_POLICY`,
`CONTROL_INTEGRATION_BRANCH` (the epic's directive as fleetd holds it;
since slice 6b `branch-resolve.sh` reads them, only when `verified`),
`CONTROL_DIRECTIVE_CONFIRMED` (`1` when a person's confirm made the epic's
effective record and it counts for this ticket, else `0`; slice 6b) and
`CONTROL_DIRECTIVE_EPIC` (the epic the values are of, written only with
`verified`; slice 6b), `CONTROL_REVIEWED` ("The reviewed commit" below) and
`CONTROL_TICKET_ENV` (the environment of the `branch` record; empty for none
or not known; 0.146.14).

fleetd writes it before the first preamble, after each change, and for every
active ticket at start, and removes it at the terminal it records and when
a dispatch spawns nothing (unless a later dispatch wrote or found the file
again meanwhile). `CONTROL_OUTCOMES` and `CONTROL_PRS` hold at most
512 characters; whole entries are left out at the end, never cut. A file
found missing while the ticket is active is written again, with a
`facts-file-missing` note. Workers and helpers get the directory in
`FLEET_CONTROL_FACTS_DIR`, which fleetd sets only with the setting on.
Scripts read it with `lib/control-facts.sh` (next section). Until the
ledger has been read once after a start, a new file says
`CONTROL_FACTS_STATE=unavailable`, so every reader uses today's inputs.

## Health and the dashboard

With the setting on, `GET /health` has `control_facts.ledger`: `state`
(`opening`, `ok`, `fault`), `fault`, `pending`, `appended`, `gap`,
`dropped_intents`, `skipped_notes`, `tickets`, `rule_mismatch`, and since
slice 4a `pr_reads`, `pr_unverified`, `pr_unknown`, `pr_branch_changed`,
`pr_integration`, `pr_not_open`, `pr_budget_spent`, `pr_backoff_over`,
`pr_reads_deferred`, `pr_seen_over` and `branch_changed_over` (below), and
since slice 6a `directive_fetches`, `directive_failed`, `directive_malformed`,
`directive_no_parent`, `directive_changed`, `directive_parent_changed`,
`directive_epics`, `directive_epics_over` and `directive_fetches_dropped`,
and since slice 6b the directive counters and the block
`control_facts.directive` of "The directive hold and the confirm (slice
6b)". fleetd also
writes `<control root>/control-facts-status.json` (state-file kind
`facts-status`), which the dashboard and report read only while its pid is
the pid in fleetd's pidfile, and show as one "Control facts" line of numbers
and fixed words.

## fleetd's own deciding lines (slice 7)

fleetd writes some pipeline-log lines itself and later reads them back to
decide. A worker can write the same lines into the same log. With the
setting on, fleetd also records each of these lines as a `note` record with
topic `fleetd-line`, and its own readers decide from the notes. **Every line
is still written to the log.** Removing lines, and moving the bash readers
and the detectors, is Phase 10.

The seam is `fleetd/control_lines.py`. It holds no ledger code. With the
setting off nothing is installed in it, so no note is made and every reader
reads the log as before.

What is recorded (`ext.kind`):

| Kind | Lines | Written by |
|---|---|---|
| `step-result` | `PR-REVIEW\|pr-review\|done\|fail…` (STEP_4_6), `EXEC\|exec\|done…` (plan review) | `phase_terminal_write`, called by fleetd |
| `gate-stop` | `META\|gate-stop\|fail\|<code>` that fleetd writes: the hold reconcile stop (with `hold_id`), `HUMAN_HOLD_EXHAUSTED`, `LINEAR_FETCH_FAILED`, the stop `finalize_terminal` writes | supervisor, `gate_hold.py`, `orchestration.py` |
| `merge-attempt` | `META\|pr-auto-merge\|…`, `META\|auto-merge\|info\|observed…` | `run_auto_merge` |

Each note's `ext` holds `ticket`, `kind`, `line` (the line without its
timestamp, at most 2,048 characters) and `at` (fleetd's time), and
`hold_id` for a hold's stop. A note whose `ext` does not have this shape is
skipped and counted, never trusted. The design (D11) called the gate-stop
note a `terminal` note; it is named `gate-stop` here so that it is not
confused with the `ticket-terminal` note of slice 2.

A note is made only when fleetd's write succeeded. For a phase terminal the
note holds the line fleetd asked `phase_terminal_write` to write, and a line
the bash helper skipped counts as written: the helper skips a line when the
log's last line already has the same phase, step and status, and returns
success. The log then holds the worker's line, and the note holds fleetd's.
The reader only lets a note make fleetd stricter (a recorded OK never wins
over a newer non-OK terminal in the log), so this case cannot loosen a
decision.

The recorder keeps each line in memory at once, so the next read in the same
cycle sees it. It appends the note on its own thread. After a restart it
reads the notes back from the ledger. A note that waited in memory when
fleetd stopped is lost (see the limits below).

**Each start.** Each time fleetd reads the ledger after it starts, it
writes one `fleetd-lines-start` note with the time. fleetd may have run
with the setting off before this start and written lines with no note, so a
hold created before this start is read from the log.

Readers that decide from the notes when the setting is on and the ledger was
read once. Until the ledger was read once, each reads the log as before:

| Reader | Decision | With the notes |
|---|---|---|
| `orchestration._review_terminal` | the merge check (`PR_REVIEW_NOT_OK` unless `done\|OK`) | the last `pr-review` terminal fleetd recorded. With none, the pull request waits for a person. A recorded `done\|OK` counts only when the log's last review terminal is `done\|OK` too, so a newer review the notes do not hold (the manual router, fleetd with the setting off) still stops the merge, and a forged OK line in the log is never enough. |
| `phase_dispatch.resolve_loop_counters` (`ITERATION`, `PR_FEEDBACK_CYCLE`), from the seven supervisor call sites | the review and reconcile loop caps | the larger of the log's count and the notes' count. A deleted log line cannot reopen a loop. A forged extra line can still raise a count. That is stricter, never looser. |
| `gate_hold._gate_stop_recorded_for_hold` | one stop per hold (#529) | for a hold whose `held_at` is at or after this start of fleetd, only a stop note for that `hold_id`, at or after `held_at`. An older hold, or one with no `held_at`, is read from the log as before. |

Readers that stay as they are, and why:

- `classify_phase`'s gate-stop rung, `needs_retro`, `_verify_attempt_count`:
  workers write gate-stop lines that are correct (for example
  `ADVERSARIAL_BLOCKED`). A rule that reads only fleetd's notes would miss
  them.
- The `EXEC|exec|done` check before fleetd writes that line: it only stops
  a second write. The note is recorded.
- `sequence_closed`: a lost note would run the maintenance steps again.
- `_gate_passed_since_hold`: slice 3 moves it to the gate records (D7).
- `_log_reached_terminal`: it reads the `META|outcome` line that finalize
  writes, which is not one of these lines.
- `_find_unreleased_human_hold`: D11 lists `human-hold-released` as
  unchanged, so the line is not recorded. A switch would also reopen every
  hold released before the setting was turned on.
- Every bash reader (detect-resume, finalize, the router steps, the
  detectors): workers run them, or workers and fleetd both run them. They
  move in Phase 10 or Phase 7.

**It is not a security boundary.** fleetd and its workers are one Linux
user, so a worker can write the ledger too. The notes mean that a line a
worker forges in the log changes none of the three decisions above. They do
not stop a worker that writes the ledger.

## Readers (slice 3)

`ticket-auto-pipeline/lib/control-facts.sh` is the one bash reader.
`control_facts_load <tid>` reads `$FLEET_CONTROL_FACTS_DIR/<tid>.facts` with
`kv_read` (no `eval`, no `source`, only the listed names are set; it is on
`scripts/no-eval-source-control.txt`). It returns 0 only for a regular,
readable file (no link) with `CONTROL_FACTS_V=1` and
`CONTROL_FACTS_STATE=ok`; values outside their fixed words read as no value.

- **Setting unset** (the flag off, a person at a terminal): the reader is not
  even sourced and nothing is read. Every script behaves as before.
- **Missing or unusable file** (setting set): today's behaviour plus one
  stderr line per ticket and process (design D5).
- **No `lib/control-facts.sh`** (setting set, a home copy synced before
  0.206.0): `autonomy.sh` and `gate-check.sh` use today's inputs and print
  one stderr line.
- **File read:** the result is the stricter of today's input and the fact.

| Reader | Today's input | With a fact |
|---|---|---|
| `autonomy.sh effective` | the strictest `META\|autonomy` line | the stricter of that and `CONTROL_MODE` (the ticket from the log's name only) |
| `gate-check.sh` `_get_complexity` | notes.md class | `complex` when `CONTROL_CLASS=complex`; an empty class keeps the `COMPLEXITY_MISSING` stop |
| `gate-check.sh --mode implement` (T52) | a policy approval at Ready passes when the rule allows policy | refused (`REASON=CONTROL_APPROVAL_MISSING`) unless `CONTROL_APPROVAL` is `policy`, `human` or `human-observed`; a person's approval keeps today's rule (the plan binding) |
| `detect-resume.sh` | a gate-done line or a later phase's line routes past the gate | routes past the gate only when `CONTROL_POSITION` is past it; else `STEP_3` (the gate runs again) |

fleetd's own side, with the setting on:

- **The gate answers at once.** `Recorder.gate` takes fleetd's rule over its
  facts synchronously, before the next spawn, and rewrites the facts file:
  `policy` (`CONTROL_APPROVAL=policy` is in the file before STEP_4 starts),
  `human` (a person's manifest approval: `human-observed`), `mismatch`,
  `hold`, or nothing (the gate did not pass, or the ledger is faulted:
  today's inputs, design D4).
- **`mismatch` holds.** A gate that passed where fleetd's rule needs a
  person and the manifest shows no person's approval (a policy approval,
  no approval, or a manifest fleetd cannot read) is treated as held, on the
  dispatch, the reapprove and the hold-release paths (`_facts_hold_probes`).
  The facts then say `CONTROL_APPROVAL=none`. For a policy approval the note
  and the one notice of slice 2 are unchanged; the notice now says the
  ticket waits for a person.
- **Before the first ledger read: run again, silently.** Right after
  fleetd starts, before the recorder has read the ledger, fleetd decides no
  step after a phase reap: the reap waits in memory
  (`_facts_wait_reaps`) and is advanced at the first cycle after the read.
  A gate step that runs anyway in that window (a first dispatch, or a step
  a parked post-dispatch record leads to) gets the answer `hold`: the
  ticket stays at the step with no hold row, no tracker comment, no Slack
  notice and no reconcile spawn, and the gate runs again on a later cycle
  (a queued ticket through the queue pass, any other through
  `_facts_wait_replay_locked`). Nothing waits under the supervisor lock.
  In a hold-release probe `hold` keeps the existing hold, silently. A
  faulted ledger is not "not read": today's inputs, as D4 says (a fault
  must not stop the fleet). A ledger that stays busy (its lock held by
  another process, such as a long `python3 -m fleetd.ledger verify`) for
  `OPEN_BUSY_FAULT_SECS` (60 s) before the first read counts as faulted
  (`LEDGER_BUSY`: one log line, one notice), so the window always ends; a
  later drain still reads the ledger once the lock is free. What fleetd
  noted in memory in that window was counted from run 0, because it did
  not know the ledger's runs. At the first read it is counted again
  (`_rejudge_locked`): each waiting note gets the ledger's run number of
  its ticket added, and a dispatch in the window with a generation above
  the `done` that ended the ledger's latest run begins a new run, as it
  does with a ledger that was read (not managed; managed, only a start
  record begins a run, and none is written before the read). So a new run
  is not laid over a finished one, and the notes are appended with the
  run they belong to. One thing is not judged again: the `branch` record
  of a run that began in the window is the log's first
  `META|branch-context` line (the first run's rule), not the preamble's
  output; a later line that differs is a `branch-changed` note as always,
  and a pull request of another branch is then not verified. Before a
  waiting reap or gate retry goes on it is checked as the queue pass and a
  parked record check: a live worker, a queue entry, a stop pin, a
  `Canceled` manifest or a terminal log drops it. While a reap waits a
  version-drain exit is put off (`_version_exit_blocker`). `GET /health`
  lists both (`control_facts.waiting_reaps`, `control_facts.gate_retries`).
  They are kept in memory: a fleetd killed in the window leaves the ticket
  to the start-up reconcile, as a stop between a reap and the next spawn
  does.
- **The approval in the facts follows the manifest.** At each boundary
  (dispatch, reap, start) an approval the manifest no longer holds
  (implement-complete, re-claim and reject clear it; an unreadable manifest
  counts as cleared) makes the facts say `CONTROL_APPROVAL=none`. A
  `plan-changed` policy record moves a policy approval's
  `CONTROL_APPROVAL_CONTENT_ID` to that record's plan, so it names the plan
  as it is now. fleetd sees a clear only at its next boundary: between a
  person's `/ticket-reject` and that boundary the facts may still name the
  old approval, which the implement gate never reads without the manifest
  approval itself.
- **A clear survives a restart.** Each clear (a `mismatch`, or a manifest
  approval fleetd saw cleared) writes one `approval-cleared` note (`ext`:
  `ticket`, `reason` `mismatch` or `manifest-cleared`, `epoch`,
  `generation`; none while the approval already is `none`). The index
  replays it in ledger order with the policy records and the
  `approval-baseline` notes, so a restart never brings back an approval
  fleetd saw cleared. After a clear, only an `entry-gate` or
  `reapprove-gate` policy record that comes later sets the approval again
  (not a `plan-changed` record, not a re-derived `late` one, and never an
  `approval-baseline` note of the same epoch). Limit: when a gate passes on
  policy after a clear and its policy record is a duplicate of one written
  before the clear (same plan, same generation), no new record is written,
  and after a restart the approval reads `none` until the next gate:
  stricter, never looser.
- **Baseline approval (D3a).** At a baseline (fleetd's first record of a
  ticket, or a start after a period it did not watch), when the manifest
  holds an approval at Ready (or Review, UAT) that today's check accepts,
  fleetd writes one `approval-baseline` note (`ext`: `ticket`, `provenance`,
  `plan_id`, `generation`, `epoch`) and the facts carry it:
  `CONTROL_APPROVAL=policy` for a policy approval where fleetd's rule gives
  `policy`, `human-observed` for a person's, with the plan's `plan-v1` id.
  So a ticket already past the gate when the flag is turned on is not
  refused at implement. The note counts as today's manifest check, no more;
  the implement gate still checks a person's plan binding itself. A
  restart reads the note back.
- **A person's approval.** The background thread looks in the ledger for the
  person's terminal decision for this plan (`find_decision`, `plan-v1`).
  Found: `CONTROL_APPROVAL=human`. Not found: one `approval-observed` note,
  and `human-observed` stays (it counts as today's manifest check).
- **Adoption.** An adopted worker's position past the gate is lowered to the
  earlier, in step-table order (`facts.STEP_ORDER`), of itself and the step
  of the ticket's last `phase-spawn` record of the current epoch (a spawn at
  or below the generation of the epoch's `done` does not count); `STEP_3`
  when there is no such record or the result is at or before the gate. It
  is never moved forward. The result is recorded in the store with source
  `adopted` (D7).
- **Reconcile.** For a STEP_3_5 worker this fleetd spawned, only a clean
  `GATE|reconcile|done` line inside its bracket advances; no line holds. An
  adopted STEP_3_5 worker has no bracket, so it holds.
- **The gate-hold shortcut** (a hold released by its own log lines) is off
  when the supervisor runs with the setting on (`reconcile_hold(...,
  facts_on=True)`): the probe always runs. It is never read from the
  environment.
- **An inherited facts directory name is dropped.** fleetd removes
  `FLEET_CONTROL_FACTS_DIR` from its own environment at start, whatever
  the setting, and sets it again only in `control_facts_start` (setting
  on). So a value from a service unit or a shell reaches no helper of a
  flag-off fleetd.

## Pull requests and the branch fact (slice 4a)

fleet-controller 0.109.0, setting on only. A pull request recorded in the
log is a worker's claim: a person's run, the run-window dedupe of
`record_pr_created` and the finalize backfill (#525) all record the real
pull request outside every fleetd bracket, and a worker can record another
branch's pull request inside one. So fleetd now learns pull requests from
its own read of GitHub, against a branch record it keeps itself.

**The `branch` fact.** One record per epoch: `ticket`, `base` and
`integration`. For the first epoch, and for a baseline (the setting turned
on with a ticket in flight), it is the first `META|branch-context` line of
the log. For a later epoch it is the preamble's `TICKET_BRANCH`,
`BASE_BRANCH` and `INTEGRATION_BRANCH` at that epoch's first dispatch
(else the last line). "The preamble's output" is what `ticket-preamble.sh`
rehydrates: the log's last `META|branch-context` line, read at that
dispatch. The first record stands for the epoch. A later
record that differs (the log's last `branch-context` line, the preamble's
output) is a `branch-changed` note (`ext`: `ticket`, `epoch`, `generation`,
`record`) and changes nothing else. At most 8 such records are kept per
epoch; later ones are counted (`branch_changed_over`) and not matched. The
first `branch-changed` note of a ticket sends one notice, once the note is
appended; later ones send none. At an epoch roll, a new epoch's record
that differs from the earlier epoch's `branch` fact is a `branch-changed`
note with both (`record`, `previous`) and always sends a notice, even when
the ticket had one already; the new record still stands for the new
epoch. A record whose ticket branch is empty, whose base and integration
branch are both empty (nothing to verify against), or with a field that is
not a plain branch word, is no record.

**Seen and verified.** Every candidate fleetd records is *seen*: the pairs
of a `STEP_4_5` or `PR_ITERATE` bracket and of a baseline (slice 2's rule),
and, where fleetd reads pull requests, every `pr-created` pair of the whole
log and the `PR-REVIEW|checkout-pr|done|<N>` number paired with the one
repository the `pr-created` lines name (none when they name several). At
most 64 seen pairs per epoch; more candidates are counted once per distinct
pair (`pr_seen_over`) and never read, and the first time the limit is
reached in an epoch fleetd writes one log line and sends one notice. The
pairs of this epoch's own brackets are taken before the whole-log
candidates and have 16 more places, so a flood of candidates cannot hide
the ticket's own pull request. A seen note of a bracket pair carries
`bracket: true`. A seen pair becomes *verified* only by fleetd's read below, and only
verified pairs are `CONTROL_PRS`. A pair never moves back. A slice-2
ledger rebuilt by 0.109.0 gives seen pairs and an empty `CONTROL_PRS`
until the first read (at start). A `verified` note is never taken as a
duplicate of an earlier seen one.

**The read** (`facts.verify_pr`, `facts.read_pr_gh`). fleetd runs `gh pr
view <n> --repo=<r> --json headRefName,baseRefName,state,isCrossRepository,headRefOid`
(the head commit since merge-at-reviewed-commit, for the reviewed-commit fact)
through the `pr-verify` helper row (`fleetd/helpers.tsv`;
`helper.run_helper`, an argument list, no shell, `GH_PROMPT_DISABLED=1`,
`GH_PAGER=cat`, 30 s). It runs in the recorder's thread, never on the main
loop, at the reaps of `STEP_4_5`, `PR_ITERATE` and `STEP_4_6`, at start and
at every dispatch, for each seen pair that is neither verified nor
settled:

| Read | Result | Note |
|---|---|---|
| head = the record's `ticket`, base = its `base` or `integration`, same repository, state `OPEN`, or `MERGED` and the pair is in a bracket of this epoch | verified, in `CONTROL_PRS` | `ticket-fact`, source `verified`, with `pr_state` (the state read) |
| head and base match, but `CLOSED`, or `MERGED` and not in a bracket of this epoch, or the state unreadable | stays out until a bracket of this epoch records the pair, then read again | `pr-check`, code `PR_NOT_OPEN` |
| fails (`gh` fails, times out, no head, no `isCrossRepository`), or no `branch` record | stays seen; read again after 60 s, then 120 s, doubling to 15 minutes (no read without a record) | none; counted `pr_unverified` |
| a cross-repository (fork) pull request | `PR_UNKNOWN`: its bare head name proves nothing | `pr-check`, code `PR_UNKNOWN` |
| head = the `branch` fact's own integration branch (never a kept `branch-changed` record's) | stays out; settled for the epoch | `pr-check`, code `PR_INTEGRATION` |
| head and base match one kept `branch-changed` record as a pair | stays seen; settled (`PR_BRANCH_CHANGED`) | `pr-check`, code `PR_BRANCH_CHANGED` |
| any other head or base | `PR_UNKNOWN`: never verified in this epoch | `pr-check`, code `PR_UNKNOWN`, with the head and base read |

**The epoch and state rule.** fleetd does not know where an epoch starts
in the log, and `gh` gives no creation time in this read, so the whole
log's candidates still include an earlier epoch's pull requests. The rule
that keeps an old one out is the state: an `OPEN` pull request verifies
(a re-claimed ticket whose earlier pull request is still open is the same
work), a `MERGED` one only when this epoch's own `STEP_4_5` or
`PR_ITERATE` bracket recorded the pair (a bracket is this epoch's by
construction: fleetd spawned it after the epoch's dispatch), and a
`CLOSED` one never. An earlier epoch's merged pull request is therefore
`PR_NOT_OPEN` in a later epoch.

**Read limits.** Per ticket: at most 4 reads per drain pass (this epoch's
bracket pairs first); a pair the cap left over, or whose back-off ended,
is read at the next pass (about every second). At most 16 reads in any
rolling hour (`PR_READS_PER_HOUR`). The one exemption is a pair new to the
seen set or to this epoch's bracket set at the boundary that added it: it
is read there, within the per-pass cap, even with the budget spent. A pair
is new at most twice per epoch and the seen set is capped, so the exempt
reads have a fixed ceiling; every other read, at a dispatch or a reap
included, counts. A spent budget is counted once (`pr_budget_spent`) until
the ticket reads again. At most 8 pairs in back-off (`PR_BACKOFF_PAIRS`);
a further failed pair is counted (`pr_backoff_over`) and read again at the
next boundary. The reads of a pass run after that pass's appends and
pending-file write, outside the drain lock, within 30 s for the whole pass
(`PR_PASS_BUDGET_SECS`; each read's timeout is the smaller of 30 s and the
time left); a read that does not fit, or that `stop` overtakes, waits for
the next pass (`pr_reads_deferred`). The back-off, the budget and the
deferred set live in memory: a restart reads again at once. A settled pair is
not read again in the epoch (after a restart either: the `pr-check` note
is read back). No pause, no hold and no notice come from a read in this
slice: the `PR_UNKNOWN` hold and pause are slice 4c, and the merge and
merge-observation use of the verified set (`PR_UNVERIFIED` as a skip code,
no merge call for `PR_UNKNOWN`, `decide_merge` against the branch fact) is
slice 5. `facts.PR_UNVERIFIED` is defined for it and used by nothing yet.

What a worker can still do (one Linux user, not a security boundary): the
first branch record is read from the worker-writable log or the preamble's
rehydration of it (trust on first use, like the mode); the repository name
is the one the worker recorded; and a worker can change `gh`'s settings
folder or host so that the read answers falsely
(`docs/control-trust-debt.md`, section 3; the control GitHub identity is
Phase 13). A worker can also cause reads of pull requests of a repository
the credential reaches, by recording candidates: bounded by the per-pass
cap, the hourly budget and the boundaries fleetd itself reaches. An
earlier epoch's pull request that is still open verifies in a later epoch
when the branch names match. And a `pr-created` line inside a later
epoch's `STEP_4_5` or `PR_ITERATE` bracket that names an earlier epoch's
merged pull request (written by a worker, or by a backfill that runs
inside a bracket) still makes that pull request verified: the bracket rule
proves only where the line was written, not when the pull request was
made. So slice 5 must read the state and the head again when it observes
a merge, and must never take "verified" to mean "merged" (or merged in
this epoch).

## The merge rule and the merge observation (slice 5)

fleet-controller 0.111.0 with ticket-auto-pipeline 0.208.0, setting on
only. The merge rule has three implementations held equal by one table
(`merge_blocked_reason` in `lib/branch-resolve.sh`, its copy in
`lib/auto-merge.sh`, and fleetd's `orchestration.run_auto_merge`). Each now
takes every input as the stricter of fleetd's record and today's source:

| Input | Today's source | fleetd's record | Stricter means |
|---|---|---|---|
| mode | env file `AUTONOMY`, the log's effective mode | `CONTROL_MODE` | the stricter mode; with no requested mode, the control mode alone |
| class | `notes.md` `## Complexity`, `COMPLEXITY` | `CONTROL_CLASS` | `complex` wins |
| outcome | every `META\|outcome-label` | `CONTROL_OUTCOMES` | every label of both must be `Smooth`; a label deleted from the log still counts |
| pull request | the log's latest `checkout-pr` / `pr-created` | `CONTROL_PRS` (verified pairs) | not in the set: no merge |
| environment | env file `TICKET_ENV`, the manifest's `env` / `env_carry`, the log's `env=` | the `branch` record's environment, `CONTROL_TICKET_ENV` (0.146.14) | any of them set: a person merges |
| ticket branch (fleetd) | the log's last `META\|branch-context` | the epoch's `branch` record | the live head must equal the record |

A merge that a person must make is not a hold: no notice, no question, no
stop. The pull request waits for a person's merge, as any complex ticket's
does in `semi-auto`. `auto` gets no new stop: since 0.111.1 a
`PR_UNVERIFIED` merge is deferred and retried by fleetd ("Slice 5 review
fixes" below). Tables: `lib/tests/fixtures/merge-rule/table.tsv`
gains the case `ledger-absent` (setting on, no facts: no merge), and
`table-control.tsv` lists rows with control values, among them an empty
`MERGE_POLICY` with control mode `manual`.

**fleetd's merge.** `gather_merge_inputs` reads the recorder's
`merge_facts`. Before the first ledger read the merge is skipped
(`PR_UNVERIFIED: … facts are not read yet`); with no branch record it is
skipped (`PR_BRANCH_UNRECORDED`). At the live read fleetd calls
`Recorder.verify_for_use` for the pair: a pair already verified needs no
read; a settled pair answers its code; otherwise fleetd reads GitHub once,
counted in the ticket's hourly budget (16 reads), and that read is the
merge's live read too. Answers: `verified` (the merge goes on, the head is
compared with the control branch record), `PR_UNVERIFIED` (gh failed,
backing off, or the budget is spent: skip, no merge call, the merge waits),
`PR_UNKNOWN` and the other settled codes (skip, no merge call, settled for
the epoch). A verified pair is still read live before the merge call: a
verified pull request that is closed or whose head moved is not merged.

**Bash paths.** `merge_blocked_reason --pr REPO:N` (pr-merge-gate.sh passes
the pair it merges) answers "pull request not in fleetd's verified set
(PR_UNVERIFIED) requires human merge" for a pair not in `CONTROL_PRS`, an
unknown repository, or a facts file that cannot be read. `auto-merge.sh`
logs `META|pr-auto-merge|skip|PR_UNVERIFIED: PR N is not in fleetd's
verified set` and returns 3. Neither makes a `gh` call for such a pair.

**The feedback check.** `pr-feedback-check.sh` prints `NEXT=UNAVAILABLE`
and writes `META|pr-feedback-check|warn|PR_UNVERIFIED: …` for a pull
request outside the set, without reading it. `detect-resume.sh` then stays
at `STEP_5`. fleetd checks the set itself before it calls the script; an
unverified pull request (or the script's own `UNAVAILABLE`) falls back to
`STEP_5` with a warn line, as for a timeout, never `STEP_6`: a merged
state fleetd did not verify is never reported.

**The merge observation.** fleetd's merge-poll sweep passes
`MERGE_POLL_CONTROL_FILE` (the control copy, `merge-observations.jsonl`,
kind `merge-observations`) and `MERGE_POLL_CONTROL_PRS` (`tid:repo:number`
pairs). fleetd builds the set before the sweep: a candidate (the same rule
merge-poll uses, from `runs.jsonl`) counts when its pair is verified, or
when `verify_for_use` verifies it now (at most 2 reads per sweep, 15 s each,
counted in the hourly budget; an ended ticket's pair can be read, its facts
file is not written again). Merged observations of the control file from
the last 14 days stay in the set so the close can retry. Under the setting:

- a candidate outside the set is not read (one stderr line);
- each merged observation is written to `runs.jsonl` as before and to the
  control file;
- `merge_poll_close_merged` closes a ticket (`merge-observed`, Review to
  Done) only from the control file's merged observations whose pair is in
  the set. A `kind:"merge"` record a worker appends to `runs.jsonl` closes
  nothing;
- a worker's own one-shot sweep (pipeline-finalize; the facts directory is
  set and the control file is not) observes and closes nothing.

### Slice 5 review fixes (fleet-controller 0.111.1, pipeline 0.208.1)

The post-merge review of slice 5 (`openspec/changes/control-recorded-facts/review-5.md`)
found flag-on defects only. With the setting off nothing below changes.

- **`PR_UNVERIFIED` is a deferral, never a person's stop** (M1, M3). Step
  6a (`pr-review-transition.sh`) keeps a ticket whose only reason is
  `PR_UNVERIFIED` in Review (`uat_decide_trigger --merge-deferred`):
  `pr-review-pass-merge-pending` under UAT Policy `epic` and for a
  per-ticket ticket with no UAT URL, so the ticket is not Done (and its
  `blocked-by` dependents are not released) before its pull request is
  merged; merge-poll fires `merge-observed` once fleetd has merged it, with
  no person involved. A per-ticket ticket with a UAT URL goes to UAT as with
  the setting off (it reaches UAT before fleetd's merge; `flow.sh` refuses
  a `uat-pass` with exit 11 until that merge is on record). The line is
  `META|uat-decision|info|trigger=<t>; merge deferred to fleetd: <reason>`. Step 6b skips the merge with its log line
  and posts no PR comment (M2). fleetd's STEP_4_6 merge then retries: a
  skip with `PR_UNVERIFIED` (not in the set, facts not read yet, or a read
  whose result was dropped because the ticket ended or its epoch changed
  during the read, S8) writes `META|pr-auto-merge|info|deferred: …` once and
  is tried again from fleetd's cycle, after 60 s and then doubling to
  15 minutes, each time a full merge decision with fresh inputs and the
  supersede check. A retry waits while a worker runs, a record is open or
  the ticket is queued. The entry ends on any other answer (a merge, or a
  give-up: round 4, R4-2), on a spawn of a new run, on a fence of a new
  run's worker or of the deferral's own generation, and on a stop pin or a
  cancel (round 5, R5-1). After 24 hours fleetd writes one
  `META|pr-auto-merge|warn|left for a person …` line and sends one notice.
  A retry that ends in another skip or a failed merge call also sends one
  notice. A deferral ends in a merge, a notice (24 h, or a retry that ends
  in another skip or a failed merge), or a drop when the ticket was
  superseded (fence, stop pin, cancel, or a new run or review iteration by
  stored position); a drop writes one stderr line and no notice. fleetd
  tries at most two deferred merges per main-loop pass, round robin, and
  checks for shutdown before each. For a running worker the 24 h age is
  checked before the busy check, so a ticket whose worker stays busy still
  ages out (a queued ticket does not: round 3); a replayed STEP_4_6
  record keeps the first deferral time its notes hold. With no repository
  in the log the skip says so, and the 24 h notice ends with the last
  answer.
- **`MERGE_SET_OPEN` is a deferral too** (fleet-controller 0.139.18, #1075):
  a ticket with pull requests in several repositories, of which at least one
  cannot be merged now. Each must be in fleetd's verified set; one that is
  not gives `PR_UNVERIFIED` for the ticket, and none is merged. The give-up
  names no pull request for merge-poll to watch, because there are several.
- **A ledger fault before the first read** (design D4, as at the gate). A
  ledger that faults before fleetd has read it once (for example
  `LEDGER_BUSY`, or an unreadable ledger) means today's inputs for the merge
  and the feedback check: the merge rule runs as with the setting off, with
  no check of fleetd's pull-request set, and the fault's one notice says so
  (`Recorder.faulted_unread`, `orchestration.control_recorder`). Before the
  first read with no fault the merge waits (a deferral, tried again). A
  fault after a read keeps the facts fleetd read. A retry of
  an ended ticket may read GitHub (as merge-poll does); an entry is dropped
  when the stored position is not STEP_5, STEP_5_5 or STEP_6 (a new run
  decides its own merge). A restart rebuilds the set once the ledger is
  read, from fleetd's own merge-attempt notes (each carries the generation):
  the last note being the `PR_UNVERIFIED` skip or `deferred:` line of a
  current-epoch generation re-adds the entry with its first deferral time,
  so the 24 hours run on. Limit: a rebuilt entry reads the worker's env
  file from the scratch dir; once the tmp sweep removed it (24 h untouched)
  the retry skips with `MERGE_INPUT_MISSING` and the notice goes out
  instead of a merge. `/health` lists the waiting tickets
  (`control_facts.deferred_merges`).
- **One pull request for Steps 6a and 6b** (S6).
  `pr-review-transition.sh --pr OWNER/REPO:N` takes the pair Step 6b
  merges. A given pair that differs from the log's `checkout-pr` pair is
  `PR_UNVERIFIED` in both steps.
- **Missing control lib** (S9). With `FLEET_CONTROL_FACTS_DIR` set and no
  `lib/control-facts.sh`, the bash merge rule, `auto-merge.sh` and
  `pr-feedback-check.sh` keep every pull request out of the set, as fleetd
  does.
- **The live read at the merge** (S1, S2). It also asks `baseRefName`,
  `isCrossRepository` and `mergedAt`. A fork or an unreadable answer is
  `PR_UNKNOWN`. A base that is neither the record's base nor its
  integration branch is `PR_BASE_MISMATCH`. A merged pull request counts as
  merged only when `mergedAt` is at or after the epoch's start
  (`merge_facts`' `epoch_since`); otherwise `PR_MERGED_EARLIER`, or
  `MERGE_INPUT_MISSING` when either time is unknown. A pull request number
  with a leading zero is `PR_NUMBER_INVALID` on the control path, as in
  bash.
- **Workers never inherit the merge-poll names** (M4).
  `MERGE_POLL_CONTROL_FILE` and `MERGE_POLL_CONTROL_PRS` are in
  `worker_env._NEVER_INHERITED` and are dropped from fleetd's environment
  at start. fleetd passes them only to its own merge-poll helper.
- **The merge observation** (S2-S5). `MERGE_POLL_CONTROL_PRS` items are
  `<tid>:<owner/repo>:<number>:<since>` (`since` may be empty; the old
  three-part form is still read). The control copy of each observation
  carries `merged_at` and `epoch_since`. A ticket closes only on a merged
  observation whose `merged_at` is at or after its pair's `since`. The
  control file is written first, then `runs.jsonl`; a failed control append
  writes one stderr line, and a `runs.jsonl` merge record with no control
  copy keeps the pair a candidate, so the next sweep observes it again. A
  bad `runs.jsonl` line (a `tid` that is not a ticket id) is skipped, never
  fatal for the set; a refused read of `runs.jsonl` writes one stderr line.
  A read slot (2 per sweep) is charged only for a real read. A candidate
  past `MERGE_POLL_MAX_AGE_DAYS` (14) is written `stale`, in or out of the
  set, with no `gh` call; `stale` never closes a ticket.
- **Tickets in Review at the flag flip.** The sweep closes one only when
  fleetd can verify its pair, which needs the control branch record (in
  practice a run with the setting on) and a merge in the current epoch. A
  ticket from before the flip is skipped with one stderr line until its run
  is 14 days old, is then recorded `stale`, and a person closes it. A
  `runs.jsonl` terminal record with no control copy ends no candidate, in
  or out of the set, so the first sweep after the flip writes one `stale`
  record per older ticket whose run ended more than 14 days ago (no `gh`
  call, nothing closed).

### Slice 5 review fixes, rounds 3 to 7 (fleet-controller 0.113.1, pipeline 0.210.1)

Rounds 3 to 7 of `review-5.md`. Flag-on only; with the setting off
nothing changes, except one new person's command (`merge-poll.sh
--observe`, below), and the `log_line_offset` field fleetd writes into
every post-dispatch record, with the setting off too (nothing reads it
then).

**A defect that predates this change** (found in round 6, R6-3; fixed in
fleet-controller 0.115.3, #1012: fleetd now writes the
`PR-REVIEW|pr-review|waiting|` line at the STEP_4_6 spawn, and
`router-step.sh post-spawn` writes the anchor inside it at the reap, so a
passed review routes `OK` from `phase-result` and fleetd's merge reaches the
pull request checks; `fleet-controller/CLAUDE.md`, "The review bracket").
What follows describes the behaviour before that fix. Under phase dispatch neither fleetd nor the STEP_4_6 worker writes a
`PR-REVIEW|pr-review|waiting|` line: fleetd opens a bracket only for
`EXEC|plan-review`, and the PR-review skill writes no `waiting` line. So
`phase-route.sh PR-REVIEW` answers `no-bracket` and fleetd's own merge
(`run_auto_merge`) always skips with `PR_REVIEW_NOT_OK`, with the setting
off too. With the setting off the worker's own Step 6b merges, so the only
loss is fleetd's second try. With the setting on the worker defers every
merge to fleetd, so every deferral ends in `PR_REVIEW_NOT_OK`; since round 6
that is a give-up with a notice (below), never a silent wait. **This defect
was why, with the setting on, every merge fleetd deferred went to a
person**: the retry and 24-hour paths below were not reached. It blocked any
change of the setting's default (R7-5) until 0.115.3.

- **A ticket fleetd gave up on still closes** (R3-1, R4-3). Since round 2
  a ticket whose merge fleetd defers waits in Review with `reviewed`, and
  its `blocked-by` dependents stay held. fleetd gives the merge up in four
  cases: 24 hours with no verification; a retry that ends in another skip
  or a failed merge call; a first merge answer other than `PR_UNVERIFIED`
  on a ticket whose worker left the merge to fleetd (R4-2, below); and 7
  days for a ticket that stays queued or keeps a post-dispatch record open
  (R4-8, below). It then writes
  `META|pr-auto-merge|warn|left for a person: …` and sets a give-up mark
  for the ticket.
  - **The pair is frozen at the give-up** (R4-3). fleetd reads the pull
    request from the ticket log at that moment, as the merge reads it: the
    last `PR-REVIEW|checkout-pr|done|<n>` and the repository
    `ticket_pipeline_pr_repo` names for it (`orchestration.log_pr_pair`).
    The pair is kept on the mark and on the give-up note (`ext.pr_repo`,
    `ext.pr_number`), so a restart rebuilds the mark with it. `runs.jsonl`
    is not read for it.
  - **No pair for a pull request that is not the ticket's** (R5-5). When
    the merge answer says the pull request the log names is not one fleetd
    may merge for the ticket (`PR_HEAD_MISMATCH`, `PR_UNKNOWN`,
    `PR_BASE_MISMATCH`, `INTEGRATION_PR_GUARD`, `PR_INTEGRATION`,
    `PR_MERGED_EARLIER`, `PR_NUMBER_INVALID`, `PR_HEAD_UNREADABLE`), or that
    it is closed (`PR_CLOSED`, `PR_NOT_OPEN`), no pair is frozen and the
    notice never says "merge" that pull request: it gives the no-pair step
    below (for a closed one: reopen and merge it if it is the ticket's, then
    the same step, or cancel the ticket; R6-5).
  - **The notice** names that pull request and its source (`owner/repo#n`,
    "as the ticket log names it at the give-up") and says what the person
    does: merge it, and fleetd's next merge-poll sweep moves the ticket to
    Done, usually within about 15 minutes (`FLEET_MERGE_POLL_CYCLES` cycles
    plus merge-poll's 10-minute interval per pair; longer when more than two
    given-up pairs are due, since a sweep reads at most two). If it is not
    Done after an hour, the notice gives the `--observe` step below with the
    pair filled in. About the merge answer the
    notice carries only its code, from a fixed list
    (`supervisor.MERGE_NOTICE_CODES`; any other is `UNLISTED`; a failed
    merge call is `MERGE_CALL_FAILED`); the answer's text, which can hold
    what a worker wrote, stays in the log line (R5-6). A ticket that should not be
    finished can be cancelled with `/ticket-cancel <ID>`. A cancelled
    ticket does not release its `blocked-by` dependents (R4-5): they stay
    held until a person cancels or re-plans them too.
  - **No pair** (R4-4, R5-7, R6-1). When the log names no number, or no
    single repository (or the answer froze none, above), the notice says
    that merge-poll cannot close the ticket. The ticket's dependents are
    released only when `ticket_pipeline_merge_state` says `merged`, and
    that check reads `runs.jsonl` merge observations of the log's pull
    request first: an `open` or `closed` one (the finalize one-shot sweep
    writes `open`; fleetd's sweep writes every observation) is answered
    before any `META|manual-merge` line is read. So a `manual-merge` line
    releases nothing once an observation exists, and the round-5 advice did
    not work. The one step now, after a person merges the ticket's pull
    request, run from the person's own terminal, in the tickets root with
    `REPOS_ROOT` set:
    `bash ~/.claude/skills/lib/merge-poll.sh --observe <ID> <owner/repo> <number> <log dir>/runs.jsonl`.
    It closes on GitHub's fresh answer only (R7-6): it first checks that
    the ticket log's pull request (`ticket_pipeline_pr_ref`: the latest
    `META|pr-created`, else `PR-REVIEW|checkout-pr`; its repository from
    that record, else `ticket_pipeline_pr_repo`) is exactly `<number>` in
    `<owner/repo>` (else exit 1, nothing read or written: R7-3). Then it
    reads the pull request from GitHub and appends that observation to
    `runs.jsonl` (a `merged` one outranks every `open` or `closed` one).
    When that observation is not in `runs.jsonl` afterwards (a lock
    timeout or a failed write: `runs_append` returns 0 either way), it
    exits 3 and closes nothing, so an older `merged` record cannot decide
    in its place (R8-2).
    Only when that fresh read is `merged` does it run the close for the
    ticket (Review with `reviewed` and `merged` to Done,
    `merge-observed`), which releases the dependents; a `merged` record
    already in `runs.jsonl` (which a worker can write) closes nothing
    when GitHub says the pull request is open. It prints `OBSERVED=`,
    then `MERGED_AT=` (GitHub's merge time) and `MERGE_STATE=` only when
    the fresh read is `merged`, then `STAGE=`; it exits 0 only when the
    ticket is Done;
    exit 1 says why: not merged yet, the run has not ended
    (`MERGE_STATE=not-complete`: run it again after the run ends), no
    manifest stage (check `REPOS_ROOT`), or not in Review with `reviewed`.
    When the ticket log names another pull request than the merged one,
    or none with its repository, it refuses: the notice says to record the
    merged one first, with
    `bash ~/.claude/skills/lib/plog.sh --log-file <the ticket's log> META pr-created info '{"pr":N,"repo":"owner/repo"}'`
    (the latest `pr-created` is the log's pull request). The notice names
    both paths as they are when every character is plain (letters,
    digits, `_./+-`), else as `<ticket log>` / `<runs file>` (fleetd does not quote for a
    shell). The mark is kept and passed to nobody.
  - **`merge-poll.sh --observe`** is today's rule run by a person (D4): it
    ignores `FLEET_CONTROL_FACTS_DIR` and the `MERGE_POLL_CONTROL_*`
    names and writes no control copy. It is refused (exit 4) in an agent
    session or a fleetd worker and without a terminal
    (`human-terminal.sh`), so a worker cannot close its own ticket with
    it; exit 2 is a bad argument or `REPOS_ROOT` not set (refused before
    anything is read or written, R7-4), 3 a pull request GitHub did not
    answer for, 1 a ticket that is not Done afterwards or a pull request
    the log does not name, 3 also an observation that is not in the runs
    file afterwards (R8-2). It uses the absolute folder of the runs file
    it is given as the log folder. The log's repository and the manifest
    stage are a worker's text: it prints a repository only when it is a
    plain `owner/repo` (else `(not a plain owner/repo)`) and a stage only
    when it is one of its known stage words, a copy of `workflow.json`'s
    stage words kept equal by a test (else `(not a known stage)`), so no escape sequence or free text from them reaches the
    person's terminal (R8-3).
  - **A ticket no longer in Review.** When the manifest stage is known
    and is not Review (for example a per-ticket ticket already in UAT), the
    notice says only that the merge is left for a person.
  - **merge-poll.** fleetd passes the marks that have a pair to its sweep
    as `MERGE_POLL_CONTROL_GIVEN_UP`
    (`<tid>:<owner/repo>:<number>:<since>`, `since` the first dispatch of
    the current epoch; a mark whose `since` is not known is left out). The
    sweep observes each such pair by itself, whatever `runs.jsonl` names
    for the ticket: control file first, then `runs.jsonl`; at most once
    per `MERGE_POLL_MIN_INTERVAL_SECS`; never again once the control file
    holds a merged observation of it, or a closed one made at or after
    `since` (a `closed` of an earlier epoch says nothing of a reopen since:
    round 5). At most `MERGE_POLL_GIVEN_UP_PER_SWEEP` (default 2; a value
    that is not a whole number above 0 is the default, R6) given-up pairs
    are read per sweep, picked in a random order (awk `rand()`, since macOS
    has no `shuf`): these reads come
    before the candidates and the close pass inside the sweep's 60-second
    helper limit, and a pair whose read keeps failing does not keep the
    others from being read. fleetd stops passing a mark 14 days after the
    give-up (`MERGE_GIVEN_UP_WATCH_S`, the time of the give-up note on a
    rebuild); a merge made later is closed by hand (the `--observe` step).
    It
    closes the ticket only
    on a merged observation of exactly that pair in the control file whose
    `merged_at` is at or after `since`. The other close conditions stay:
    stage Review with `reviewed`, and `ticket_pipeline_merge_state` says
    `merged`. That check reads the pull request from the log again (the
    last `pr-created`, matched by number) and also accepts a
    `META|pr-merged` or `META|manual-merge` line, which a worker can write,
    so a log changed after the give-up can still stop a close; it cannot
    make one, since the control observation of the frozen pair is needed
    too. A `runs.jsonl` candidate of the
    ticket that is not in the verified set is skipped like any other.
  - This is the one place where the sweep observes a pull request fleetd
    did not verify: only for a ticket fleetd itself gave up on, only for
    the pair fleetd froze, and only to fire `merge-observed` after a merge,
    which is what the setting off does for every ticket.
  - **The mark ends** at a spawn of a new run (R4-1, R4-7): a spawn of a
    later generation at a position other than STEP_5, STEP_5_5 or STEP_6
    (a new dispatch, or a review iteration). The STEP_5, STEP_5_5 and STEP_6
    spawns that follow the deferral in the same dispatch keep it, and so
    does a spawn of the mark's own generation. A new dispatch alone does
    not end it; its first spawn does. A restart rebuilds the mark once the
    ledger is read, by the same rule: the ticket's last merge-attempt note
    is the `left for a person` line, of a generation above the epoch floor,
    with no such spawn in the ledger after it (`Recorder.spawn_positions`)
    and no fence that ends it. After the line, a replayed record's own
    skip or failed-merge notes of the same generation do not hide it
    (R5-4).
  - **Fences, dispatches, stop pins and cancels** (R5-1). A deferred merge
    and a give-up mark follow one rule. A fence ends them only when it is a
    fence of a new run's worker (its generation was spawned at a position
    other than STEP_5, STEP_5_5 or STEP_6), of the deferral's own
    generation, or of a generation whose step is not known. The fenced
    worker's step is its ledger spawn row; a spawn row reaches the ledger
    after the spawn and an adopted worker has none, so without one it is
    the store's position, written when fleetd dispatched the step (R6-4).
    A kill of the
    same dispatch's later STEP_5, STEP_5_5 or STEP_6 worker (a fence above
    the deferral's generation) ends neither. A dispatch ends neither: the
    first spawn of a new run does (a re-dispatch that resumes at STEP_5
    keeps them; one that resumes at STEP_4_5 ends them at its spawn). A
    stop pin and a cancel still end a deferred merge. The rule is the same
    in memory (`_merge_deferred_stale`, `_merge_poll_given_up_env`,
    `_merge_spawned`) and on a restart (`_merge_given_up_from_notes`,
    `_merge_deferred_from_notes`).
  - **Pruning** (R4-6). Each sweep, and the rebuild, drops a mark whose
    ticket's manifest stage is known and is not Review (closed or moved
    on), whose give-up is older than 14 days, whose pull request the
    control file holds as `closed` from an observation made at or after
    the current epoch's start, or whose
    merged observation is older than merge-poll's 14-day close window. A
    merged observation inside that window keeps the mark, so a close that
    failed (for example a busy lock) is tried again at the next sweep.
- **A first merge answer other than `PR_UNVERIFIED`** (R4-2). The worker's
  Step 6a knows only "listed" and "not listed", so it leaves the merge to
  fleetd (`META|uat-decision|info|…; merge deferred to fleetd: …`) for any
  pair outside the set. When fleetd's first merge then answers with a
  settled code (`PR_BRANCH_CHANGED`, `PR_UNKNOWN`, `PR_INTEGRATION`,
  `PR_NOT_OPEN`, `PR_HEAD_MISMATCH`, `PR_BASE_MISMATCH` and the others) or
  a failed merge call, fleetd gives the merge up: one line, the mark and
  one notice with the answer's code. Before, the entry was dropped in
  silence and nothing closed the ticket. Rounds 5 and 6:
  - Only the lines the STEP_4_6 worker wrote count: the last
    `META|uat-decision` line after fleetd's own position when it spawned
    that worker must be the deferral (R5-2, R6-3). The position is the
    reaped worker's `log_line_offset`, stored with the post-dispatch record
    (`log_line_offset`), so a replay after a restart reads the same lines.
    Round 5 used the log's last `PR-REVIEW|pr-review|waiting|` line, which a
    fleetd-dispatched worker never writes (the defect above), so it never
    gave up and an old manual-router line brought the stale-line case back.
    An earlier run's line gives nothing up. A record without the offset (an
    adopted worker, a record of an older fleetd) reads only the lines after
    the log's last `META|outcome` line (R8-1): an earlier run that ended
    wrote that line after its deferral line, and the running one has not
    written it yet (its finalize is at STEP_6, after fleetd's merge at the
    STEP_4_6 boundary). So an earlier run's deferral line never turns a
    failed review into a "merge it" notice (R7-2), and this run's own
    deferral line still gives up with a notice for every code, never a
    silent wait. An earlier run that ended with no `META|outcome` line (a
    crash before its finalize) is read with the running one. The offset is counted and the log
    sliced with one line splitter (the hardened reader's lines), so a line
    with a character `str.splitlines` also splits on cannot move it.
  - `PR_REVIEW_NOT_OK` with the worker's deferral (with a stored offset,
    or without one after the last `META|outcome`, R8-1) gives up too
    (R6-3): the
    worker's review passed and fleetd's check of it did not, so a person
    decides. The pair is frozen and the notice says fleetd could not
    confirm the review from the log, so the person checks the review before
    merging.
  - The answer's code is the result's own (`StepResult.code`, R6-2): a
    `NOT_ELIGIBLE` or `MERGE_AUTHORIZATION` skip's text has no code prefix,
    so round 5's notice said `UNLISTED` for them.
  - The line and the mark are written when the answer settles, at the
    boundary under the lock (the pair is read then, one local `bash` call);
    only the notice waits for the next deferred-merge pass on the main loop
    (R5-3). The give-up note carries the code (`ext.code`), and a sent
    notice is followed by `META|pr-auto-merge|info|a person was told:
    <CODE>` (a merge-attempt note of the same generation, R6-6). A restart
    before the notice finds the give-up without that note and sends it
    then, once (the rebuild, or a replayed record). The notice counts as
    sent, and the `told` mark and note are written, only when the notifier
    ran (`_notify_control` True; R7-1). When it did not (no script, it
    could not start, or it timed out), the notice stays untold and is tried
    again at the next deferred-merge passes, at most `MERGE_NOTICE_TRIES`
    (3) times, then one stderr line; a restart's rebuild sends it. A
    notifier that timed out may still have posted, so a person can get up
    to 3 copies of one notice.
  - These lines (the give-up and the `a person was told` line) are written
    after the run ended, so they can follow `META|outcome`. Readers take the
    last `META|outcome` line, not the last line, so the outcome stays the
    same. `pipeline-finalize.sh`'s tail guard looks at the last line only:
    a finalize of the same run called again after such a line writes one
    more `META|outcome` line, with a summary derived from the same log
    (fleetd's lines match none of its patterns). Finalize runs once per
    router exit, so this needs a retried finalize after fleetd's line.
  - A replayed record whose give-up of the same generation is on record,
    or held by this fleetd (also when its line could not be written),
    writes no second line; it sends the notice only when none was sent
    (R5-4, R6-6). Before the ledger is read no note can be asked: a record
    replayed then could give up twice. A reap waits for that read, so this
    needs a record left open by a crash and replayed before the read.
- **A ledger fault before the first read** (R3-2). The sweep follows D4
  fully: with `Recorder.faulted_unread()` it runs without
  `FLEET_CONTROL_FACTS_DIR` and the `MERGE_POLL_CONTROL_*` names, so it
  observes and closes from `runs.jsonl` as with the setting off. The
  fault's one notice says so. Before the first read with no fault the
  sweep still observes and closes nothing.
- **A queued ticket does not age out at 24 hours** (R3-3, R4-8). A
  deferred merge of a ticket that has a queue entry, or post-dispatch work
  open or in flight, waits without the 24-hour check: its own dispatch or
  record decides the merge. A running worker does not stop the age. Past 7
  days (`MERGE_DEFER_CEILING_S`, equal to `post_dispatch.MAX_AGE_S`, the
  age at which an open record is stale) the merge is given up whatever
  keeps it waiting, and the line names what it waited for.

## The reviewed commit (merge-at-reviewed-commit)

fleet-controller 0.142.0 with ticket-auto-pipeline 0.226.0, setting on
only. A pipeline merge is made only at the commit the PR review saw. The
log's record of that is `META|pr-reviewed|info|<owner/repo>#<n> <commit>
<base>`, which `pr-set.sh diff --record` writes during the review (Step 4).
A worker can write that line too, so fleetd records its own fact.

**The fact** (`reviewed`, one per pull request, in a `ticket-fact` note,
source `boundary`). Value `{repo, number, commit, base, state, review}`.

1. At the reap of `STEP_4_6`, after the review worker exited, fleetd takes
   the records of that worker's own bracket only (the lines after the
   spawn's offset, the latest review run there), and only when the log
   before the offset still has the hash fleetd took at the spawn. It
   stores each as `state: unread`, with `review` the generation of that
   review worker. Then it plans one read of the pull request (`pr-verify`
   row, with `headRefOid`), counted in the ticket's hourly budget and the
   per-pass cap. An adopted worker, a worker from before a restart and a
   log rewritten before the offset give no record.
2. The read fills the fact in: `match` when GitHub's head commit and base
   equal the stored record, `stale` when they do not. A failed read
   leaves it `unread`.
3. A fact a read left `unread` (the limits left the read out, or it failed)
   is filled in by the merge's own live read (`reviewed_seen`), but only
   for the stored record: the merge passes the log's record of now, and a
   record that differs from the stored one is never taken. The merge then
   finds no match.
4. Only the reap of a later review generation replaces a fact. A reap of
   the same generation keeps what is stored, so a `stale` holds for the
   whole generation. The first read of a record stands: a `stale` is never
   made `match`.
5. Fail closed: a review generation with no record of its own for a pull
   request (none in its bracket, or no provenance) makes that pull
   request's earlier fact `stale`, and a review whose generation fleetd
   does not know stores its records as `stale`. The merge then goes back
   to review.
6. The key is `(repo.lower(), number)`, as every consumer compares
   repositories; the name as written is kept for the facts file.

**The facts file** carries `CONTROL_REVIEWED`: `<repo>#<n>:<commit>:<base>`
for a `match`, `<repo>#<n>:stale` for `stale` and for `unread`. The bash
merge paths (`merge_reviewed_check`) and fleetd's (`reviewed_check`) take
the stricter of the fact and the log: both must equal the live head and
base. No fact, an `unread` one or a `stale` one is `REVIEWED_HEAD_MOVED`:
back to review, never a merge. `table-control.tsv` has the rows where the
two disagree (`fact-other`, `fact-stale`, `fact-absent`, `log-other`).

**Several pull requests.** fleetd judges each pull request of the set at
its live head and base, keeps that pair, and requires the answer of
`pr-set-merge.sh --control` to name the same pair for each one. A head or
base that moved between the two is `REVIEWED_HEAD_MOVED` or
`REVIEWED_BASE_MOVED`, and each merge call is bound to the judged commit.

**Known limits.**

- A ticket that was past its review when the setting was turned on has
  no stored fact, so its merge goes back to review once.
- A review worker fleetd did not spawn and hash (adopted, or from before
  a restart) records nothing, so its ticket goes back to review once more
  when the merge comes.
- A deferred merge that fleetd tries again after the run ended, and that
  finds a moved head, does not start a new review: the merge is given up
  and a person is told, as for any other skip of a retry.
- Not a security boundary: with one Linux user a worker can write the
  ledger. See [Not a security boundary](#not-a-security-boundary).

## Questions, the class reset and the approval's plan (slice 4b)

fleet-controller 0.112.0 with ticket-auto-pipeline 0.209.0, setting on
only (tasks 4.3c, 4.3d, 4.4b).

**Open and released keys.** Each `[needs-human]` question fleetd recorded
is a key (slice 2). A key is `open` or `released`. It is released only by
a person's act, as fleetd can judge one (one Linux user: see the known
limits), in one of two ways, and only for keys fleetd had recorded (a prefix it
never recorded releases nothing):

1. **The ledger path.** `approve.sh` records a `plan-approval` decision on
   the terminal channel whose `ext.questions` lists the 12-character key
   prefixes the person was shown (`ext.via` is `question-release` on the
   already-approved path). fleetd judges each new person decision once, at
   the release step: it counts only when no worker of the ticket is in
   fleetd's child table at that moment, no process of the last worker's
   process group lives, and its seq is above the ticket's `reap_seq` (the
   ledger head fleetd read when it last reaped a worker of the ticket).
   Aux workers (the inspector, prescans) open and close a bracket like
   phase workers: their reap moves `reap_seq` and the process group. A
   worker fleetd kills gets the same bookkeeping as one that exits. A
   counted approval releases the keys it names: a
   `question-release` note (`keys`, `via: ledger`, `decision_seq`). One that
   does not count is an `approval-during-run` note and one notice ("run
   approve.sh again after the worker finishes"). When the head cannot be
   read at a reap, fleetd reads it again (`REAP_HEAD_TRIES`, 3 reads in
   all, 0.05 s apart); when every read fails, `reap_seq` is the first head
   read afterwards, and a decision at or below it is not counted either:
   fleetd cannot tell whether it was made while the worker ran. Its notice
   says so ("fleetd could not read the ledger when the last worker ended;
   run approve.sh again"), for a rejection too. A decision is applied
   once: its seq is in the note, and a restart never applies it again. A
   prefix that two open keys share (a 12-hex collision) releases neither
   (`release_prefix_shared`). On the already-approved path a counted
   release approves the plan as it is then (its current `plan-v1`), also
   one changed by an edit of `notes.md` since the earlier approval.
2. **The manifest path.** A change of a field only a person writes
   (`questions_ack`, a `human` `last_approval`, `last_reject`) that fleetd
   first sees at a release step counts only when its previous look at the
   manifest was taken while no worker ran and no process of the last
   worker's group lived, no worker runs now, no process of that group lives (`spawn_backend` starts each
   worker as its own group), and no person decision of that field's group
   was seen since the ticket's latest spawn. A change first seen at a reap
   happened inside the bracket: it is taken as the new snapshot and never
   counts. `rev`, `questions_unreleased`, `pending_event` and a policy
   approval are never compared. A `questions_ack` releases the keys it
   lists that were open at the previous look; a new human `last_approval`
   releases every key open at the previous look. A `question-release` note
   with `via: manifest` and no `decision_seq`.

**Where the release runs.** First, before anything reads the facts file:
at the start of every step fleetd dispatches (`_dispatch_step_locked`,
before a bash gate or a spawn), before every gate fleetd judges, before
each probe of the hold passes, and once at the start of the hold reconcile
pass. It reads the ledger only when the head moved past what fleetd has
read and the new records are not all its own appends.

**What the gates count.** The facts file carries `CONTROL_OPEN_UNRELEASED`
and `CONTROL_OPEN_KEYS` (the open keys' prefixes, comma-separated). The
entry gate, the reapprove gate and `gate-check.sh --mode implement` hold on
a value above 0 in every mode, and a manifest approval does not pass it;
fleetd's own gate answer is `mismatch` (counted as `gate_unreleased_hold`),
and for such a gate fleetd records no approval: no policy record, and no
`human-observed` for a person's approval in the manifest.
Otherwise today's rule over the open bullets applies. A question a worker
adds after a person's approval therefore gates; an edit of `notes.md` after
an approval does not (release is by key, not by plan content).

**What a person sees.** `terminal_decision.py questions` lists every open
key with the bullet that matches it, else an answered bullet, else its
stored text from the ledger, else its prefix alone; then every open bullet
fleetd has not recorded yet (`new`). The text is worker text, shown as
data: printable characters only, at most 200. `approve.sh` shows the list,
asks its one question and passes the same list as `--questions` and
`--expect-keys`; a list that changed while it was on screen is refused
(`QUESTIONS_CHANGED`), nothing recorded.

**The class reset (D3a).** `reject.sh`, with a live switch file, records a
`plan-approval` decision with answer `reject` (`terminal_decision.py
plan-rejection`) and writes `last_reject` in the manifest. fleetd counts it
by the same rules as an approval and writes a `class-reset` note: the class
is cleared and is recorded again at the next entry gate as it is, even
when looser (the first-gate mark of the class is cleared; the questions'
mark is not); a boundary past the gate that is not a gate leaves it unset.
A rejection counts only where `reject.sh` could have made it honestly: the
stage before the reject is `Backlog`, `Todo` or `Approve`, or fleetd's last
position for the ticket is before the gate. `reject.sh` passes the stage it
read before `flow.sh human-reject` with `--stage`, and the decision keeps it
in `ext.stage`. A decision without it (an older `reject.sh`) and the
manifest path use the manifest's stage now, which must be `Todo`; see the
known limits. Any other one
resets nothing: a `reject-not-counted` note and one notice. A rejection
while a worker runs resets nothing either: `reject.sh` says so in one line
when the facts file shows a running worker, and fleetd sends one notice.

**A restart.** Releases and resets replay from their notes. Each ticket's
`reap_seq` is its latest `reap-mark` note after its latest `phase-spawn`
record, else the ledger's highest seq at the first read; a person decision
above it is judged at the first release step. A decision made since the
latest spawn of a ticket with no such `reap-mark` (fleetd stopped while a
worker ran) is not counted: an `approval-not-watched` note and one notice
ask the person to run the script again. A release or reset that was
counted but whose note was not yet appended when fleetd stopped is not
applied after the restart (the stricter result); the person runs the
script again. A rebuild anchors `reap_seq` on `phase-spawn` records only:
an aux worker's bracket after the last phase spawn is not replayed, so a
decision made during it is judged against the phase worker's reap.

**The approval's plan (4.4b).** At a spawn past the gate, while fleetd's
rule still gives policy, fleetd moves a policy approval's content id to
the plan as it is now and writes the facts file before the worker is
forked (`prepare_spawn`), so the worker's gate never reads an older id.
`gate-check.sh --mode implement` computes the plan's current `plan-v1` id
(`terminal_decision.py plan-id`) for a policy approval; a different id, no
recorded id, or no id computed now refuses with `CONTROL_APPROVAL_STALE`
(fail closed; the cases are listed under the known limits). The gate
passes the plan it resolved itself (`lib/plan-binding.sh`) to the helper,
and the id is computed without a display, so a plan over the 256 KiB
display limit has one. fleetd's rule at the spawn reads the open bullet count from
`notes.md`, as the drain's `plan-changed` check does. A person's approval
keeps the bash plan binding.

**Health.** `question_unmatched` (open keys no bullet matched at the last
boundary; no note, no notice), `questions_open`, `released_ledger`,
`released_manifest`, `manifest_releases`, `class_reset`,
`approval_during_run`, `reject_not_counted`, `gate_unreleased_hold`,
`release_errors`, `release_given_up` (a decision whose judging raised
`JUDGE_TRIES` times, 5: one notice and one log line, and this process does
not judge it again, so it releases nothing and resets nothing),
`release_prefix_shared`.

## The control hold and contradictions (slice 4c)

fleet-controller 0.113.0 with ticket-auto-pipeline 0.210.0, setting on
only (tasks 4.2, 4.3; design D6 with revisions 8 and 9).

A *contradiction* is worker-written text that is looser than what fleetd
recorded. fleetd never takes the looser value: its own fact still decides.
A contradiction gives one note (`fact-contradiction`), one notice and, by
the rules below, a short pause of the ticket (the *control hold*).

**The four timed codes.** A fifth code, `DIRECTIVE_CHANGED` (slice 6b),
is a person code: it is no contradiction, has no flood budget and no
note or notice of its own, and its pause ends only by
`release(tid, code)`, never by the timer.

| Code | Found when | Pauses in |
|---|---|---|
| `MODE_LOOSENED` | a `META\|autonomy` line looser than the control mode, inside a watched bracket | every mode |
| `GATE_LINE_FORGED` | a `GATE\|gate\|done`, `GATE\|reapprove\|done` or `GATE\|reconcile\|done\|clean…` line inside a watched bracket whose step may not write it (the dispatch table allows only `STEP_3_5` to write the reconcile line, and no step the other two) | every mode |
| `PR_UNKNOWN` | fleetd's own GitHub read of a candidate pull request shows a head that is neither the `branch` fact nor the integration branch, a fork, or a base that is neither recorded branch (slice 5's `PR_BASE_MISMATCH` is recorded as `PR_UNKNOWN`, with the same evidence, only when the branch record has a base or an integration branch and the read gave a base; its notice says the base, not the head, is not the ticket's) | every mode; the merge is blocked in every case (slice 5) |
| `CLASS_LOOSENED` | a `## Complexity` value looser than the control class, first seen at the reap of a watched bracket whose step is not `STEP_1`, when it was not looser at that bracket's spawn | `semi-auto` and `manual` only; in `auto` a note and a notice, no pause |

An unknown mode counts as the strictest, so it pauses a class code.

**Watched brackets.** A bracket is the time from a spawn to its reap. It
is *watched* only when this fleetd process spawned the worker itself and
reaps it itself, also when it puts the reap off (a log hold or a control
hold). At the spawn fleetd counts the log's lines (offset) and stores the
sha256 of those lines, in one pass; only lines that end in a newline
count. At the reap it hashes the same lines again and checks only the
lines after the offset. Results:

- The hash differs, or the log is now shorter: the bracket is unwatched.
  One `log-rewritten` note and one notice, no pause.
- The read is refused at the reap: the same note and notice, with state
  `refused`. The ticket is already held by `LOG_UNREADABLE`.
- Offset 0 (the read at the spawn was refused, or the log was empty) is
  never a bracket: unwatched.
- An adopted worker, a restored one, or a reap read back from an exit
  record after a restart: unwatched. fleetd was not running for part of
  the time, and a person's honest run may have written lines then.

An unwatched bracket gives one `unwatched-lines` note with the evidence
keys a watched bracket would have reported (`why`: `adopted`,
`not-spawned-here`, `no-offset`, `log-rewritten`), shown as a count on
`GET /health`. No notice, no pause. Which lines it covers:

- a log rewritten or shortened (`log-rewritten`): the lines after the
  spawn offset, as read (a shorter log: every line);
- any other unwatched bracket: the lines after the worker's spawn
  position, from the child entry of this process or, after a restart, from
  the hold file, which keeps the line count of each ticket's latest phase
  spawn (`spawns`, with the spawn time, step and sub-step). That row is
  used only for a worker of the same generation and, when the reaped
  entry names it, the same step and sub-step: every phase worker of one
  dispatch shares a generation, so an earlier worker's row is not a later
  one's. Rows are kept for the 2,000 latest spawns, written at the next
  pass, and dropped at the ticket's terminal reap. The hash is not
  compared there: it is a scope, not a check;
- no spawn position known (a worker spawned before this version, or a lost
  hold file): the note gives the `count` only and lists no key, because
  the lines may be anyone's (fleetd's own `STEP_2_5` gate lines, a
  person's run).

The bracket checks run at the release step that follows the reap, in two
halves:

- The gate and mode half runs as soon as the control mode is known, also
  when the release step's ledger read failed.
- The class half (and the class check of a spawn) waits for a release step
  of the same ticket whose ledger read was good, so a person's class reset
  is taken in first. A release step of one ticket runs only that ticket's
  waiting class checks; another ticket's waiting check first gets its own
  release step (its manifest path), and only while no worker of it runs.
- At most 256 checks wait. Past that the oldest is dropped: one stderr
  line, one notice in fleetd's own `fleetd-control-facts` thread (a
  ledger problem of the whole fleet, not of the ticket whose check was
  dropped), and the count `pending_dropped` on `GET /health`
  (`control_facts.holds.brackets`).

**Keys and evidence.** Each contradiction has a key: the sha256 of its
evidence, per ticket and code. A key already recorded is not new, so one
line in the log is one event, however many times it is read or how many
timestamps a copy carries. The evidence holds no free text:
`MODE_LOOSENED` the looser mode value; `GATE_LINE_FORGED` the phase, step
and status of the line and the bracket's step; `PR_UNKNOWN` the
repository, number and the head fleetd read; `CLASS_LOOSENED` the
normalised class value.

**Flood limit.**

- At most 5 new keys per ticket, per code, in a sliding hour get their own
  note, notice and pause.
- Past that, a new key is counted. Once an hour per code a summary note
  (`fact-contradiction-summary`, the count and at most 100 key hashes),
  and at most one summary notice per ticket per hour. A counted key does
  not pause the ticket. The control fact and the `PR_UNKNOWN` merge block
  apply to every key, counted or not.
- A ticket keeps at most 500 keys per code. A key past that is refused
  and counted (never the oldest dropped, so a flood cannot make an old key
  new again). The cap is per code so that a flood of one code (many
  `PR_UNKNOWN` pairs) does not silence a later mode or class find. It is
  never reset, also not at a new epoch: a kept key is never new again
  (design D6).
- The hold file is at most 8 MiB. When a write would pass that, it is
  trimmed in one step, each item sized once: first the unpaused tickets
  touched longest ago; then the stored keys of paused tickets (oldest
  first, and their summary hashes; every pause and the key it names stay,
  counted as `keys_trimmed` on `GET /health`; a trimmed key can be new
  again, which costs a note, a notice and perhaps one more pause); then
  spawn positions, oldest spawn first. The put-off jobs are never trimmed.
  A state that still does not fit is not written: the previous file stays
  (`write_refused` on `GET /health`, one stderr line), so fleetd never
  writes a file its next start would refuse as too large and lose every
  pause with. At most 2,000 tickets are read from the file at start
  (paused ones first, counting only a pause that passes the load's
  checks, then the most recently touched, a time in the future counting
  as none); the rest are counted (`tickets_refused` on `GET /health`) and
  left out, so a planted file of many small tickets cannot make fleetd's
  start slow.
- The file is written only when the state changed, and at most once a
  cycle (the hold pass): a key that sets or restarts a pause, and a
  put-off job, are written at once; every other change (a counted or known
  key, a spawn position) at the next pass. A crash before that pass loses
  only those: a key can be new again, a bracket's spawn position is
  unknown.

**The pause.** A pause ends at the first pass at least
`FLEET_CONTROL_HOLD_PAUSE_SECS` (default 300, 1 to 86400) after it was
set. A new key during a pause starts the timer again, but never past twice
the setting from when the pause was set. A new key at or after the pause's
end, before a pass released the ticket, starts a new pause. No person is
needed: the ticket goes on by itself with fleetd's facts.

| Pause | Bound | Person needed |
|---|---|---|
| contradiction | one `FLEET_CONTROL_HOLD_PAUSE_SECS` per new key, at most twice it per pause | no |
| `rule-mismatch` | as the existing gate hold | yes, as any gate hold for a person (a code fault) |
| `DIRECTIVE_CHANGED` (loosening only; slice 6) | until confirmed | yes |

**Where the hold is checked.** fleetd keeps holds in
`<control root>/control-holds.json` (kind `control-hold`, mode 0600) and
checks them at five points:

1. the queue pass: a held ticket is not dispatched, and its queue entry
   stays;
2. a reap: a reap of a ticket held already (by an earlier key) puts off
   its terminal check, its next step and every post-dispatch item of that
   step (the flow trigger, the merge). A reap that would go on to a next
   step (a log that is not terminal, not exit 127, the circuit breaker not
   tripped) also runs the release step itself, right after the worker
   leaves the child table, so a contradiction in that worker's own bracket
   holds this reap's next step and post-dispatch items too. A terminal
   reap, an exit 127 and a reap under a tripped breaker are not held by
   their own bracket: they start no next step, so there is nothing to put
   off; their bracket is still checked at the next release step and its
   contradiction recorded (note, notice, pause of the ticket). The exit
   record's action is `control-held: <code>` (not `held:`, so the log hold
   never takes it as its own);
3. `_act_on_next_step_locked`: the decision is put off as it is, and
   acted on when the pause ends, also for a queued ticket (its queue
   entry waits for the job; review of #1004, R3-1);
4. `_dispatch_step_locked`, right after the release step (the release
   step runs the bracket checks, so a contradiction found there stops the
   very next spawn); the step is put off as it is (a queued ticket keeps
   its queue entry instead);
5. the hold reconcile pass: a held ticket is skipped;
6. the deferred merge retry (slice 5): a held ticket is busy, and its
   merge waits for the pause to end;
7. the log hold's replay of a put-off reap or reconcile: when the ticket
   is under a control hold then, the job goes to the control hold.

A hold does not stop a worker that is running.

**Put-off jobs.** A job put off by a hold is kept in memory and in the
hold file (`deferred`). Every pass takes up the job of each ticket that is
not paused: a pause that ended, a job read back after a restart whose
ticket has no pause, a job whose resume failed and is due again. Each job
is taken up on its own, so one that raises does not stop the others.

- One job per ticket. The first job put off wins, except that a reconcile
  job is replaced by a more exact one (a reap, a replay, a decision, a
  step), so a reconcile handed over from the log hold does not discard a
  later reap.
- While a ticket has a job, its queue entry waits in the queue pass: a
  queue dispatch before the job ran would let the job later replay an
  older step over a ticket that moved on. When the job then starts a
  worker, a queue entry added meanwhile is spent; this is decided after
  the off-lock drain, so a step reached through an off-lock item (a
  `flow_trigger`, the merge) counts too (R3-3). The hold reconcile pass
  and the log hold's resume treat a ticket with a job as busy: the
  first skips its row, the second hands its own job to the control hold
  (which keeps its job unless that is a reconcile).
- An in-process reap runs its terminal check and next step. Its bracket
  check ran at the reap and is not run again, also when the job goes to
  the log hold first. A reap job is dropped (exit record `skipped: stale
  (…)`) when a later generation of the ticket was reaped since, or when
  the stored position is no longer the reaped worker's step and sub-step:
  the ticket was dispatched on, and the reap would take it back.
- A put-off decision is acted on as the reap that made it would have: a
  terminal decision runs `finalize_terminal` and the terminal fact once,
  a hold decision creates its hold row, an advance dispatches its step. A
  put-off step is dispatched. A terminal decision finalized once is not
  kept for a retry when what follows it raises. Both are kept in memory;
  the hold file keeps them as reconcile jobs, which is what they are
  after a restart. So after a restart a put-off terminal decision reads
  back as a reconcile: the ticket is queued at its stored position (the
  step whose reap made the decision) and that step runs again; its next
  reap makes the terminal decision again. A put-off retry of a failed
  step likewise runs the failed step again. This is a known limit: the
  file keeps no decision.
- A reap read back from the file after a restart only notices; no phase
  advance from a stored job (the log hold's rule).
- A reconcile job, and the reconcile of a replay, queue the ticket
  directly, to resume at its stored position. They do not go through
  `fleet-reconcile.sh`, whose restart cap (`FLEET_MAX_RESTARTS`, default
  2) a pause must not spend: two pauses must not dead-letter a ticket. A
  log the reconcile would not resume (gate-stopped, gate-held, unreadable)
  still goes to the scoped reconcile, which leaves it alone (and notifies)
  without spending a restart. A stopped ticket is left alone. The direct
  queue entry does not ask `fleet_can_restart`: `FLEET_AUTO_RESTART` is
  about restarts after a failure, and a pause that ended is not one; the
  flow.sh mutex is held only for one transition and the worker's own
  flow.sh calls wait on it; a person's run of the ticket is caught by the
  queue pass's dual-invocation check (`_foreign_run_for_tid`), which
  leaves the entry in place.
- A job whose own release step finds a new hold stays put off (a decision
  or step: as the job that new hold puts off).
- A job whose ticket has a live worker is dropped (that worker's reap
  decides); a job whose log is now unreadable goes to the log hold.
- A resume that raises keeps its job: it is tried at the next passes, 3
  times in all, then every 10 minutes (`log_hold.REPLAY_RETRY_SECS`), with
  one stderr line and one notice. `GET /health` lists the ticket under
  `resume_failed`. A fleetd restart reconciles the ticket.

**Not contradictions** (no pause):

- `unwatched-lines`: the lines of an unwatched bracket (above).
- Aux brackets (inspector, prescan) are not checked. Under the setting a
  gate or mode line written there decides nothing. A detection gap.
- A line written after a reap by a process that outlived the worker,
  before the next spawn, is outside every bracket and is not checked. A
  looser class it writes is a `class-loosen-seen` note. A detection gap.
- `class-loosen-seen`: a looser `## Complexity` seen anywhere else (a
  `STEP_1` bracket, an unwatched bracket, between brackets, already looser
  at the spawn, or a watched reap whose class at the spawn could not be
  read: `where` `spawn-unknown`, since "first seen in this bracket" cannot
  be told). One note and one notice per value and epoch, every mode. A
  `CLASS_LOOSENED` value counts as seen in its epoch too, also after a
  restart, so it gives no second notice at the next spawn. The class fact
  does not change; a person's `/ticket-reject` lowers it.
- `PR_UNVERIFIED`: a pull request fleetd could not read. A merge skip, not
  a note per try; counted on `GET /health`.
- A question key with no matching bullet: the `question_unmatched` count
  on `GET /health` (slice 4b). There is no question contradiction.

**What stays forgeable.** fleetd and its workers are one Linux user.

- A worker that stops fleetd makes its bracket unwatched: its forged lines
  then give a note, not a pause. The lines decide nothing under the
  setting; only the detection is lost.
- A worker that rewrites or shortens the log, or makes it unreadable at
  the reap, gives a `log-rewritten` note and notice, not a pause (design
  revision 9). No fact loosens.
- A worker can write the hold file, the ledger and the facts file.
  fleetd reads the hold file only at its start, so an edit counts after a
  restart: a removed hold ends a pause early and changes no fact.
- A worker can make `gh` lie (same user, same `gh` settings and token).
- A worker can cause pauses on purpose. Each is bounded, and past 5 keys
  an hour per code it causes none.
- A gate key lives for the ticket's whole life: its evidence has no
  message and no time, and keys are never cleared, also not at a new
  epoch. So a worker that writes the same forged gate line (same phase,
  step and status) in a later bracket of the same step is KNOWN: no
  note, no notice and no pause the second time. The line decides nothing
  under the setting; only the second detection is lost.
- A worker can write the spawn positions in the hold file (where the file
  is in a directory it can write): an unwatched bracket's note then covers
  other lines. It is a note's scope, not a decision.
- A worker can write valid-looking pauses and spawn rows (with an `at` up
  to a minute ahead) into the hold file. The load ranks those first and
  the trimming drops older rows before them, so they can push real
  pauses and spawn positions out: the same as deleting them, which a
  worker can do anyway.

**A person's run on a ticket fleetd runs.** A person's `/ticket-auto`,
`/ticket-appraise` or other pipeline skill on a ticket that fleetd is
running is not supported. Its gate or mode lines inside a watched bracket
pause the ticket once per key (300 s by default, no person needed).
fleetd does not refuse such a run.

**Health and the dashboard.** `GET /health` `control_facts.holds`:
`held` (per paused ticket: `tid`, `code`, `key` (12 characters), `person`,
`since`, `until`, `remaining_secs`), `tickets`, `keys`, `counted`,
`refused`, `tickets_refused`, `keys_trimmed`, `write_refused`,
`pause_secs`, `state_file`,
`unwatched_lines`, `brackets` (the bracket counts, among them
`pending_dropped`, `pr_unknown_new`, `pr_unknown_counted` and the other
`pr_unknown_<status>` counts), `deferred` (tickets with a put-off job) and
`resume_failed` (tickets whose put-off job failed 3 times and is tried
every 10 minutes). The status file `control-facts-status.json` gains
`control_holds` (at most 20 entries: `tid`, `code`, `remaining_secs`) and
`control_holds_total`; it is written only when its text changed. The dashboard, the report and the monitor log show
one line: "Control hold: N ticket(s) paused by a control hold: TID (CODE,
Ns left), …". Slack gets one notice per new key, with fixed text and no
log content.

## The directive as a fact (slice 6a)

Slice 6a records the directive; nothing decides from it yet. Design D8.

**The fetch.** fleetd runs the pipeline's `lib/directive-fetch.sh <TID>`
through the `directive-fetch` helper row (`fleetd/helpers.tsv`, control,
tracker group; `facts.read_directive`), as an argument list with no shell.
The script fetches the ticket once (`get_issue`, which also returns the
parent's identifier and description), checks the parent's `## Branch
Directive` block with `branch-directive-check.sh`, and prints eight
`NAME=value` lines: `DIRECTIVE_FETCH` (`ok`, `absent`, `no-parent`,
`malformed`, `failed`), `DIRECTIVE_EPIC`, and the fields `DIRECTIVE_BRANCH`,
`DIRECTIVE_MERGE_POLICY`, `DIRECTIVE_UAT_POLICY` (an absent `UAT Policy` is
printed as `per-ticket`), `DIRECTIVE_BASE`, `DIRECTIVE_SYNC_POLICY`,
`DIRECTIVE_SCHEMA_VERSION` (since slice 6b a ninth line,
`DIRECTIVE_BLOCK_SHA256`, the sha256 of a malformed block). fleetd reads
them with its own parser
(`facts.parse_directive`): only these names, one printable word each, each
field checked again against the directive's own rules. Nothing is sourced
or evaluated. Output that does not read cleanly is `failed`; a field that
fails its rule makes the answer `malformed`.

**When.**

- The first dispatch of each child: always.
- A later boundary (fleetd's start, a reap): when the last check of the
  child's epic is older than `FLEET_DIRECTIVE_CHECK_SECS` (default 300; a
  smaller number reads as 30, a larger one as 86400, and anything that is
  not plain ASCII digits, a negative number included, as the default
  300). Before the epic is known, the interval counts per ticket.
- fleetd's merge step (`run_auto_merge`, `orchestration.directive_before_merge`):
  synchronously, at most 30 seconds, unless the ticket or its epic was
  checked within `FLEET_DIRECTIVE_CHECK_SECS` (a failed check included).
  The worst case is one fetch of up to 30 seconds per ticket per check
  interval at merge, on fleetd's main loop. The call takes `force=True`,
  which slice 6b uses for a fresh fetch.

A boundary's fetch runs after the drain pass's appends, outside the drain
lock. The pull-request reads and the directive fetches of one pass share
one 30-second budget (one deadline; the fetches get what the reads left),
so the read lock is held at most 30 seconds; a fetch that does not fit is
dropped and the next boundary plans it again. The check times of tickets
no longer active, and of epics no active ticket links, are dropped at each
pass.
The check times are kept in memory only: after a restart, every ticket's
start fetches.

**What is recorded.**

- An `epic-directive` note (ext `epic`, `ticket`, `generation`, `present`,
  `fields`, `extra`, `sha256`, `source`, and `previous` on a change) at the
  epic's first sight (`source: first-sight`). `fields` are the three hashed
  fields of AC 9.4 (`branch`, `merge_policy`, `uat_policy`); `extra` keeps
  `base`, `sync_policy` and `schema_version`, not hashed. `sha256` is the
  hash of `present` and the three fields. An epic with no directive block
  is recorded too (`present: false`, the defaults).
- A later fetch whose hash differs from the epic's latest record writes one
  more note (`source: changed`, `previous` = the latest record's hash) and
  one log line, `directive of epic <E> changed (<old> to <new>, seen for
  <tid>); recorded only`. There is no hold and no notice: loosening,
  tightening and the `DIRECTIVE_CHANGED` hold are slice 6b. The epic's fact
  keeps its first-seen fields.
- A `ticket-fact` note with fact `directive` and value `{"epic": "<E>"}`
  names the child's epic, once per epoch (`source: first-sight`, the only
  source the reader takes for this fact). It does not make an epoch
  "watched" (a later start still takes a baseline).
- A fetch that names another epic than the ticket's link (the ticket was
  re-parented) records nothing for the new epic: no `epic-directive` note,
  no link, no facts-file change. The ticket keeps its old epic's link and
  values for the epoch (design revision 13, owner decision 3). It is
  counted in `directive_parent_changed` and logged once per ticket and
  epoch; the note and the notice are slice 6b.
- `no-parent`, `malformed` and `failed` record nothing. The fields already
  recorded stand.

**The facts file.** `CONTROL_DIRECTIVE_STATE` is:

- `verified` (slice 6b) when the child's epic has an effective record
  (which does not mean a person confirmed it:
  `CONTROL_DIRECTIVE_CONFIRMED` says that), with `CONTROL_MERGE_POLICY`,
  `CONTROL_UAT_POLICY` and `CONTROL_INTEGRATION_BRANCH` (the directive's
  `Branch`) from that record;
- `unverified` with empty values when the child's epic has a recorded
  directive but no effective record (a slice 6a first sight, which was
  not compared with the epic manifest, or an epic past the memory limit),
  or when slice 6b's first-sight compare could not read the epic manifest
  and no person confirmed a change since;
- `unverified` with empty values when the first fetch failed or was
  malformed and nothing is recorded (F6: no hold; the child goes on with
  today's values, and a malformed block gate-stops as today with
  `BRANCH_DIRECTIVE_INVALID`); the next good fetch is the first sight;
- `none` otherwise (no fetch yet, no parent, or a parent with no
  directive).

Since slice 6b `branch-resolve.sh` and fleetd's merge read these values,
only when `verified` (see "The directive hold and the confirm (slice
6b)"). A fetch whose answer
changes none of the four values does not rewrite the file.

## The directive hold and the confirm (slice 6b)

fleet-controller 0.115.0 with ticket-auto-pipeline 0.212.0, setting on
only (tasks 6.2 to 6.4; design D8 and D9, revision 13). In slice 6b the
directive decides. A change that loosens an epic's Branch Directive holds
the epic's children until a person confirms it or the directive is put
back in the tracker. A change that tightens it takes effect at once. The
merge rule and `branch-resolve.sh` read the directive that fleetd holds.

**The effective record.** For each epic fleetd keeps an *effective*
record: the directive the epic's children run with. The facts file says
`CONTROL_DIRECTIVE_STATE=verified` when the ticket's epic has one. That
does not mean a person saw it: `CONTROL_DIRECTIVE_CONFIRMED=1` says that.
fleetd compares each good fetch with the effective record
(`facts.directive_change_kind`):

| Field | From | To | Kind |
|---|---|---|---|
| Merge Policy | empty (no directive) | `manual` or `on-all-children-done` | tighten |
| Merge Policy | `on-all-children-done` | `manual` | tighten |
| Merge Policy | `manual` | `on-all-children-done` | loosen |
| Merge Policy | any | empty | loosen |
| UAT Policy | `epic` | `per-ticket` | tighten |
| UAT Policy | `per-ticket` | `epic` | loosen |
| Branch | any | any other, empty included | loosen |

- An absent field equals its default: an absent `UAT Policy` is
  `per-ticket`. A value fleetd does not know, or a record of a bad shape,
  counts as a loosening.
- A change with one loosening field is a loosening. A directive added to
  an epic after its children were seen (Branch from empty to a value) is a
  loosening, so it holds them. The hold notice says so.
- `same` means the three hashed fields are equal. `Base`, `Sync Policy` and
  `Schema-Version` are not compared.

**First sight.** fleetd compares the first good fetch of an epic (`ok` or
`absent`) with the epic manifest,
`$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json`. That is
the file the flag-off path reads. fleetd reads it itself through the
hardened reader (a regular file, no link, at most 64 KiB;
`facts.read_epic_manifest`). A manifest that is missing, unreadable or
invalid reads as no directive.

- The fetch is equal to the manifest or stricter: the fetch becomes the
  effective record. The `epic-directive` first-sight note carries
  `compared` (`same` or `tighten`).
- The fetch is looser: the manifest's record becomes the effective record
  (a `directive-effective` note with `how: manifest`), and the fetch opens
  a change episode, so the children are held.
- fleetd could not read the manifest: the first-sight note also carries
  `manifest` (`missing`, `unreadable` or `invalid`). The epic then reads
  `unverified` (no control values; the readers use today's values) until a
  person confirms a change. The episode and the hold work as above. So an
  epic with no manifest and no directive is `unverified`, and its readers
  get today's values, which are the same.
- A slice 6a first sight (a note without `compared`) makes nothing
  effective. fleetd compares that epic with its manifest at its next good
  fetch.
- A failed or malformed first fetch stays `unverified` with today's values
  (F6). The next good fetch is the first sight.
- After a start, fleetd fetches and judges nothing until it has read the
  ledger once. The fetches wait in the queue.

**Later fetches** are compared with the effective record:

- **Tighten.** A `changed` note, a `directive-effective` note with `how:
  tightened` and `previous`, and one notice. An open episode ends. fleetd
  writes the facts file of every active child of the epic again. A
  tightening keeps a person's confirm when the new record is not looser
  than the confirmed one, so a confirmed UAT `epic` stays after a Merge
  Policy tightening.
- **Same while an episode is open.** The directive was put back in the
  tracker. The episode ends with one notice, and the children are released
  at the next pass. No person is needed.
- **Loosen.** A `changed` note. When no episode is open, or the open one is
  for another record, this note opens a new episode.

**The change episode.** An episode is the ledger seq of the note that
opened it. fleetd appends one `directive-change` request per episode
(content `directive-v1`, `{epic, directive_sha256}`, valid 30 days). A new
episode supersedes the open request. Before the opening note is appended
(for example while the ledger is in fault), the episode reads `unrecorded`.
The children are held all the same, and the `directive-hold` note waits
until the seq is known.

**The hold.** `DIRECTIVE_CHANGED` is a person code of the control hold
(see "The control hold and contradictions"). It has no timer, no flood
budget and no `fact-contradiction` note. Each control-hold pass,
`_control_hold_directive_step` holds every ticket that is linked to an
epic with an open episode: active tickets by their link; queued tickets,
tickets with a put-off job and tickets with a deferred merge by their
recorded link, else by the epic their dispatch fetch named. The step is
level-triggered: a pause that a lost or edited hold file dropped comes
back at the next pass. fleetd finds children only from its own links,
never from the manifest's `children[]`. A running worker is not stopped:
its next boundary (reap, next step, queue) is held, and fleetd's merge is
skipped (below). The hold file keeps the epic each pause is for (`ref`),
so after a restart fleetd still knows what a held ticket waits for. One
`directive-hold` note is written per epic and episode (at most 50 ticket
ids, and the count).

A pause ends at a pass, and only when fleetd read the ledger and the
ledger is usable now:

- the epic it is for has no open episode, and fleetd had a good fetch of
  that epic in this process (a person's confirm counts as one);
- the ticket is out of scope (not active, queued or waiting) and is stopped
  (a `stopped` terminal, a stop pin, or manifest stage `Canceled` after
  `/ticket-cancel`). A re-queue holds it again at the dispatch wait;
- the ticket's run is done, it is out of scope, and its epic has no open
  episode;
- no epic is known for the pause and the ticket is out of scope.

A held ticket that is no longer active, queued or waiting stays held while
its epic waits. The pause costs nothing.

**The hold's own fetch.** A held ticket reaches no boundary, so each pass
fleetd plans one fetch per `FLEET_DIRECTIVE_CHECK_SECS` for every epic
with an open episode, and for every epic a pause is for that had no good
fetch in this process. It fetches through the linked or held ticket
whose last fetch was handled longest ago. Every handled fetch counts: a
boundary's, a dispatch fetch, this fetch, with any result. So the fetches
go round the epic's tickets: a ticket that was re-parented, or whose
fetch fails, does not block a put-back seen through another one (whole-PR
review of #1014). A put-back, a tightening or a re-parent is seen without
a boundary (`refetches` on `GET /health`).

**The dispatch wait.** A queued ticket whose first directive fetch has not
returned in this fleetd process is not dispatched yet: the entry stays in
the queue and fleetd plans the fetch. This is a deferral, not a hold.

- The answer names an epic with an open episode: the ticket is held.
- Any other answer (no parent, absent, failed, malformed, or an epic with
  no episode): the ticket is dispatched.
- No answer after `DIRECTIVE_WAIT_BOUND_SECS` (60 s): the ticket is
  dispatched with its recorded link, with one log line (`wait_bounded`).
  When that happens before fleetd's first ledger read, the line says "ledger
  not read yet" (`wait_unread`).
- A queued ticket's answer older than `FLEET_DIRECTIVE_CHECK_SECS` is
  fetched again, so a put-back also releases a child that never ran.
- A dispatch answer never moves a held ticket off the epic it is held for
  while that epic waits: a failed, no-parent or other-epic answer keeps
  it. A finished run's link never outranks the tracker's current parent.

**The merge.** `orchestration.directive_before_merge` still fetches first,
so a running child fleetd never fetched is compared before any merge.
Then `directive_merge_skip` asks the recorder: while the ticket's epic
(its pause's epic, else its recorded link) has an open episode, and fleetd
would call `gh pr merge`, the merge is skipped with
`META|pr-auto-merge|skip|DIRECTIVE_CHANGED: epic E's Branch Directive
changed (episode N) and waits for a person …`. A merge the worker already
made is still recorded. The skip is a deferral, like `PR_UNVERIFIED`
(slice 5):

- the deferred merge stays and is busy while the hold stands;
- under a person pause it is not tried, does not age and is never given
  up. The first try after the pause ends starts the wait again;
- at 24 hours fleetd asks the recorder again. While the change still waits,
  the merge is never given up: the wait starts again, and one notice per
  epic and episode (for all of its deferred children) names the confirm
  command or a put-back, never a merge step. When the change is settled,
  the merge is tried in the same pass;
- after a restart the rebuild restores the deferral's last code, so a
  deferral rebuilt after a release is tried, not given up.

**The person's step.** The person checks the epic in the tracker, then
runs, in their own terminal:

```
bash <fleet-controller>/bin/fleet-directive-confirm.sh <EPIC> [--reject] [--root LEDGER_DIR | --repos-root DIR]
```

The script runs `python3 <its folder>/../fleetd/terminal_decision.py
directive-change --epic <EPIC> …`. It sources and reads nothing itself.
In order:

1. The terminal check: any of `CLAUDE_CODE_SESSION_ID`,
   `FLEET_WORKER_PID`, `FLEET_GENERATION`, or no terminal: exit 4, nothing
   read.
2. The ledger directory. None (the setting off): exit 1, `CODE=NO_LEDGER`
   and one stderr line. A link or a file: `CODE=LEDGER_ROOT_REFUSED`. A
   ledger that cannot be read: `CODE=LEDGER_UNAVAILABLE`, "repair the
   ledger, then run this again".
3. The epic's directive notes, read without the lock by fleetd's own rule
   (`facts.directive_entry_from_records`). No open episode: exit 3,
   `TERMINAL_DECISION=none`. But when fleetd's hold file shows a child held
   for this epic, the opening note is not in the ledger yet: exit 1,
   `CODE=EPISODE_NOT_RECORDED`, "try again in a minute".
4. What is shown: the old (effective) and new Branch, Merge Policy and UAT
   Policy, with a `(loosens)` mark; Base and Sync Policy, marked `(not
   compared)`; the episode and when fleetd saw it; the held children from
   `control-holds.json` (read only, best effort). The command does not read
   the tracker, and says so.
5. The person types the first 12 characters of the new record's sha256.
   `--reject` asks for the same token, so a reject is bound to what was
   shown. Another answer: exit 6, `CODE=NOT_CONFIRMED`.
6. The request and the decision (type `directive-change`; `ext`:
   `episode`, `to`, `from`, `request_by: terminal`) are written under one
   hold of the ledger lock. The ledger is read again just before: a record
   or episode that changed since it was shown writes nothing, exit 1,
   `CODE=DIRECTIVE_CHANGED_AGAIN`. Another refusal of the rule layer is
   exit 1 with its own `CODE`.
7. Exit 0: `TERMINAL_DECISION=recorded`, `ANSWER=confirm|reject`,
   `EPISODE=<n>`. When the switch file names no live fleetd, it says
   "nothing is released until it runs".

Exit codes: 0 recorded, 1 failed (a `CODE` line), 2 usage, 3 nothing to
confirm, 4 not a person at a terminal, 6 not confirmed. fleetd never runs
the script; a person does.

**fleetd takes up the decision.** At each control-hold pass, after the
first ledger read and while the ledger is usable, fleetd looks up a
decision for each epic whose episode has a seq (never `unrecorded`). It
opens one ledger reader per pass, and only when the ledger grew past its
own appends or the episodes changed. `find_decision` gives the latest
confirm, then the latest reject. A decision counts only when it came from
the terminal channel, its seq is above the episode's, and its
`ext.episode` is the episode. A confirm of an earlier episode, even of the
same fields, does not count.

- **Confirm.** fleetd writes a `directive-effective` note with `how:
  confirmed`, `episode`, `decision_seq` and `previous`. The episode ends,
  and the facts files of the active children are written again with
  `CONTROL_DIRECTIVE_CONFIRMED=1`. One log line and one notice. The same
  pass releases the children; the put-off jobs then run, and a deferred
  merge is tried. fleetd writes this note once and never derives it again
  from the decisions.
- **Reject.** One notice and one log line per epic, episode and decision
  in this process. The hold stays. A later confirm of the same episode
  releases, and so does a put-back.

**The branch record after a confirm.** When the confirmed record is
present and its Branch changed, fleetd replaces the `branch` record of
each ticket whose link names the epic and whose current epoch has a
branch record, done epochs and held children after a restart included.
The new record is `{ticket: <old ticket branch>, base: <new Branch>,
integration: <new Branch>}`, in a `ticket-fact` note with `source:
confirmed` and `decision_seq`. The old record is kept as a changed record
(at most 8), so a pull request on the old base reads `PR_BRANCH_CHANGED`
and waits for a person. The ticket's `PR_BRANCH_CHANGED` and `PR_UNKNOWN`
entries are read again within slice 4a's budgets. A record is left alone
(counted as `branch_skipped`) when the ticket's current parent is another
epic, when its integration branch is not the old Branch (a child run with
`--branch`), or when its run is done and fleetd recorded its merge. A
`confirmed` branch note waits until the `directive-effective` note with
the same `decision_seq` is applied, live and at a rebuild (at most 256
decisions wait). fleetd queues the branch notes before the effective
note, so after a crash between the two appends the confirm is taken up
again, the replacement is not repeated, and a put-back that came first
keeps the old record. A waiting note is applied only while its ticket's
parent is not another epic, so a move fetched between the crash and the
retake keeps the old record too. The "done and merged" skip is checked
when the note is queued only, not again when it is applied, since it
reads fleetd's lines that are not in the ledger yet.

**The bash readers.** `control_facts_load` checks the six directive
values: the state (`verified`, `unverified`, `none`), the Merge Policy
(empty, `manual`, `on-all-children-done`), the UAT policy (empty,
`per-ticket`, `epic`), the integration branch (empty or the directive's
branch rule), confirmed (`0` or `1`), and the epic (a ticket id, needed
when `verified`). One bad value empties all six and makes the state
`none`. A state other than `verified` carries no values. It is never a
refusal, because `approve.sh`, the gates and `detect-resume.sh` read the
same file. `branch-resolve.sh` uses the control values only when the
state is `verified`:

- **Merge Policy** (`resolve_branch_context`, `resolve_merge_policy`,
  `merge_blocked_reason`, and through it `auto-merge.sh`): the stricter of
  the control value and today's (empty < `on-all-children-done` <
  `manual`; today's on a tie, and a value of today's outside the table is
  the strictest) until a person's confirm counts; then the control value,
  empty included (D9).
- **UAT policy** (`resolve_uat_policy`, `uat_decide_trigger --ticket`,
  `pr-review-transition.sh`, `uat-policy-guard.sh`; `branch_cf_uat_policy`
  is the shared call): the stricter (`per-ticket` wins) until a confirm
  counts; then the control value, so a confirmed `epic` wins and the
  children do not park in UAT.
- **Branch** (`resolve_branch_context`; `--branch` stays first): the
  control Branch (empty means the default branch) when a confirm counts or
  `CONTROL_DIRECTIVE_EPIC` is the epic that today's lookup found
  (`epic_ref`); else today's manifest path.
- **A confirm counts** for a ticket when `CONTROL_DIRECTIVE_CONFIRMED=1`
  and the ticket's current epic is empty (the parent was lost) or is
  `CONTROL_DIRECTIVE_EPIC`. In `resolve_branch_context` the current epic
  is `epic_ref`; in `resolve_merge_policy` and `resolve_uat_policy` the
  epic they already resolved; elsewhere `resolve_ticket_epic`, asked only
  when the facts say confirmed.

`unverified`, `none`, a bad value, no facts file, `FLEET_CONTROL_FACTS_DIR`
unset, or no `lib/control-facts.sh` (one stderr line): today's values, the
same bytes as before.

fleetd's own merge reads the same values from its index, never from the
file: `Recorder.merge_facts` carries the directive, and
`gather_merge_inputs` replaces `merge_policy` with
`orchestration.control_merge_policy(today, control, confirmed)`, the twin
of the bash rule. fleetd's integration-branch guard is not taken from the
directive: it uses the control `branch` record, which a confirm replaces.
`table-control.tsv` gains columns 10 to 14 (today's Merge Policy, the
state, the control Merge Policy, confirmed, and the ticket's current epic
against the directive's), read by the bash readers and by fleetd.

**Where fleetd learns the current parent.** `TicketFacts.directive_parent`
is the epic the ticket's latest directive fetch named, when that is not
the link's epic (`''` for no parent). A fetch that names the link's epic
again (good or malformed) clears it and, when a move stood, writes a
`directive-parent-changed` note with `to_epic` equal to `from_epic`
("back to the link"). The rebuild takes it from those notes, so it ends on
the live parent. `directive_values` writes `CONTROL_DIRECTIVE_CONFIRMED=0` for a
moved ticket, and `merge_facts` carries `parent`, which
`_control_directive_merge` checks again. fleetd has no fetch of its own at
merge time: it uses the last fetch (dispatch, reap, the hold's fetch, the
merge-time fetch of a never-fetched child).

**Malformed after a good fetch** (owner decision 2). No stop and no hold:
the last good fields stand. One `directive-malformed` note and one notice
per epic and fetched text (`fetch_hash`, the sha256 of the block, which
`directive-fetch.sh` now prints as a ninth line, `DIRECTIVE_BLOCK_SHA256`);
at most 6 such notes per epic a day, more counted (`malformed_over`).
`GET /health` shows "epic E: directive unreadable for N hours" while it
stays unreadable. An invalid field value (`Merge Policy: yolo`) is
malformed too, never a hold.

**A changed or lost parent** (owner decision 3, deferred). Each time the
parent fleetd knows changes, fleetd writes a `directive-parent-changed`
note (`ticket`, `from_epic`, `to_epic`, `generation`), so the rebuild's
last note is the live parent. A fetch that names another epic, or none,
is a note with that epic (`to_epic`, `''` for none). A fetch that names
the link's epic again after a move is a note with `to_epic` equal to
`from_epic` (round R3). A move from E-9 to no parent and back to E-9 is
three notes; a move to E-9 and back to the link is two. The same parent
again writes nothing. The notice is sent once per ticket and move in a
process (none for a move back to the link: the ticket is under its own
epic again), and the log line once per ticket and epoch. For a running
ticket the notice says fleetd keeps the old epic's values. For a ticket
that is not active (a precheck: a dispatch fetch, or the hold's fetch)
whose run is unfinished (its epoch has no `done`; a held ticket, say), it
says fleetd keeps the old epic's values for that unfinished run and a new
run is judged by the parent the tracker names then. For one with no
unfinished run (its epoch's `done` is recorded) it says fleetd records the
move and fetches the directive again when a run starts (follow-up FU-N3
and its review). A dispatch
fetch, or the hold's fetch of a ticket that is not active, writes the
same notes when the ticket's facts hold a link (a held ticket that waits
on a put-off job, say): it links nothing, but the live parent and the
rebuilt one agree. The notes have
no cap: there is at most one fetch per ticket per
`FLEET_DIRECTIVE_CHECK_SECS` (plus the forced fetch of an epoch's first
dispatch), and each note needs a change in the tracker; a cap would drop
a note the rebuild needs. The ticket keeps its old epic's link and
values. There is no hold and no confirm per ticket. A confirm of the old
epic does not count for the moved ticket.

**Notices.** A person code sends no notice per child (a stated deviation
from D6's one notice per key). Per epic and episode: one notice when the
hold starts ("DIRECTIVE_CHANGED: epic E's Branch Directive changed (old
to new), which loosens it. N child tickets are held: T1, … (at most 10).
A person confirms in their own terminal: bash
<fleet-controller>/bin/fleet-directive-confirm.sh E. Or put the directive
back in the tracker."), then a reminder every 24 hours, at most 7. After
that only the dashboard and `GET /health` show it. A rejected episode is
reminded within the same cap. All directive notices share a budget of 6
per epic an hour; more are counted (`notices_over`). A start notice the
budget refuses is not marked sent: each later pass tries again, so it
goes out within the hour, once per epic and episode (whole-PR review of
#1014). When the start notice is sent, a `directive-hold-told` note
(`epic`, `episode`) records it. "Sent" means the main loop's
`_notify_control` returned True, which says the notifier started;
`fleet_slack_post`'s exit is not checked, as for the merge give-up
notice. A notice not sent (no `fleet-notify.sh`, an OSError, the helper's
time limit) is tried again at the next passes, at most
`MERGE_NOTICE_TRIES` (3) times while the hold waits, then one stderr line
and no told note (review M1 of #1015). After a restart, an epic whose
hold note is in the ledger but has no told note for the episode gets one
notice "Still held after a fleetd restart: DIRECTIVE_CHANGED: …" in place
of a start notice, under the same budget, and the told note follows its
send (follow-up FU-N1 and its review), so a start notice that waited for
the budget, or was never sent, when fleetd stopped is not lost and a
crash loop does not repeat it. An episode with a told note gets no start
or "still held" notice again; its reminders count from the restart. A
crash between the send and the told note's append sends it once more. A
start notice sent before the episode's seq was known gets its told note
once the seq is. The budget of
6 notices per epic an hour is kept in memory, so it holds within one
process only; across restarts the start and "still held" notices are
bounded by the told note (at most one, worst case two, per epic and
episode). The other notices:
tightening, put-back, malformed, parent change, confirm, reject, the epic
limit, and the deferred merge at 24 hours. Field values in a notice are
checked words only.

**The epic limit.** At `DIRECTIVE_EPICS_LIMIT` (1024) epics in memory,
fleetd drops the epics that have no active, queued, waiting or held
ticket and no open episode, oldest check first (`pruned`). A dropped epic
with an effective record is kept as a tombstone (at most 4096), so an
epic seen again is judged against its last effective record, never
against its manifest. When nothing can be dropped, the new epic is
counted (`epics_over`), one notice is sent per process, and its child
runs with today's values (`unverified`). This is not "fail toward the
hold": a hold on an epic fleetd cannot record has no way out.

**Ledger fault.** A change found while the ledger is in fault still holds
the children (episode `unrecorded`). Nothing is released while the ledger
cannot be read, and the confirm command refuses. The ways out: repair
the ledger, `/ticket-cancel`, or the setting off. Directive notes and
requests wait in memory during a fault, not in the pending file: a
restart drops them, and the next fetch derives them again.

**New notes.** Topics `directive-effective` (`epic`, `present`, `fields`,
`extra`, `sha256`, `how`; `episode` and `decision_seq` with `how:
confirmed`; optional `previous`, `ticket`, `generation`),
`directive-hold` (`epic`, `episode`, `to`, `tickets`, `count`),
`directive-hold-told` (`epic`, `episode`; the episode's start or "still
held" notice was sent),
`directive-malformed` (`epic`, `ticket`, `fetch_hash`, `generation`) and
`directive-parent-changed` (`ticket`, `from_epic`, `to_epic`,
`generation`). The `epic-directive` first-sight note gains the optional
keys `compared` (`same`, `tighten`, `loosen`) and `manifest`. A
`ticket-fact` note with fact `branch` may have `source: confirmed` with
`decision_seq`. Every directive note goes through one rule,
`facts.directive_apply`, live, at the rebuild and in the confirm command.

**Health and the dashboard.** `GET /health` `control_facts.directive`:
`pending` (at most 20 epics, each with `episode` and `age_secs`, counted
from when this process first saw it), `pending_total`, `held` (tickets
under a `DIRECTIVE_CHANGED` pause), `requests`, `malformed` (at most 20:
`epic`, `secs` and the "unreadable for N hours" line), `malformed_total`,
`epics_over`, `pruned`, `notices_over`, `refetches`, `wait_bounded`,
`wait_unread`, `confirmed`, `rejected`, `branch_replaced`,
`branch_skipped`. `control_facts.ledger` gains `directive_fetches_put_back`,
`directive_prechecks`, `directive_first_sight`, `directive_first_looser`,
`directive_tightened`, `directive_loosened`, `directive_put_back`,
`directive_requests`, `directive_holds`, `directive_pending`,
`directive_malformed_noted`, `directive_unreadable`, `directive_notices`,
`directive_notices_over`, `directive_pruned`, `directive_refetches`,
`directive_wait_bounded`, `directive_wait_unread`,
`directive_malformed_over` and `directive_tombs`. The dashboard, the report
and the monitor's "Control hold" line show a directive pause as "TID
(DIRECTIVE_CHANGED, waits for a person: fleet-directive-confirm.sh EPIC)",
or, with the ledger in fault, "TID (DIRECTIVE_CHANGED, ledger fault:
repair it, then confirm: fleet-directive-confirm.sh EPIC)". The epic is
the pause's own (`ref`), else the ticket's link; anything that is not an
issue id prints as `<epic>`. A ticket id or epic may hold `.` (the
recorder's rule, `facts._TICKET`); one that starts with `.`, `_` or `-`
is not shown (follow-up FU-N2).

**How long a hold lasts.** A person pause has no timer. It ends by a
confirm, a put-back (or a tightening), the ticket's stop or cancel, or the
setting off. A timed pause (for example `MODE_LOOSENED`) that starts
while a person pause holds the ticket is kept under it, and a later timed
key restarts it as it would restart a timed pause. A timed key that comes
after the kept pause's own end starts a new one (its `since` is now, so
`PAUSE_BOUND` counts from it; follow-up FU-S1). When the person pause
ends before the timed pause's own end, the ticket stays paused until that
end, and fleetd's log line says so ("stays paused by its timed pause
until …"); otherwise it says the ticket resumes.

**What stays forgeable.** fleetd and its workers are one Linux user.

- Workers have the tracker key, so a worker can edit the epic in the
  tracker. A loosening is held; a tightening or a put-back takes effect at
  once.
- A worker can edit the epic manifest before fleetd's first fetch. The
  compare then accepts a looser tracker value, but never one looser than
  the flag-off path, which reads the same manifest.
- A worker can replace `directive-fetch.sh` in the synced lib so that it
  always prints the old fields, or `malformed`: no hold starts.
  `FLEET_SCRIPT_ROOT` makes this harder (a layout step only).
- A worker can run the confirm command in its own pseudo-terminal with the
  three names unset.
- A worker can write the facts file. `CONTROL_DIRECTIVE_CONFIRMED=1`
  loosens every bash reader above (`control-trust-debt.md`, section 5).
- A worker can write the hold file and the ledger. The level step creates
  a removed pause again at the next pass, but a forged `directive-effective`
  note with `how: confirmed` is believed at the next start: its
  `decision_seq` is not checked against a decision.
- `Base` and `Sync Policy` are not compared, so a change of them is not
  seen.
- A worker can re-parent its ticket: one notice, and the old epic's values
  stay for its running epoch.
- The PR-review agent can still merge with its own merge tool (until
  Phase 13).

## approve.sh and the switch file

With the setting on, fleetd writes `<control root>/control-facts.on`
(state-file kind `facts-switch`): `FLEETD_PID=<pid>` and
`FLEETD_START=<start time from /proc>`. It removes the file at stop, only
when the file still names it.

A person's `approve.sh` finds the control root as fleetd does when it runs
from `REPOS_ROOT`: `FLEET_CONTROL_STATE_DIR` (absolute), else
`FLEET_STATE_DIR`, else `FLEETD_WORKSPACE`, else `REPOS_ROOT`
(`control_facts_control_root`; Python `terminal_decision.state_dir`; held
equal by `fleetd/tests/test_facts_consumers.py`). It stats the switch file
once. It acts only when the file names a live process whose command line
holds `fleetd/__main__.py` and whose start time matches; a file left by a
stopped fleetd changes nothing.

The command line of a fleetd started as `python -m fleet-controller.fleetd`
(or by a relative path) does not hold that text. Its switch file would read
as left by a stopped fleetd: `approve.sh` and `reject.sh` would make no
running-worker check and record no decision in the ledger, and
`fleet-directive-confirm.sh` would say fleetd is not running. So with the
setting on fleetd reads its own command line at start, as those scripts
read it (`/proc/self/cmdline`), and refuses to start when the text is not
in it or the line cannot be read: one stderr line,
`CONTROL_FACTS_START_NOT_SEEN`, exit 1
(`control_facts_flag.refusals`; `fleet-env-check.sh` is another process
and does not check this). Start fleetd through `bin/fleetd-start.sh`
(`docs/process-supervision.md`).

With a live switch:

- **A worker is running** (`CONTROL_WORKER_RUNNING=1`), checked before the
  question and again after the answer: exit 21, one stderr line, nothing
  recorded. Run it again after the worker finishes. (Not 9: flow.sh's
  generation-fence exit 9 passes through approve.sh.)
- **Before the plan is shown**, `fleetd/terminal_decision.py plan-id`
  (found with `plugin_root fleet-controller`) prints the plan's `plan-v1`
  id.
- **After a fresh approval**, with a ledger directory: `approve.sh` runs
  `terminal_decision.py plan-approval --expect-content-id <that id>` on the
  plan it bound. A plan whose id differs now records nothing
  (`CODE=PLAN_CHANGED`); an id that could not be taken before the plan was
  shown records nothing either (`PLAN_ID_UNKNOWN`). It prints
  `control_decision=recorded` or `control_decision=failed` (one stderr line).
  The approval in the manifest and the exit code do not depend on it.

The env-check row `CONTROL_FACTS_LEDGER_PATH` (setting on) warns when a
shell that holds only `REPOS_ROOT` would find another control root than
fleetd's, and names the setting to export.

## With the setting off

Nothing above happens: fleetd loads no ledger module, starts no thread,
writes no file and sets no `FLEET_CONTROL_FACTS_DIR`; `GET /health` has no
`control_facts` key. The slice-0 frozen tests pass unchanged. Code that
changed and is not reached with the setting off:

- `supervisor.py`: the hooks at the boundaries above return at once
  (`self._facts` is None); `_control_facts_home_lib_check` keeps the health
  key it set (flag on only).
- `content_id.py`: with `display=False` an openspec plan is read up to
  16 MiB in total instead of the 256 KiB display limit (only `facts.py`
  calls it so); with a display nothing changed.
- `store.py`: two new read methods, `worker_generation_seen` and `latest_worker_generation`.
- `control_state.py` and `state_files.tsv`: the kind `facts-status`.
- `fleet-dashboard.sh`: the "Control facts" line, printed only when the
  status file exists and names the live fleetd.

Slice 7 adds, with the setting off:

- `control_lines.note` is called after fleetd writes one of the lines above
  and does nothing; `control_lines.lines` returns None, so every reader
  takes its old path.
- `orchestration._append`, `gate_hold._append` and the supervisor's
  `_append_pipeline_log_line` now return True when the line was written
  (before: None). No caller used the old value.
- `resolve_loop_counters` takes a `noted_lines` argument. The supervisor
  passes None, and the counters are as before.
- `gate_hold.py` builds the `LINEAR_FETCH_FAILED` stop text in a variable;
  the line is the same.

Slice 3, with the setting off:

- `approve.sh` sources `lib/control-facts.sh` (function definitions only)
  and stats `<control root>/control-facts.on` once. A file left there by an
  earlier flag-on fleetd changes nothing (`lib/tests/test-control-facts.sh`).
- `autonomy.sh`, `gate-check.sh`, `detect-resume.sh`: the new code runs only
  when `FLEET_CONTROL_FACTS_DIR` is set; fleetd sets it with the flag on
  only, and removes an inherited value at start.
- `gate_hold.reconcile_hold` takes `facts_on` (default False); the
  supervisor passes False with the setting off.
- `supervisor.py`: the switch file, the hold probes, the adoption lowering
  and the strict reconcile run only when `self._facts` is set;
  `phase_dispatch.next_step(reconcile_strict=False)` and `gate_hold`'s
  shortcut are as before.
- `terminal_decision.py`: `--root`, `--ticket-dir` and `--plan` are optional
  (only approve.sh with a live switch calls it without them);
  `control_facts_flag.py ledger-path` (env check, flag on only).
- `control_state.py` and `state_files.tsv`: the kind `facts-switch`.
- `worker_env.py`: `FLEET_CONTROL_FACTS_DIR` is never inherited. A worker
  gets only the value fleetd sets with the flag on; a copy in fleetd's own
  environment (a service unit) reaches no worker or sidecar.
  `worker_env_settings.txt` lists the facts names and `KV_READ_SEEN`
  (allow-list mode passes them only when set).

Slice 4a, with the setting off: nothing new runs. `facts.py` (not loaded)
gains the branch fact, the two pull-request sets and `verify_pr`;
`supervisor.py` passes `pr_read` to the recorder and the preamble's branch
fields to `_facts_obs`, both inside the flag-on hooks; `helpers.tsv` gains
the `pr-verify` row, which only `facts.read_pr_gh` uses.

Slice 5, with the setting off: the new bash code runs only when
`FLEET_CONTROL_FACTS_DIR` is set, and `merge-poll.sh`'s control code only
when it is set too. `merge_blocked_reason` accepts `--pr` (pr-merge-gate.sh
passes it) and ignores it; `merge_autonomy_mode`, `merge_complex_allowed`
and `merge_outcome_all_smooth` take an optional ticket id and ignore it.
`lib/control-facts.sh` gains two functions. In fleetd the merge's ctx has
no `control_facts` key (`MergeInputs.control` stays None), the feedback
check has no recorder, and the sweep's environment has no new name.
`router_step.pr_feedback_check` maps a `NEXT=UNAVAILABLE` answer (the
script prints it only with the setting on) to a `PR_UNVERIFIED` detail.

Slice 6a, with the setting off: nothing new runs. `facts.py` (not loaded)
gains the directive parser and records; the supervisor passes
`directive_read` to the recorder inside the flag-on start;
`orchestration.directive_before_merge` returns at once when the merge's ctx
has no `control_facts` recorder; `helpers.tsv` gains the `directive-fetch`
row, which only `facts.read_directive` uses. `lib/directive-fetch.sh` is not
on `script_root_files.txt`: the flag's own start check
(`CONTROL_FACTS_ROOT_STALE`) asks a script root for it, with the setting on
only, so a root built from an older pipeline still starts with it off.

Slice 6b, with the setting off: nothing new runs. The new bash code in
`branch-resolve.sh`, `pr-review-transition.sh` and `uat-policy-guard.sh`
reads a facts file only when `FLEET_CONTROL_FACTS_DIR` is set, and the
nine `test-control-facts-off-*.sh` fixtures, slice 0's `branch-resolve/`
fixtures and `merge-rule/table.tsv` are unchanged. `directive-fetch.sh`
prints one more line, which only `facts.parse_directive` reads.
`bin/fleet-directive-confirm.sh` with no ledger directory prints one line
and exits 1 (`CODE=NO_LEDGER`). `control_hold.py` and `facts.py` are not
loaded; the supervisor's directive steps return at once with no recorder.

## Pauses and their bounds

Design plan amendment 5: in `auto` mode, with no open question, nothing in
this change waits for a person without a bound, except the two cases at
the end of this section. Every pause below is bounded and comes with a
notice or a log line. The detail is in the section named in each row.

| Pause | Mode | Bound | Notice | Section |
|---|---|---|---|---|
| contradiction (`MODE_LOOSENED`, `GATE_LINE_FORGED`, `PR_UNKNOWN`; `CLASS_LOOSENED` in `semi-auto` and `manual` only) | every mode | `FLEET_CONTROL_HOLD_PAUSE_SECS` (default 300, 1 to 86400) per new key, never past twice that from when the pause was set; past 5 keys an hour per code, no pause | one per key | "The control hold and contradictions (slice 4c)" |
| before the first ledger read after a start | every mode | the gate runs again on a later cycle; a ledger busy for 60 s before that counts as faulted, and a faulted ledger gives today's inputs | none (silent) | "Readers (slice 3)" |
| `PR_UNVERIFIED` merge deferral | every mode | tried again after 60 s, doubling to 15 minutes; after 24 hours left for a person | one notice when left for a person, or when a retry ends in another skip or a failed merge | "Slice 5 review fixes" |
| directive dispatch wait (a queued ticket's first directive fetch) | every mode | `DIRECTIVE_WAIT_BOUND_SECS` (60 s), then dispatched with its recorded link | one log line (`wait_bounded`) | "The directive hold and the confirm (slice 6b)" |
| pull-request read back-off | every mode | 60 s, doubling to 15 minutes; 16 reads per ticket an hour | none; counted on `GET /health` | "Pull requests and the branch fact (slice 4a)" |

**What waits for a person, also in `auto`.**

- `DIRECTIVE_CHANGED`: a looser change of an epic's Branch Directive holds
  the epic's children until a person confirms it or the directive is put
  back (owner decision, design open question 1). It has no timer. One
  notice per epic and episode, then a reminder every 24 hours, at most 7.
  The merge of a held child is deferred and never given up while the change
  waits. Read "The operator's directive step".
- A merge fleetd leaves for a person: a `PR_UNVERIFIED` deferral after
  24 hours, a settled code such as `PR_UNKNOWN`, or a merge input that
  needs a person (the merge rule, "The merge rule and the merge observation
  (slice 5)"). The ticket waits in Review as any merge left for a person
  does; it is not a hold.

A ticket that needs a person's approval under today's rules (`semi-auto`
complex, `manual`, an open `[needs-human]` question) still waits for that
approval. fleetd's facts can make it need one: when the gate passed on a
policy approval and fleetd's rule (`facts.approval_need`, over its own
mode, class and open question count) says a person is needed, fleetd
writes a `rule-mismatch` note and the ticket is held as a gate hold for a
person, with its notice ("Readers (slice 3)"). With fleetd's mode `auto`,
a known class and no open question the rule gives `policy`, so this does
not happen. A question fleetd recorded stays open until a person releases
it ("Questions, the class reset and the approval's plan (slice 4b)").

## The operator's directive step

When an epic's children are held for `DIRECTIVE_CHANGED`, a person checks
the epic in the tracker and runs, in their own terminal:

```
bash <fleet-controller>/bin/fleet-directive-confirm.sh <EPIC> [--reject] [--root LEDGER_DIR | --repos-root DIR]
```

The command shows the old and the new directive and asks for the first 12
characters of the new record's sha256. Exit codes: 0 recorded, 1 failed (a
`CODE` line), 2 usage, 3 nothing to confirm, 4 not a person at a terminal,
6 not confirmed. fleetd releases the children at its next control-hold
pass. With `--reject` the children stay held: put the directive back in
the tracker to release them. fleetd never runs the command. The other way
out is a put-back in the tracker, which needs no command. The full steps
are in "The directive hold and the confirm (slice 6b)", "The person's
step".

## Rollback

Set `FLEET_CONTROL_FACTS=false` and restart fleetd (design, "Rollback").

- fleetd no longer sets `FLEET_CONTROL_FACTS_DIR`, so new workers and
  helpers read the manifest, the log and `notes.md` as they do with the
  setting off ("With the setting off").
- A worker started before the restart keeps the variable and reads a facts
  file that no longer changes. Its readers only make a decision stricter,
  so the worst case is the implement gate asking for an approval the
  manifest already has. A restart of that worker clears it.
- fleetd does not load `control_hold.py`, so control holds, the directive
  hold included, are not read and held tickets go on.
- A merge that fleetd deferred (`PR_UNVERIFIED`, `DIRECTIVE_CHANGED`) is
  not tried again: the deferral lives in fleetd's memory and the ledger,
  which fleetd does not read with the setting off. The ticket stays in
  Review with its merge pending; merge-poll closes it once a person merges
  the pull request.
- The ledger, the facts files, the hold file and the pending file stay on
  disk and are not read. The switch file `control-facts.on` names a fleetd
  that no longer runs, so `approve.sh` does nothing with it.
- An older fleetd does not know the list of stops and open questions that
  were not told yet (`over` in `fleetd-spawn-hold.json`) and drops it at its
  first write. Look at the file before a rollback to one before 0.137.0.
- Every pipeline-log line was written throughout, so no reader sees a gap.
- Turning the setting on again takes a baseline of each ticket
  ("Epochs and baselines").

## A rewritten facts file

fleetd writes `<control root>/ticket-facts/<tid>.facts`; it does not
watch it. A file that another process rewrites (a worker, since fleetd and
its workers are one Linux user) is not detected (design F1, revision
table item A-N2).

- Readers in workers and helpers read the file as it stands. Each reader
  takes the stricter of the file and today's inputs, so a rewritten file
  can make a decision stricter, or at worst as loose as with the setting
  off, never looser.
- fleetd's own decisions (the gate answer, the merge, the holds) come from
  its memory and the ledger, not from the file.
- fleetd writes the file again at the ticket's next boundary: before and
  at each phase spawn (`Recorder.prepare_spawn`, `Recorder.spawned`),
  after each change, and for every active ticket at start. A file found missing while the
  ticket is active is written again with a `facts-file-missing` note.
- A file of an older epoch, or one renamed from another ticket, is read as
  it stands until then ("Known limits of slice 3").

## What a worker is given (managed, 0.138.0)

Before each worker, after the last judgement and before the spawn's record,
fleetd writes into the ticket's folder in the exchange directory
(`exchange.place`). Control owns each entry, the worker's group can read it,
and the folder has the sticky bit:

| Name | What |
|---|---|
| `<tid>.facts` | the facts as they are now, with the line `CONTROL_ENFORCED=1` |
| `answers.json` | what persons answered in this run, and the text of a refusal that still stands. Secrets are taken out, a text is cut at 4000 characters, above 64 KiB items are left out, old ones first (`left_out`). `new` marks what no reconcile has worked through, and `earlier_rejections` holds such refusals before the latest |
| `<tid>.plan/` | for `STEP_4` only: the approved plan, `simple-fix.md` or `change/`, and the approved sections of `notes.md`. The bytes are the ones whose id the judge just compared |

- **All or no worker.** A name that cannot be written refuses the spawn with
  `FILES_NOT_PLACED`, facts that cannot be read with `FACTS_PENDING`. The step
  stays queued. Nothing was recorded, so the next try places all of it again.
- **The old copy goes first**, before every worker, so no step but `STEP_4`
  has one and a stop in between leaves none. The new one is made under a
  generated name and renamed. Whatever had the name is moved aside, a link is
  never followed.
- **What is new is fleetd's to say.** The spawn's record keeps the highest
  decision that was really placed (`ext.seen`), so one that a person makes in
  between stays new. Only a reconcile worker that fleetd itself saw finish
  (its own child, exit 0, result `done`, its `GATE|reconcile|done` line in its
  bracket) makes its items old: the note `reconcile-finished`. One that died,
  was adopted or whose note was not written leaves them new, so an item can be
  shown twice and is never lost.
- **A reconcile that did not finish builds nothing**, in every mode. The rule
  (`enforce.judge`, input `unread`) is asked before every worker from
  `STEP_3_5` on, and once more at the fork. While a decision that a reconcile
  worker of the run was started for is not worked through, each later step
  goes back to `STEP_3_5`. Until the run's first `STEP_4` that holds for every
  new answer, also one that no reconcile was started for. One more worker may try. When that one does not
  finish either, the run ends with `RECONCILE_NOT_FINISHED` (a gate-stop code
  that only fleetd writes, only when managed) and the person is told. It is an end and not a hold, because nothing waits for a decision.
  - The tries are the spawn records in the ledger, so a restart of fleetd
    keeps the count. A start that the spawner refused is no try. A fleetd that
    was killed between the record and the fork has used one.
  - A later decision, a reconcile that got further and a new start by a person
    each give two tries again. Nothing else starts a reconcile, so there is no
    cycle in `auto`.
  - A new start goes on in the same run: the decision is given again, and
    nobody has to answer again.
  - What did not fit into `answers.json` gets a reconcile of its own after the
    first one finished.
- **A regression risk in no part of the approved plan** (only in a section
  that is not approved content, and never recorded) is said in the log and not
  gated: `IMPLEMENT|regression-risk|info|not in the approved plan: risk=<id12>
  ...`.
- **Both sections that are not approved content** (`Review Notes`,
  `Session Log`) are added to `notes.md` before the first gate. Else a worker
  that writes the first heading changes the approved plan.

**The pipeline's scripts.** `lib/worker-zone.sh` reads the root-owned
deployment file (`wz_managed`) by the rule fleetd starts by; no environment
variable is asked. Only a whole file that this rule accepts and that says
`managed: false` is "not managed": one that is there and cannot be judged
counts as managed, also when `worker-zone.sh` itself is missing. Then:

- `gate-check.sh` checks the content only (entry and reapprove), and holds when
  it has no `CONTROL_ENFORCED`. `--mode implement` says `PLAN_COPY_MISSING`
  without control's copy, and reads no manifest.
- `resolve_plan_artifact` prints the copy as `PLAN_PATH`, and `PLAN_WORK`, the
  file in the workspace, for ticks. `regression-risk.sh check` judges the
  section in the approved copy, not the one in the workspace, and counts no
  acknowledgement of the manifest; each stop that is left names the repair that
  ends it (`regression_risk_repair`). `gate-reconcile-prep.sh` prints the answers where it printed
  tracker comments, and stops when there is no `answers.json`.
- `approve.sh`, `reject.sh`, `regression-ack.sh`, `fleet-directive-confirm.sh`,
  `terminal_decision.py` (exit 4) and the person-only triggers of `flow.sh`
  (exit 15) refuse, as root too, and name the dashboard. They write nothing.

**A hold of the gate itself** (kind `gate`) waits for no decision. fleetd asks
the gate again at each hold pass (`FLEET_GATE_RECONCILE_INTERVAL`, 300
seconds), whatever the reason, and the ticket goes on when it passes. Two
reasons end without a person: the tracker could not be read, fleetd's facts
could not be read. Three do not, because nothing else changes what the gate
found: a readiness score below 40, a verification plan with gaps, a gap the
readiness check found and the plan does not close. The notice names the repair
for each (`gate_hold.managed_hold_text`, fixed sentences; the reason only
chooses one). When the gate says stop at a later try, the run ends like at a
first stop: the person is told, the row goes, and the next start begins at the
gate.

**What a worker can still do.** It can ignore its copy and build something
else, point `FLEET_CONTROL_FACTS_DIR` elsewhere (what it then reads must still
be control's own file), or run other code than these scripts. With one Linux
user it can also change the copy; the next spawn writes it again. None of this
starts a worker, approves a plan, releases a question or merges: the judge, the
guard and the merge rule read the ledger and the plan in the workspace, never
these files. The facts and answers are as of the start of the worker. The files in the control
directory are closed to it, the fence included, so `fence-check.sh` answers
"unfenced" in a worker; `lib/tests/container-two-user-worker.sh` measures this
in a container. The skill texts still name `approve.sh`; the worker's prompt
(`phase_dispatch.managed_words`) says what holds instead.

## Not a security boundary

fleetd and its workers run as one Linux user. A worker can write the
ledger and its head, the pending file, the hold file, the switch file and
the facts files, and it holds the tracker and GitHub credentials. Every
ledger record is `assurance: cooperative`. The facts are fleetd's own
record of what it saw, so a later change to a worker-written file becomes
visible, and each reader only makes a decision stricter. The first sight
of a class or a question is still the worker's claim (trust on first use).
The terminal checks (`approve.sh`, `reject.sh`,
`fleet-directive-confirm.sh`) guard against accidents, not against a
determined process. What a worker can still do is listed per slice: the
"Known limits" sections and "What stays forgeable" in the slice 4c and
slice 6b sections. The control-side reads of worker-written content are
in `docs/control-trust-debt.md`.

## Known limits of slice 2

- Observe only: nothing reads the facts, the files or the records to decide.
- A question never leaves `open` (release is slice 4), so slice 3's readers
  do not hold on `CONTROL_OPEN_UNRELEASED`.
- No `content-drift` note.
- A single plan file over 1 MiB has no `plan-v1` id, so it gets a
  `plan-unreadable` note, not a policy record.
- The outcome labels are read from the whole log at every boundary (a
  label once seen stays), so a label line a worker writes in any step is
  kept; D3 names no bracket for them.
- An honest pending `phase-spawn` line of an earlier step (the store has
  moved on) is dropped after a restart; the record of that spawn is lost.
- A hold created before the current start of fleetd is read from the log,
  so a forged stop marker for it is still believed. A restart begins a new
  period on purpose: fleetd cannot tell whether the setting was off between
  two starts.
- One Linux user: see the first section.

## Known limits of slice 7

- A note that waited in memory or in the pending file when fleetd stopped is
  lost after the restart. The pending file keeps only `phase-spawn` lines.
  The result is stricter or the same: the merge waits for a person, a loop
  counter falls back to the log's count, a hold that was stopped may be
  checked and stopped once more.
- A ticket whose review terminal was written before the upgrade, or by a
  router run outside fleetd, has no note. Its pull request waits for a
  person.
- The merge lines and the other gate-stop notes are recorded, but nothing
  reads them yet.
- A hold created before the current start of fleetd is read from the log,
  so a forged stop marker for it is still believed. A restart begins a new
  period on purpose: fleetd cannot tell whether the setting was off between
  two starts.
- One Linux user: see the first section.

## Known limits of slice 3

- Questions are not read: no `questions_unreleased` or `questions_ack`
  field, no question release, no question shown by approve.sh, no
  `terminal_decision.py questions`, no hold on `CONTROL_OPEN_UNRELEASED`
  (slice 4).
- approve.sh records the decision for the plan it bound; fleetd looks for
  the plan it reads from its own `REPOS_ROOT`. When the two find different
  ticket folders, fleetd sees no decision and keeps `human-observed` with an
  `approval-observed` note (today's rule, never looser).
- A worker that writes a facts file, the switch file or the ledger can make
  a reader stricter or, with a forged file, as loose as today. One Linux
  user: not a security boundary.
- A facts file of an older epoch, or one renamed from another ticket, is
  read as it stands. Its values can only make a reader stricter (a stricter
  mode, `complex`, a refused policy approval), never looser. Over-tightening
  in that case is accepted: fleetd rewrites the file at the ticket's next
  boundary.
- **The implement gate does not compare the plan** (slice 4/5 debt).
  `gate-check.sh --mode implement` accepts any `CONTROL_APPROVAL` of
  `policy`, `human` or `human-observed` and never compares
  `CONTROL_APPROVAL_CONTENT_ID` with the plan on disk: bash cannot compute
  `plan-v1` cheaply. A plan rewritten after a policy approval and before
  implement Step 1 is not refused there; fleetd's `plan-changed` record at
  the next spawn makes it visible.
- **Adoption after a reject.** fleetd does not see a `/ticket-reject` in
  this slice (the class reset is slice 4). A ticket rejected and run again
  while fleetd was down, then adopted past the gate, keeps the earlier of
  its adopted position and its last spawn of the epoch (which may predate
  the reject); it never moves forward.
- `autonomy.sh` takes the ticket from the log's name only, not from
  `TICKET_ID` as design D7 allows: `auto-merge.sh` sources it, and its
  env-file read list (`test-auto-merge-env-diff.sh`) would need a new name,
  a change with the flag off. Every caller passes `<tid>-pipeline.log`.
- Mixed versions: a pipeline of 0.206.0 with a fleet-controller older
  than 0.108.0 (no `terminal_decision.py plan-id`) under a live switch
  records the approval in the manifest and no decision in the ledger
  (`control_decision=failed`, `PLAN_ID_UNKNOWN`). It errs strict: the
  ticket then counts as `human-observed`, as with no decision.
  `ticket-auto-pipeline/requires.tsv` gets no `fleet-controller` line:
  the pipeline runs without fleet-controller, and the line would warn on
  every ticket of an install that has no fleet-controller, with the flag
  off. The other direction is covered: `requires-flags.tsv` holds
  `FLEET_CONTROL_FACTS` to ticket-auto-pipeline 0.206.0.
- The warning dedupe of `lib/control-facts.sh` is per shell: a caller that
  runs `autonomy_effective` in a command substitution says a missing file
  once per substitution.

## Known limits of slice 4a

- Nothing reads the verified set to decide yet. `CONTROL_PRS` lists
  verified pairs, and no script or fleetd path merges, closes or holds on
  it until slices 5 and 4c. The merge still reads the log as before.
- `PR_UNKNOWN` is a note and a health count only. It pauses nothing and
  sends no notice (slice 4c; since 0.113.0 it pauses and sends one: see
  "The control hold and contradictions").
- A dispatch reads pull requests whenever the ticket has seen pairs that
  are neither verified nor settled, not only "past `STEP_4`": a seen pair
  exists only once a `pr-created` line was written, so the extra reads are
  bounded by the same cap.
- `PR_BRANCH_CHANGED` is settled for the epoch. A person-confirmed
  directive change (slice 6) will replace the branch record and must read
  such a pair again; until then a pull request of a `--branch` run made
  without a directive change stays unverified for the epoch.
- A `checkout-pr` number is a candidate only when the `pr-created` lines
  name exactly one repository; a multi-repository ticket's checkout number
  without its own `pr-created` line is not read.
- The back-off, the per-pass cap and the count of `branch-changed` records
  past the cap live in memory. A restart reads every unsettled pair again
  at once and starts the over-cap count from zero.
- The reads run in the recorder's thread after the pass's appends,
  outside the drain lock, at most 30 s per pass. The main thread never
  waits for them: a spawn, a reap or a gate decision is not delayed. An
  intent submitted during the reads (a gate's record, a terminal) is
  applied and appended at the next pass, up to about 30 s later than
  without reads. `stop` does not wait for a read in progress (it joins the
  thread for 2 s); reads not yet started are skipped.
- One Linux user: see the first section and the section above.

## Known limits of slice 5

- The pull request number and its repository are still found in the log,
  and a worker chooses them. A pull request that does not match the control
  branch record (head, base, same repository) is settled (`PR_UNKNOWN`,
  `PR_BASE_MISMATCH`) or stays out of the set, and the merge waits. What a
  worker can still steer: which repository fleetd reads, and, within the
  record's own branches, which of the ticket's pull requests is merged.
  Since 0.111.1 the base is read again at the merge and a merged pull
  request counts only when it merged in the current epoch; before, a
  retargeted pull request could be merged and an earlier epoch's merge could
  close the ticket.
- `gh pr merge` has no `--match-head-commit` (`control-trust-debt.md`).
- The bash switch is `FLEET_CONTROL_FACTS_DIR`, not `FLEET_CONTROL_FACTS`:
  fleetd sets the first only with the second on. A person who sets the
  directory by hand only makes the bash paths stricter.
- A pull request made outside every bracket and merged before fleetd
  verified it is never in the set, so the sweep never observes or closes it;
  it goes `stale` after 14 days and a person closes the ticket.
- `PR_UNKNOWN` makes no merge call and pauses nothing; the pause and its
  notice are slice 4c's (since 0.113.0).
- The PR-review agent keeps its merge tool (`control-trust-debt.md`,
  section 7) until Phase 13. The rule governs the scripted merge paths.
- The verification at the merge, the feedback check and the sweep is
  synchronous, on fleetd's main loop: at most one read of 30 s at a merge
  or a feedback check, and two of 15 s per sweep. The hourly budget is
  shared with the recorder's own reads; when it is spent the merge waits.
- A pull request a person opened after the ticket ended, with no
  `run` record naming it, is not a merge-poll candidate (as before).
- The control file grows; merge-poll's 14-day window bounds what fleetd
  reads, not the file. One Linux user: see the first section.
- **The give-up pair is the log's** (R4-3). fleetd freezes the pull request
  it reads from the worker-written log at the give-up, so a worker that
  rewrote the log before then chooses which merged pull request closes the
  ticket and which pull request the notice asks a person to merge. Since
  round 4 a later rewrite of the log, or of `runs.jsonl`, changes neither.
  This is not looser than the setting off, which closes on any merge
  `runs.jsonl` records.
- **A restart between the reap and the next pass** (R4-2, R5-3, R6-6).
  The give-up line and the mark are written at the boundary, and since
  round 6 a notice lost to a restart is sent once after it (the give-up has
  no `a person was told` note). A notice whose note could not be written is
  sent again after a restart.
- **A closed observation after `since` ends the watch** (round 5). A pull
  request observed closed in the current epoch, then reopened and merged,
  is not read again: the person closes the ticket with the `--observe`
  step.
- **Given-up pairs are watched for 14 days.** A person who merges later
  closes the ticket with the `--observe` step. The per-sweep read limit (2)
  means that with many given-up pairs each one is read less often than
  every 10 minutes, so the notice's "about 15 minutes" is qualified.
- **The pair and the log's pull request can differ.** The frozen pair is
  the log's last `PR-REVIEW|checkout-pr` (as the merge reads it);
  `ticket_pipeline_merge_state` reads the latest `META|pr-created` first.
  When a worker logged two different pull requests, a merge of the frozen
  pair is observed but does not release the dependents; the `--observe`
  step's output (`MERGE_STATE`) shows it, and the person records the merged
  one with `META|pr-created`.
- **A late merge after a give-up** (R6 nit). A give-up does not stop
  fleetd's own merge for good: a replayed record, or a new run, may still
  merge the pull request after the person was told to. Either merge closes
  the ticket. A replay that answers `PR_UNVERIFIED` after a give-up adds a
  new deferral of the same generation; its own retries and 24-hour limit
  apply, so it can end in a second give-up line and a second notice.
- **`--observe` is a person's command, not a protection.** It refuses an
  agent session or a fleetd worker and needs a terminal; a process with its
  own pseudo-terminal passes. It records only what GitHub answers, closes
  only when GitHub's fresh answer is `merged` for exactly the pull request
  the ticket log names (R7-6), and then by today's rule (Review,
  `reviewed`, merged). The log's pull request is still a worker's choice.
  A repeated `--observe` appends another observation (no idempotency key).
- **`--observe` has no epoch check.** It closes on a merge of the log's
  pull request whenever that merge was: an old merged pull request a
  worker's `META|pr-created` points at closes the ticket. It prints
  `MERGED_AT=` so the person sees when the merge was.
- **What `--observe` accepts follows the log.** It reads the ticket log
  each time it runs, so a later rewrite of the log (a new `META|pr-created`
  line) changes which pull request it accepts.
- **The give-up pair and `--observe`'s pull request can disagree.** The
  frozen pair is read as the merge reads it (`PR-REVIEW|checkout-pr`
  first); `--observe` takes the log's pull request as
  `ticket_pipeline_pr_ref` does (`META|pr-created` first). When the two
  differ, the notice's command is refused and the person records the
  merged pull request with `META|pr-created` first.
- **A log with no recorded repository is refused.** When neither the
  log's `META|pr-created` nor `ticket_pipeline_pr_repo` gives a
  repository, `--observe` refuses (exit 1) and the no-pair notice shows
  `OWNER/REPO NUMBER` placeholders. The person records the pull request
  by hand first: `bash ~/.claude/skills/lib/plog.sh --log-file <ticket
  log> META pr-created info '{"pr":N,"repo":"owner/repo"}'`.
- **A notice can arrive up to 3 times.** A notifier that timed out may
  have posted; the notice is tried again, at most `MERGE_NOTICE_TRIES`
  (3) times.
- **No offset and an earlier run with no outcome** (R8-1). A record with
  no `log_line_offset` reads the lines after the last `META|outcome` line;
  an earlier run that ended without one (a crash before its finalize) is
  read with the running one, so its deferral line can still give up.
  The effect is a give-up line, the mark and the notice only, never a
  close: a close needs the `reviewed` flag.
- **Flag-on merges went to a person** (R7-5; fixed in 0.115.3, #1012). The
  `no-bracket` defect above answered `PR_REVIEW_NOT_OK` before
  `PR_UNVERIFIED` under phase dispatch, so every deferral gave up at once
  and the retry and 24-hour paths were not reached. Since 0.115.3 a passed
  review reaches them.
- **runs.jsonl and the pipeline log folder.** fleetd's runs file is
  `<state dir>/runs.jsonl`; merge-poll (the sweep and `--observe`) reads
  the ticket log beside the runs file. With the control-state split the
  absolute `FLEET_PIPELINE_LOG_DIR` can be another folder: then no ticket
  log is found there, the sweep closes nothing and `--observe` refuses
  (the log names no pull request). Not changed in this slice.
- **A record in `runs.jsonl` alone during a fault window.** When the ledger
  faulted before the first read, the sweep runs by today's rule and writes
  its merge observation to `runs.jsonl` only. If the close of that sweep
  fails (a busy lock) and fleetd then reads the ledger, the control rule
  applies again and the observation has no control copy: the ticket is not
  closed from it. It stays in Review until its pair is verified and
  observed again, or a person closes it.
- **A person's run outside fleetd.** A `/ticket-auto` run started while
  fleetd is down spawns no record fleetd sees. A restarted fleetd may then
  rebuild a give-up mark of the run before (D4: a person's own run is not
  fleetd's). The mark only lets merge-poll observe and close the frozen
  pair; the next spawn fleetd makes for the ticket ends it.

## Known limits of slice 4b

- fleetd finds a ticket's plan only in a ticket folder at most two levels
  below `REPOS_ROOT` (`facts.plan_sources`). A worker's gate looks from its
  working directory first. When the gate finds the folder and fleetd does
  not, fleetd records the policy approval with no plan id, and
  `gate-check.sh --mode implement` refuses every policy approval of that
  ticket (`CONTROL_APPROVAL_STALE`). Keep ticket folders at most two levels
  below `REPOS_ROOT`.
- A rejection made by an older `reject.sh` (no `stage` in the decision's
  `ext`), and every rejection seen on the manifest path (`last_reject`),
  is judged on the manifest's stage now: `Todo`, or fleetd's position
  before the gate, resets the class. `reject.sh` moves every ticket to
  `Todo` before it records, so for these only the position test restricts
  the reset. A current `reject.sh` passes the stage it read before the
  reject, and fleetd resets the class only when that stage is `Backlog`,
  `Todo` or `Approve`, or fleetd's position is before the gate.
- fleetd opens the bracket and writes the facts file before the fork, and
  sets `CONTROL_WORKER_RUNNING=1` only after it. In that short window
  `approve.sh` and `reject.sh` read `0` and do not print their "a worker
  is running" line. fleetd judges the decision later on its main thread,
  when the worker is in its table, so the decision does not count. When
  the fork raises, the bracket closes again (`spawn_failed`).
- One Linux user: a worker can write the manifest fields, the facts file
  and the ledger. The rules make an accidental or a lagging write harmless
  (a write during a run never counts), not a deliberate one.
- A worker's left-over process in its own group blocks both paths until
  it ends; an approval first seen then is not counted (one note, one
  notice), and the person runs `approve.sh` again.
- A process that left the worker's group (its own session) is not seen;
  that is the one-Linux-user limit above.
- An approval made while a worker ran releases nothing: the person runs
  `approve.sh` again after the worker finishes (one notice says so). The
  same holds for an approval fleetd first reads after a reap at which it
  could not read the ledger's head (a notice of its own).
- After a restart with a worker that ran unseen, a decision since its
  spawn is not counted (one note, one notice).
- A prefix shown for a key the worker planted in `CONTROL_OPEN_KEYS`
  releases nothing (fleetd never recorded it), but is shown to the person.
- `CONTROL_OPEN_KEYS` holds at most 512 characters (about 39 prefixes);
  a longer list is cut and `CONTROL_OPEN_UNRELEASED` still holds the gate.
- A worker could look for a 12-hex prefix collision by brute force; a
  shared prefix releases neither key, so it can only delay a release.
- When `gate-check.sh --mode implement` refuses a policy approval
  (`CONTROL_APPROVAL_STALE`), the ticket stops until the entry gate passes
  under fleetd again. It refuses in these cases (design D4 still holds: an
  unreadable plan never stops fleetd's spawn, only this check):
  - the facts file names no plan id (fleetd never recorded one: a policy
    approval from before 4.4b, or a plan unreadable at the approval);
  - the plan's id now differs from the recorded one (a plan changed after
    the spawn, inside the worker's run);
  - no id can be computed now: no plan found (neither `lib/plan-binding.sh`
    from the gate's working directory nor `terminal_decision.py`'s own
    depth-2 lookup under `REPOS_ROOT`), two plans, a plan entry that is not
    a regular file or is a link, an unreadable file, an openspec plan over
    its size bound;
  - the helper is missing: fleet-controller not found by `plugin_root`,
    `fleetd/terminal_decision.py` absent, no `python3`.

## Known limits of slice 4c

- A `PR_UNKNOWN` that fleetd settles just before it crashes, before the
  main thread recorded it, is not recorded again after the restart. The
  `pr-check` note rebuilds the settled pair, so the merge block stands;
  only the pause and the notice are lost.
- A held ticket that ends (no longer active) can show as held on health
  and the dashboard until its pause runs out.
- A ticket's keys are never removed when the ticket ends. Only the 8 MiB
  limit and the 2,000-ticket read limit of the hold file drop them (idle
  tickets first, then stored keys of paused tickets).
- A job put off by a hold and read back after a restart reconciles; it
  does not advance the phase (the log hold's rule). A put-off decision is
  one of these after a restart: a terminal decision then reads as a
  reconcile, and the ticket is taken up from its log.
- A worker can remove or rewrite the hold file (one Linux user). fleetd
  reads it at its start: after a restart that ends a pause early and
  changes no fact.

## Known limits of slice 6a

- Record only. A loosening change holds nothing and sends no notice; a
  tightening change does not reach the facts; the merge rule and
  `branch-resolve.sh` still read today's values. All of this is slice 6b.
- First sight is trust on first use: the directive fleetd first sees is
  what it records, whoever wrote it to the tracker.
- The ticket and its parent come from one tracker read. A child that loses
  its parent, or is moved under another epic, keeps naming its old epic and
  its values for the epoch (counted as `directive_parent_changed` and
  logged once, nothing recorded for the new epic; the note and the notice
  are slice 6b).
- At most 1024 epics are kept in memory; a later epic is not recorded
  (counted as `directive_epics_over`), and its children read as a failed
  fetch.
- The merge step's fetch adds up to 30 seconds to a merge attempt, once
  per ticket per check interval (a ticket or epic checked within
  `FLEET_DIRECTIVE_CHECK_SECS`, a failed check included, is not fetched
  again).
- A `curl` the fetch started can outlive the 30-second timeout that ends
  the helper (as for `pr-verify`): fleetd stops waiting, the orphan ends at
  its own `LINEAR_MAX_TIME` and retry limits, and its answer is not read.

## Known limits of slice 6b

- **Not compared.** `Base`, `Sync Policy` and `Schema-Version` are not
  hashed, so a change of them holds nothing.
- **Honest holds.** A person who loosens an epic on purpose confirms once
  per epic. A planner re-plan with looser fields holds the children (equal
  fields: no hold). A directive added to an epic after its children were
  seen holds them. Tightening and then putting back the looser value is a
  hold again. Each new ticket waits up to one fetch (at most 60 s) at its
  first dispatch.
- **An epic manifest under another name.** fleetd reads the manifest only
  under the epic's own id. bash's `resolve_ticket_epic` also tries the
  parent UUID, the ticket's `initiative` and an epic's `children[]`
  (#524). For such an epic fleetd sees no manifest: a valid directive
  holds its children until one confirm, and the epic reads `unverified`
  (today's values) until then. A manifest with an empty Branch but a Merge
  Policy is invalid as a directive record and reads the same way.
- **A confirmed Merge Policy wins** over a later tightening of the epic
  manifest (D9). Only a tightening in the tracker changes it.
- **A changed parent is deferred** (owner decision 3). The ticket keeps its
  old epic's link and values. Nothing holds it for the new epic, and its
  own confirm is not asked for.
  - fleetd knows the current parent only from its last fetch of the
    ticket. A move that fleetd has not fetched yet reads as the link's
    epic.
  - Outside `resolve_branch_context`, the bash readers
    (`resolve_uat_policy`, `resolve_merge_policy`, `merge_blocked_reason`,
    `branch_cf_uat_policy`, `uat_decide_trigger --ticket`,
    `uat-policy-guard.sh`, `pr-review-transition.sh`) find the current
    epic from the local manifests, which a tracker re-parent does not
    change. With no manifest, with `REPOS_ROOT` unset, or under a new
    tracker parent that has no manifest, they read the old epic or an
    empty one, so a confirm of the old epic counts for them. There, only
    fleetd's `CONTROL_DIRECTIVE_CONFIRMED=0` protects, and only once a
    fetch has seen the move.
  - A lost parent (empty) counts as the confirmed epic.
  - Every change of the parent fleetd knows is a note, a move back to the
    linked epic included (round R3), so the live parent and the rebuilt
    one agree, and a confirmed branch note that waits for its effective
    note is applied on both paths or on neither.
  - A ticket whose parent flaps in the tracker writes one note per fetch
    that sees a change; there is no cap (see "A changed or lost parent").
  - An operator symbolic link that gives `epic_ref` another folder name
    than the tracker id reads, before a confirm, as another epic: today's
    branch (the strict side).
- **No epic-level fetch.** fleetd fetches a directive only through a
  child (`directive-fetch.sh <TID>`). An epic that no ticket names in the
  tracker any more cannot be fetched: its hold ends by a confirm, a stop
  or cancel, or the setting off. After a restart, a confirmed epic whose
  children were all re-parented still needs one good fetch before its
  pauses end.
- **Cancelled and stopped tickets.** A held ticket out of scope is
  released when it is stopped or cancelled. A done ticket out of scope
  whose epic still waits stays paused, with no reminders of its own, until
  the put-back or a confirm. The pause costs nothing.
- **Tracker down for days.** The children stay held: one start notice and
  7 reminders, then only the dashboard and `GET /health`.
- **A restart can repeat the hold's notice once.** The told note is
  appended after the notice is queued: a crash between the two sends the
  "Still held after a fleetd restart" notice once more. A told note
  written while the ledger is in fault waits in memory and is lost with
  the process. The reminder count starts again at each restart, so a
  fleetd that restarts more often than every 24 hours sends no reminder.
- **Decision lookup.** `find_decision` gives only the latest confirm (or
  reject) for the content. When that one is of another episode, fleetd
  does not look for an earlier one that would count. This happens when a
  person runs the command twice while fleetd is down and the later run was
  shown an older episode: run it again.
- **`EPISODE_NOT_RECORDED`** is found only when the ledger has no open
  episode for the epic and the hold file shows a pause for it. When the
  ledger has an older episode while fleetd holds a newer one in memory
  (`unrecorded`), the command records against the older one, fleetd does
  not count it, and the person runs it again.
- **In memory only.** The pending age on `GET /health`, the "told" state
  of a reject (after a restart a standing reject is told once more) and
  the check times. Directive notes and requests during a ledger fault wait
  in memory (see "Ledger fault").
- **A malformed text told once.** The rebuild keeps the last malformed
  hash even after a good fetch, so after a restart the same malformed
  text is not told again.
- **Tombstones.** An epic dropped beyond 4096 tombstones is compared with
  its manifest again, as a new one.
- **The branch record.** A confirm does not replace it when the directive
  was removed (the new record is absent), or for a child with no branch
  record. fleetd's "merged" skip of a done epoch counts a fleetd
  `META|pr-auto-merge|done|` line (which may only arm GitHub's auto-merge)
  or an observed merge, and does not check which pull request merged. It
  is not looser in practice, because fleetd merges one pull request per
  run. A merge that fleetd neither made nor observed (a person's merge
  seen only by `merge-poll.sh`) is not known to it, so that done epoch's
  record is still replaced: a re-read, never a wrong merge.
- **An in-flight ticket's branch target.** A running ticket takes its
  branch values from its log (`ticket-preamble.sh` rehydration). A
  confirmed Branch change reaches it only through the merge rule and the
  UAT decision, which read at decision time. `auto-merge.sh`'s
  integration-branch guard (the env file's `INTEGRATION_BRANCH`) is
  unchanged.
- **Downgrade.** fleet-controller 0.114.x reads a slice 6b `epic-directive`
  first-sight note (it carries `compared`, sometimes `manifest`) and a
  `confirmed` branch note as invalid (`skipped_notes`), and passes over
  the four new topics. After a downgrade such an epic reads as never seen
  and is recorded again at its next fetch; no hold or confirm of slice 6b
  carries over. A build of this change from before round R3 reads a
  `directive-parent-changed` note with `to_epic` equal to `from_epic` as
  invalid (`skipped_notes`), so its rebuild keeps the move (the strict
  side) until the next fetch; no release reads that topic with the older
  check.
