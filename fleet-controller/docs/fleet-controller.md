# Fleet Controller — Architecture & Operations

Parent orchestrator above ticket-planner and ticket-auto. Dispatches planned tickets from initiative epics, monitors all active pipeline health via 19 detection engines, escalates autonomously through OBSERVE → WARN → KILL → KILL+RESTART severity levels, and aggregates execution feedback back to the planner. Bash-only — zero Claude agents, zero LLM reasoning. All detection and intervention is deterministic.

## Architecture Overview

```
┌─────────────────────────────────────────────┐
│              Fleet Controller                │
│  ┌─────────┐ ┌──────────┐ ┌──────────────┐ │
│  │ Detect  │→│Intervene │→│   Dispatch    │ │
│  │(19 eng) │ │(verified │ │(spawn queue + │ │
│  │         │ │ escalate)│ │   flock)      │ │
│  └─────────┘ └──────────┘ └──────────────┘ │
│         ↑            ↓           ↓          │
│  ┌─────────────────────────────────────┐   │
│  │   Durable State (workspace-relative) │   │
│  │  run-registry │ fence │ spawn-queue  │   │
│  └─────────────────────────────────────┘   │
└─────────────────────────────────────────────┘
         │                          │
         ↓                          ↓
   ticket-auto              ticket-planner
   (pipeline exec)          (initiative mgmt)
```

### Key Principles

1. **Determinism boundary**: All fleet controller operations are deterministic bash. Zero LLM involvement in detection, intervention, dispatch, or feedback.
2. **Owned worker lifecycle**: Whoever starts a worker holds its handle and is the sole authority that can declare it dead (OTP/systemd/Kubernetes pattern).
3. **Single chokepoint**: All Linear mutations flow through `flow.sh`. The generation fence guard lives there, so one check covers every mutation.
4. **Durable state**: Spawn queue, stop files, run registry, and fence markers live under the workspace — a host reboot does not silently drop queued dispatches or in-flight decisions.
5. **Supervisor ownership**: The `fleetd` daemon is the single parent of every worker it spawns. Real PIDs replace sentinel zeros. Kill escalation signals process groups, not individual processes. Crash recovery verifies PID ownership via `/proc/<pid>/stat` start time before adoption.

### fleetd supervisor daemon

`fleetd` (`fleet-controller/fleetd/`) is the long-lived actuator that replaces cron-based fleet invocation. Bash detection engines are unchanged — fleetd invokes them as subprocesses.

**Process model**: one module, `fleetd/spawn_backend.py`, starts, signals, checks and reaps every worker and sidecar; a test fails when another fleetd module forks, signals a group or waits for a child. A start is `fork()` + `exec()`; the child leads its own process group (`os.setpgid(0, 0)`), or its own session with no controlling terminal when `FLEET_WORKER_NEW_SESSION=true` (`os.setsid()`). fleetd opens the worker's two output files itself and passes the descriptors. Before a signal, the backend compares the process's start time with the one it recorded, so a reused process id is never signalled. The self-pipe trick handles `SIGCHLD`; reaping waits only for the processes the backend started, one by one, never for any child. The worker's environment is built by `fleetd/worker_env.py` (`FLEET_WORKER_ENV_MODE`, default `inherit`). In a two-user deployment workers start through a root-owned spawner instead (`fleetd/spawner_backend.py`, `docs/spawner-protocol.md`); sidecars do not. None of this is a security boundary: fleetd and its workers are one Linux user.

**Kill escalation**: Cooperative stop (stop files) → grace → `SIGTERM` to process group → grace → `SIGKILL` to process group, with zombie-aware liveness checks (`waitpid` before `kill -0`).

**Crash recovery**: On restart, reads registry entries, verifies PID ownership via `starttime` from `/proc/<pid>/stat` compared against registry `started_at`, and adopts verified survivors into degraded supervision (polling-based exit detection instead of reaping).

**Health API**: `bash ~/.claude/skills/lib/fleetd-http.sh GET /health` (the helper finds fleetd on TCP, `127.0.0.1:21001` by default, or on its Unix socket when `FLEETD_LISTEN` is set) — returns live workers with PIDs and phases, queue depth, last cycle timestamp and success/failure, cycle count, and detection summary.

**Generation fencing**: The supervisor assigns generations at spawn (`max(prior_gen, fenced_gen) + 1`), writes fence markers on kill, and `flow.sh` enforces the fence — a worker with `generation <= fenced_generation` cannot mutate Linear state.

**Kill requests**: fleetd reads `{state_dir}/kill-requests/{tid}.json` each cycle and stops the named worker. Nothing in this repository writes such a file today: the skill's `intervene` and epic `stop`, and the bash monitor, stop a worker through `fleet_kill_pipeline` in `lib/fleet-intervene.sh`, and `POST /stop` goes to fleetd directly. The directory is an entry point for an operator's own tooling.

## Detection Engines (19 total)

Each engine scores pipelines 0–3 (OBSERVE/WARN/KILL/KILL+RESTART; engines 9 to 19 never score above 1) and returns structured JSON with anomalies. Detection is stateless — engines read pipeline/heartbeat logs on each cycle.

### 1. Phase Failures (`detect_phase_failures`)
**What it catches**: `|fail|` entries on non-MAINTENANCE phases.
**Severity**: 0–3. Gate-stop codes (e.g., `EXEC_NO_ARTIFACT`, `VERIFY_EXHAUSTED`) escalate differently from transient failures.
**Mechanism**: `grep -c` on pipeline log fail entries, cross-referenced with gate-stop classifier.

### 2. Stalls (`detect_stalls`)
**What it catches**: Stale heartbeats — last `orchestrator-waiting` or `watchdog|alive` entry exceeds configured thresholds.
**Severity**: 0 (fresh) → 1 (WARN, >300s) → 2 (KILL, >900s) → 3 (KILL+RESTART, >1800s).
**Mechanism**: `_last_entry_age_secs` computes seconds since last relevant heartbeat entry.

### 3. Zombies (`detect_zombies`)
**What it catches**: Unresolved `|waiting|` entries with no matching terminal (`done`/`fail`).
**Severity**: 0 → 1 (WARN) → 2 (KILL, >900s).
**Mechanism**: State-machine walk across pipeline log — each `waiting` without a matching terminal increments zombie count.

### 4. Loops (`detect_loops`)
**What it catches**: Excessive `decision|loop-back` counts in heartbeat log vs configured caps.
**Severity**: 1 (WARN) → 3 (KILL+RESTART for rogue loops, exhaustion gates).
**Mechanism**: `grep -c` on loop-back markers, compared to `FLEET_LOOP_WARN_CAP` / `FLEET_LOOP_KILL_CAP`.

### 5. Abandonment (`detect_abandoned`)
**What it catches**: Pipeline log exists but no `META|outcome` after threshold hours.
**Severity**: 1 (WARN, >1hr) → 3 (KILL+RESTART, >4hr).
**Mechanism**: Pipeline log mtime age, cross-checked for outcome marker absence.

### 6. Flow Failures (`detect_flow_failures`)
**What it catches**: `retry|flow-sh|fail` entries in heartbeat log — flow.sh API failures.
**Severity**: 1 (WARN, 1 failure) → 2 (KILL, 2+ failures).
**Mechanism**: `grep -c` on heartbeat log flow-sh fail patterns.

### 7. Auto-Mode Blocks (`detect_auto_mode_blocks`)
**What it catches**: `check-approval|fail` in pipeline log + denial patterns in agent output logs.
**Severity**: 1 (WARN, 1 block) → 2 (KILL, 2+ blocks).
**Mechanism**: Combined pipeline log + agent output log pattern matching.

### 8. Tool Errors (`detect_tool_errors`)
**What it catches**: Deduplicated tool-call errors in `{tid}-tool-errors.log`.
**Severity**: 1 (WARN, 1–2 errors) → 2 (KILL, 3+ errors).
**Mechanism**: `sort -u` dedup, `wc -l` count against caps.

### 9. Planner Feedback (`detect_planner_feedback`)
**What it catches**: Uncollected `META|planner-feedback` entries in pipeline logs.
**Severity**: 1 (WARN, uncollected feedback found).
**Mechanism**: `grep -l` for feedback markers, cross-referenced with feedback output directory for collection status.

### 10. Blocked-by Resolution (`detect_blocked_by`)
**What it catches**: Tickets whose manifest `blocked_by` tickets are all done.
**Severity**: 1 (WARN, unblocked ticket — ready to proceed).
**Mechanism**: Reads `blocked_by` from the ticket's manifest and checks each blocker with `ticket_pipeline_merge_state`. Since fleet 0.139.17 a ticket is "unblocked" only when every blocker is done (before: any one). The finding starts nothing.

### 11. Initiative Dispatch (`detect_initiative_dispatch`)
**What it catches**: `state:execution` epics with undispatched planned child tickets. Since fleet 0.139.17 also `N lost: <EPIC>(n)` (severity 1) for a dispatched child that lost its queue entry before it ever started, and `N waiting: <EPIC>(n)` (severity 0) for children queued to wait for their blockers. A stopped epic gives neither.
**Severity**: 1 (WARN, undispatched or lost tickets found).
**Mechanism**: Reads the epic and ticket manifests, cross-referenced against the spawn queue for already-dispatched children. With `FLEET_AUTO_DISPATCH=true` an undispatched or lost child runs the auto sweep.

### 12. Epic Branch Ready (`detect_epic_branch_ready`)
**What it catches**: Directive-carrying `state:execution` epics whose planned children are all Done — the epic is ready for its integration PR.
**Severity**: 1 (WARN, ready epic with no integration PR yet).
**Actuation**: When `FLEET_EPIC_AUTO_PR=true`, the detector calls `epic_branch_open_pr` once per repository the epic branch was created in (the same repo set dispatch's precondition iterates — shared `_fleet_repos_under_root` enumeration, not a re-guess). With actuation off (default) the finding is reported but no PR opens. Repeated cycles are no-ops via `epic_branch_open_pr`'s existing-PR idempotency check. The integration PR is **never auto-merged** under any configuration — merging stays a permanent human gate enforced by two independent guards. Its body lists the children the pipeline merged into the epic branch under the `auto`-mode epic-child rule ("Children merged by the pipeline": ticket, worst outcome, pull request number; fixed words and digits only, taken from each child's `META|merge-rule|info|epic-child:` line). It is written when the PR opens and never updated; a PR a person opens by hand has no such section.
**Readiness**: Delegated to the canonical `epic_branch_children_done` helper — no independent inline evaluation. This codebase has exactly one implementation of "are all of this epic's children Done".

### 13 to 19. Report-only engines

These seven never score above 1 (WARN): none of them leads to a kill or a restart. Details of each: `fleet-controller/CLAUDE.md`, "Detection engines".

| # | Engine | What it reports |
|---|--------|-----------------|
| 13 | `detect_runaway_calls` | More tool calls in the open spawn bracket than `FLEET_RUNAWAY_CALL_THRESHOLD` (default 300). |
| 14 | `detect_workspace_config` | Fleet-wide: the pipeline log directory is missing, not a directory or unreadable. |
| 15 | `detect_human_hold` | A ticket that waits for a person (`held: human` outcome), or a `META\|human-hold` record the parser rejected. A louder notice for a long wait comes from `fleet_notify_hold`, never from the severity. |
| 16 | `detect_observer_findings` | A `HIGH` finding of the observer sidecar in the open spawn bracket. |
| 17 | `detect_worker_api_errors` | A `META\|worker-api-error` line in the open spawn bracket (a turn that ended on an API error). |
| 18 | `detect_stalled_approved_children` | Fleet-wide: an approved child of a dispatch-eligible epic at Ready, Approve, Review or UAT with no live worker and no queue entry; a not-ready child only when stale or blocking a sibling. Queues a resume only with `FLEET_AUTO_RESUME_STALLED=true`. |
| 19 | `detect_outbox_staleness` | A ticket's outbox entry that a board has not taken for longer than `FLEET_OUTBOX_STALE_THRESHOLD_SECS` (default 3600), or a `META\|board-dead-letter` marker (a lost board update). |

### Detection Output Format

```json
{
  "pipelines": [
    {
      "tid": "CRE-101",
      "phase": "IMPLEMENT",
      "severity": 2,
      "elapsed_secs": 947,
      "anomalies": "stall:947s flow-fail:2"
    }
  ],
  "fleet_wide": [
    {"code": "undispatched", "count": 3, "initiative": "INIT-42"}
  ],
  "summary": {
    "total": 5,
    "healthy": 2,
    "warn": 1,
    "kill": 1,
    "restart": 1
  }
}
```

## Intervention Safety Model

### Severity Escalation

```
OBSERVE (sev=0) → WARN (sev=1) → KILL (sev=2) → KILL+RESTART (sev=3)
```

| Severity | Code | Action |
|----------|------|--------|
| 0 | OBSERVE | Log detection, no action |
| 1 | WARN | Write alert to dashboard and heartbeat, no destructive action |
| 2 | KILL | Verified escalation — see below |
| 3 | KILL+RESTART | Kill + spawn new pipeline (if auto-restart enabled and under cap; at the cap: kill, no new pipeline) |

### Owned Worker Lifecycle

Fleet controller **owns** each worker it spawns — the same pattern OTP, systemd, and Kubernetes converged on: whoever starts a worker holds its handle and is the sole authority that can declare it dead, with fencing so a superseded worker's side effects are rejected rather than trusted to stop.

#### Run Registry (`{tid}-run.json`)

A per-ticket JSON file written at spawn, containing:
- `tid`: Ticket identifier
- `pid`: Worker process ID (0 sentinel = "being spawned")
- `generation`: Monotonic integer, starts at 1, incremented on every restart
- `started_at`: ISO 8601 timestamp
- `reason`: Spawn reason (dispatch, auto-restart, manual)

Per-ticket files avoid shared-file write races across concurrent spawns and match the existing per-ticket log/heartbeat convention.

**Location**: `{state_dir}/{tid}-run.json` (workspace-relative, survives reboot)

#### Verified Kill Escalation

Sequence, executed by `fleet_kill_pipeline` in `fleet-intervene.sh`:

1. **Stop-files**: Touch `{tid}-pinger-stop` + `{tid}-watchdog-stop` (signals cooperative shutdown)
2. **Grace period**: Wait `FLEET_KILL_GRACE_SECS` (default 10s) for cooperative exit
3. **PID check**: `kill -0` on registry PID — if gone, worker cooperated; finalize and fence
4. **PID-reuse guard**: Before signalling, corroborate PID ownership (process start-time newer than registry `started_at`, or cmdline match). On mismatch, downgrade to `kill-unverified` — do NOT signal
5. **SIGTERM**: Send TERM, wait grace period, check again
6. **SIGKILL**: If still alive, send KILL, brief wait, final check
7. **Finalize**: Write `META|outcome` ONLY after PID confirmed gone
8. **Fence**: Write `{tid}-fence` marker recording the killed generation

If PID never confirms (survives SIGKILL), emit `kill-unverified` WARN — do NOT finalize as `stopped`.

In a two-user deployment steps 3 to 6 go through the spawner (`bin/spawner-run`): the workers it holds for the ticket are signalled by handle (SIGINT, SIGTERM, SIGKILL), no pid is used, and a worker is gone only when the spawner says so. No answer from the spawner is `kill-unverified`.

#### Generation Fencing (`{tid}-fence`)

Kill writes a fence marker recording the fenced generation. `flow.sh`, which makes every stage and flag change of a ticket, consults the fence before it writes the manifest or an outbox event, and `emit_event` (`ticket-auto-pipeline/lib/events.sh`) makes the same check for its own caller. `flow.sh` calls no tracker; the tracker gets its projection later, from the outbox. The rule is `check_generation_fence` in `ticket-auto-pipeline/lib/fence-check.sh`:

| Scenario | Behavior |
|----------|----------|
| `caller_gen <= fenced_gen` | **Refuse** (exit 10, no manifest or outbox write) |
| `caller_gen > fenced_gen` | **Allow** (current generation) |
| No fence marker | **Unrestricted** (backward compatible) |
| Fenced ticket, no generation token, `FLEET_WORKER_PID` set (a fleetd worker) | **Refuse** (exit 9, fail-closed) |
| Fenced ticket, no generation token, no `FLEET_WORKER_PID` (a person at a terminal, fleetd itself) | **Allow** (non-participant, not fenced) |
| Caller has a generation, and it or the marker's is not a whole number | **Refuse** (exit 10) |

Gated behind `FLEET_FENCE_ENFORCE=true` (default). Set to `false` for emergency rollback.

**Location**: `{state_dir}/{tid}-fence`

### Rollback

| Emergency | Flag | Effect |
|-----------|------|--------|
| Kill escalation misbehaving | `FLEET_KILL_VERIFY=false` | Falls back to stop-file-only (pre-escalation behavior) |
| Fencing blocking legitimate mutations | `FLEET_FENCE_ENFORCE=false` | Disables all fence checks in flow.sh |
| Dry-run mode | `FLEET_DRY_RUN=true` | No signals, no outcomes, no fences — prints planned actions |

## Dispatch Flow

`fleet_dispatch_initiative` is the single repeatable campaign command: run it
any time, and it resumes dead/incomplete child pipelines, enqueues the
newly-unblocked next wave, and skips what is queued/running/done. Consecutive
calls converge (second call enqueues/resumes zero when nothing changed).
In a managed deployment it returns 4 and writes nothing: the dashboard starts
an initiative.

1. **Initiative validation**: queries Linear for the epic, verifies `state:execution` label; stop-file gate (only `--resume` clears)
1a. **Epic branch (Step 1.5)**: ensures the epic's branch in every repository under `REPOS_ROOT`. A branch that cannot be ensured stops the dispatch with `EPIC_BRANCH_UNAVAILABLE` on stdout and stderr; so does a host where ticket-auto-pipeline's `lib/epic-branch.sh` is not loaded, when the epic's manifest names a branch (an epic with no Branch Directive gets a warning and goes on)
2. **Campaign reconcile (Step 1.75)**: runs the shared `fleet_reconcile_orphans` scoped to ALL of the epic's children (`FLEET_RECONCILE_TIDS` = every child identifier from the epic query, regardless of label/state — a mid-flight child is not in Backlog), re-enqueueing incomplete pipelines with reason `campaign-resume from {epic}` (`FLEET_RECONCILE_EPIC`). Dry-run propagates via `FLEET_RECONCILE_DRY_RUN`. Killed pipelines are resumable: `fleet_ticket_terminal_state` classifies a `stopped: fleet-kill` outcome as `incomplete` unless the current run (the lines from the last `META|run-id` on) carries a `|META|gate-stop|fail|` line. The startup path sets none of these envs and stays global.
3. **Child enumeration**: Finds child tickets with `planned` label + `Backlog` state
4. **Dependency resolution**: For each id in the child manifest's `blocked_by`, checks the blocker with `ticket_pipeline_merge_state` (its log, its pull request, and `Canceled` in its manifest). A child with a blocker that is not done is queued to wait when the running fleetd can hold it, and skipped otherwise (see "Waiting children" below). Neither is silent
4a. **Lost children**: a child that was dispatched (`dispatch: true` with a `dispatched_at` stamp) but never started and has no queue entry is queued again. See "Waiting children" below
5. **Capacity check**: **live-only** — `_active_pipeline_count` counts a no-outcome pipeline log only when its worker is pgrep-live or run-registry-alive (registry liveness verifies `/proc/<pid>/stat` start time against the registry's `started_at` — a reused PID reads as dead — falling back to `kill -0` when `/proc` is unavailable); an outcome-bearing log also counts active when the worker survived (a kill outcome written before the kill was verified does not free the slot). Dispatch additionally reserves `_fleet_queued_count_for_epic` slots for the epic's own pending queue entries (`planned-dispatch` or `campaign-resume from {epic}`). A dead log never consumes a slot. The monitor loop's consume path uses the same helper, so fleetd and the monitor agree on capacity — **bounded by their slot sources**: fleetd counts the workers in its own child table (the exporter and the observer, which are in that table too, take no slot), the monitor counts pgrep/registry evidence. With both consumers active on one host, fleetd does not count monitor-spawned workers it never adopted, so combined spawns can transiently exceed `FLEET_MAX_CONCURRENT` by the monitor's concurrent count; the helper removes the dead-log jam but does not unify the two slot sources.
6. **Queue write**: Appends JSONL entries to spawn queue under `flock` serialization; the append itself re-checks the tid under the lock and skips an already-queued entry (idempotent win — the check-then-act `_queue_has_ticket` callers run outside the flock, the append is the last line of defense)
7. **Summary**: last stdout line is `fleet_dispatch: resumed N | dead-lettered N | blocked N | enqueued N ticket(s) for {epic}` (dry-run: `[DRY-RUN] would resume N | blocked N | would enqueue N ...`). Since fleet 0.139.17 it also has `| waiting N`, `| requeued N` and `| person-start N`, each only when it is not 0, before the `enqueued` part; `blocked N` counts only children left out of the queue. `POST /dispatch` parses the per-tid lines into `resumed`/`blocked`/`waiting`/`requeued` arrays alongside `queued`, and scans both streams for gate-stop markers (`EPIC_BRANCH_UNAVAILABLE`, `epic-branch: failed to push`) — a match sets the response's `gate_stop` key and replaces `message` with that line, since gate-stops return rc 0 and would otherwise read as a clean no-op

### Waiting children (fleet 0.139.16 and 0.139.17)

A child whose blockers are not all done is queued with `wait_for_blockers: true` and the reason `planned-dispatch from <EPIC>`, and its manifest is stamped `dispatch: true`. The dispatch prints `  waiting <TID> (queued; waits for <B>: <why>)`. fleetd keeps the entry in the queue. It uses no slot. fleetd starts it when every blocker is done by `ticket_pipeline_merge_state`, in every deployment. So one person's dispatch starts a whole chain in order, with `FLEET_AUTO_DISPATCH` off. Waiting entries are queued outside `FLEET_MAX_CONCURRENT`; fleetd applies the limit when it starts them.

The dispatch writes a waiting entry only when the running fleetd can hold one. It asks once per call, at the first blocked child, in this order:

1. fleetd's own `POST /dispatch` passes the fixed word `--queue-waits`. It is part of fleetd's own command text and never comes from the request.
2. Otherwise `GET /health` (3 seconds) must list `queue-waits` in `capabilities`. An answer without it (an older fleetd) is a no, and no file can turn it into a yes.
3. Only when fleetd does not answer: `fleetd-queue-waits.on` in the control directory (the state directory unless `FLEET_CONTROL_STATE_DIR` is set) must name a live `fleetd/__main__.py` process with the start time the file holds. A file left by a crash, or a reused pid, is refused.

Otherwise the child is skipped as before, with `  not queued <TID> (blocked; the running fleetd does not hold waiting entries)` and one line that says why.

**Lost children.** A child is lost when it has `dispatch: true` and a `dispatched_at` stamp (ticket-auto-pipeline 0.223.19 and later write it), its stage is still `Backlog` or none, and it has no outbox, no pipeline log, no run file, no queue entry and no live worker, in an epic that is not stopped. Every dispatch queues a lost child again (waiting or ready, never with the person mark) and prints `  requeued <TID>`. A child without `dispatched_at`, and a child that ever left `Backlog`, is never lost. So a stop followed by `--resume` brings a waiting chain back.

**The ways past a wait.** `bash fleet-controller/bin/fleet-start.sh <TID>`, from a person's terminal, re-stamps the ticket's queued entry with `by: person`, a new `timestamp` and `wait_for_blockers: false`, so the ticket starts at fleetd's next queue pass whether its blockers are done or not (and with fresh loop limits, below). This plugin script is not the workspace's own `fleet-start.sh` that starts fleetd (`docs/process-supervision.md`). Cancelling the waiting ticket (`/ticket-cancel`) drops its entry with one notice. Stopping the epic purges its entries.

**What a person sees.** `GET /health` has `queue_waiting` and a `blocked` list: each waiting ticket, its open blockers with a code, and `since`. `queue_depth` counts only entries that may start. While every slot is taken the queue pass returns early and `blocked` is not refreshed. A wait that needs a person (a cancelled blocker, a closed or misdirected pull request, an unreadable list, a circle) gets one notice per ticket and code. A ticket that waits more than 24 × `FLEET_ABANDON_WARN_HOURS` gets one `LONG_WAIT` notice. The age of a wait is its queue entry's own `timestamp`, so a fleetd restart does not reset it. A waiting entry gives no `queued-wait` row in `detect_abandoned`.

**Rollback.** Before going back to a fleetd older than 0.139.16, stop each epic that has waiting entries (`GET /health` `blocked` lists them), then dispatch it with `--resume` after the downgrade. An older fleetd reads a waiting entry as a normal one and starts it at once.

### A person's start gives fresh loop limits (fleet 0.139.15)

When a fleetd that is not managed takes a queue entry with `by: person`, it writes the audit line `META|ticket-start|info|by=person epoch=<n> from-line=<l>` into the ticket's log and a row in `fleetd-starts.json`. From then on fleetd and the worker's router count `ITERATION`, `PR_FEEDBACK_CYCLE`, `RECONCILE_CYCLE` and `VERIFY_ATTEMPTS` only after line `<l>`. The worker learns the point from `FLEET_START_POINT`, which fleetd sets per spawn (ticket-auto-pipeline `lib/start-point.sh`). The entries with `by: person` come from `fleet_dispatch_initiative --by-person` (the script run from a terminal, and `POST /dispatch`), `fleet_requeue_dead_letter` and `bin/fleet-start.sh`, each only when `fleet_not_agent` holds. fleetd's own restarts, the auto sweep and a call from a Claude session reset nothing. At most `VERIFY_RESET_MAX` (default 2) resets count over the ticket's whole life, shared with `verify-attempts-reset.sh` resets. Past the cap the ticket still starts, with no reset and one notice. A managed fleetd keeps its start records in the ledger instead.

### Spawn Queue Format

```jsonl
{"tid":"CRE-101","reason":"planned-dispatch from INIT-42","timestamp":"2026-07-15T10:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}
```

Optional keys: `wait_for_blockers` (`true`: fleetd holds the entry until every blocker is done) and `by` (`person`: a person's start, which gives fresh loop limits). `by`, `timestamp` and `wait_for_blockers` are the keys a re-stamp may change (`QUEUE_CLAIM_KEYS`).

**Location**: `{state_dir}/fleet-{instance}-spawn-queue.jsonl`

### Spawn Queue Serialization

Both append (dispatch) and consume (monitor) take an exclusive `flock` on `${queue_file}.lock` with timeout `FLEET_QUEUE_LOCK_TIMEOUT` (default 5s). On timeout, the monitor skips the cycle with a WARN rather than blocking indefinitely. This eliminates the race where `_spawn_queue_consume` reads the queue, builds surviving entries in memory, then `mv`s a rewritten file over it — destroying any entry appended after the read snapshot.

## Monitor Loop

`fleet_monitor_loop` runs detection + intervention continuously:

```
while stop-file absent:
    data = fleet_detect_all(workspace)
    fleet_render_dashboard(data)
    fleet_write_report(data)
    for pipeline in data.pipelines:
        if severity >= 2:
            hb_fleet_action("anomaly-detected")
            if severity == 3: fleet_restart_pipeline() + _spawn_restart()
            else: fleet_kill_pipeline()
    _spawn_queue_consume(workspace, active_count)
    emit fleet-summary on state change or forced interval
    sleep FLEET_POLL_INTERVAL
```

### The monitor does not spawn

Only fleetd with `FLEETD_SPAWN_ENABLED=1` starts workers. The monitor writes every restart decision to the spawn queue, in every mode. `_spawn_queue_consume` leaves live queue entries in place for fleetd: it writes no run-registry owner record and prints one `PENDING:spawn tid=...` line per entry (to stderr inside a cycle; `fleet_monitor_loop` forwards those lines to the operator). It removes only stale entries whose pipeline log is already terminal, the same drop fleetd's consume applies. Earlier versions removed entries, wrote a PID=0 owner record and printed `ACTION:spawn-*` lines that nothing acted on, so queued tickets disappeared without running.

### State-Transition Gating

Fleet-summary heartbeats are emitted only on state change OR forced interval (`FLEET_SUMMARY_INTERVAL_CYCLES`, default 10). This prevents noisy repeated heartbeats when fleet health is stable while still guaranteeing periodic baseline emissions.

## Feedback Pipeline

`fleet-feedback.sh` aggregates `META|planner-feedback` entries from pipeline logs:

1. Scans all `{tid}-pipeline.log` files for `META|planner-feedback` entries
2. Groups by `{initiative-id}` (extracted from feedback text or ticket labels)
3. Computes confidence drift: actual outcomes vs planner predictions
4. Writes structured JSON to `$REPOS_ROOT/.ticket-auto/initiatives/{ID}/feedback/{rundate}.json`

## Durable State Reference

All persistent state is workspace-relative — survives host reboot:

| File | Purpose | Format |
|------|---------|--------|
| `{state_dir}/fleet-{instance}-spawn-queue.jsonl` | Pending dispatches | JSONL, `flock`-serialized |
| `{state_dir}/fleet-{instance}-controller-stop` | Graceful shutdown signal | Empty sentinel file |
| `{state_dir}/ticket-auto-{tid}-pinger-stop` | Background pinger shutdown | Empty sentinel file |
| `{state_dir}/ticket-auto-{tid}-watchdog-stop` | Background watchdog shutdown | Empty sentinel file |
| `{state_dir}/{tid}-run.json` | Worker ownership record | JSON: tid, pid, generation, started_at, reason |
| `{state_dir}/{tid}-fence` | Generation fence marker | JSON: tid, fenced_generation, fenced_at |
| `{state_dir}/{tid}-last-generation` | Preserved last-known generation (written before a stale registry entry is deleted) | JSON: generation |
| `{state_dir}/fleet-{instance}-spawn-queue-dead-letter.jsonl` | Entries that could not be enqueued or restarted | JSONL, human-readable and replayable |
| `{state_dir}/fleetd-starts.json` | A person's start records, not managed (control directory with `FLEET_CONTROL_STATE_DIR`; a worker cannot write it only with the two-user split). Written from the first person's entry on; a row counts only when the log holds the matching audit line | JSON, written and read by fleetd only |
| `{state_dir}/fleetd-queue-waits.on` | Says that the running fleetd holds waiting entries; written at start, removed at exit (control directory with `FLEET_CONTROL_STATE_DIR`) | `FLEETD_PID=` and `FLEETD_START=` lines |
| `{state_dir}/fleetd-ticket-cap` | The ticket cap, changed while fleetd runs (control directory with `FLEET_CONTROL_STATE_DIR`). Written from outside fleetd | One whole number from 1 to 99 |
| `{state_dir}/fleetd-ticket-cap.last` | The last good cap fleetd read | One whole number, written by fleetd only |
| `{state_dir}/fleetd-marketplace.json` | Written at fleetd's start while `ticket-auto-pipeline` is installed from another marketplace than fleet-controller, or than the one workers enable (control directory with `FLEET_CONTROL_STATE_DIR`). The dashboard reads it | JSON: `pid`, `pipeline`, `expected`, `why` (`fleet` or `workers`), `noticed`, `at` |

`state_dir` resolves to `FLEET_STATE_DIR` (env var) or falls back to the workspace directory.

## Ticket cap

fleetd works at most `FLEET_MAX_CONCURRENT` tickets at once. The file `fleetd-ticket-cap` changes that number while fleetd runs. It is in the control directory: `FLEET_CONTROL_STATE_DIR` when that is set, else the state directory.

- **Content.** One whole number from 1 to 99, with or without a line break at the end. Nothing else, and at most 16 bytes.
- **How to write it.** Write a new file in the same folder and rename it to `fleetd-ticket-cap`. It must be a regular file, not a link, that fleetd's user can read (mode 0644 is right).
- **Lower cap.** No worker is ended. fleetd starts no new ticket until fewer tickets than the cap are being worked.
- **Higher cap.** fleetd starts more queued tickets at its next cycle.
- **Missing or bad file.** fleetd keeps the last good number and logs the reason once. It keeps that number in `fleetd-ticket-cap.last`, so a restart does not bring the start value back.
- **Deleting the cap file does not lift a cap.** The last good number outlives a restart of fleetd, in `fleetd-ticket-cap.last`. To lift a cap, write a higher number to `fleetd-ticket-cap`.
- **The environment value is the start value, not an upper bound.** A number in the file may be higher than `FLEET_MAX_CONCURRENT`, up to 99.
- **Back to the start value.** Remove both files and restart fleetd. Only a person does this; to change the cap, write a number.
- **No file was ever written.** The cap is `FLEET_MAX_CONCURRENT`, as before.

`fleet_dispatch_initiative` and the monitor use the same number. `GET /health` shows it as `max_concurrent`, and lists `ticket-cap` in `capabilities`.

In a two-user deployment only control can write the control directory. With one user a worker can write the file, so there it is a setting and not a protection.

## Configuration

All settings use `${VAR:-default}` pattern for env-var overrides:

### Detection Thresholds

| Variable | Default | Description |
|----------|---------|-------------|
| `FLEET_POLL_INTERVAL` | 30 | Seconds between monitor cycles |
| `FLEET_STALL_WARN_SECS` | 300 | Stale heartbeat threshold for WARN |
| `FLEET_STALL_KILL_SECS` | 900 | Stale heartbeat threshold for KILL |
| `FLEET_STALL_RESTART_SECS` | 1800 | Stale heartbeat threshold for KILL+RESTART |
| `FLEET_ABANDON_WARN_HOURS` | 1 | Abandonment threshold for WARN |
| `FLEET_ABANDON_KILL_HOURS` | 4 | Abandonment threshold for KILL+RESTART |
| `FLEET_ZOMBIE_SECS` | 900 | Unresolved waiting entry threshold |

### Intervention Control

| Variable | Default | Description |
|----------|---------|-------------|
| `FLEET_MAX_RESTARTS` | 2 | Max automatic restarts before giving up |
| `FLEET_AUTO_RESTART` | true | Automatic restarts enabled by default; set `false` to opt out Where the pipeline's `config.sh` was sourced (every path through `fleet-dispatch.sh`), and always with two users, unset is `false`: set `true` for crash recovery |
| `FLEET_DRY_RUN` | false | Interventions logged, not executed |
| `FLEET_MAX_CONCURRENT` | 3 | Max tickets worked at once: the value fleetd starts with, not an upper bound. A number in `fleetd-ticket-cap` replaces it (see "Ticket cap") |
| `FLEET_KILL_GRACE_SECS` | 10 | Wait for cooperative shutdown before SIGTERM |
| `FLEET_KILL_VERIFY` | true | Fall back to stop-file-only kill when false |

### Fencing & Durable State

| Variable | Default | Description |
|----------|---------|-------------|
| `FLEET_FENCE_ENFORCE` | true | Enable generation fencing in flow.sh |
| `FLEET_STATE_DIR` | (workspace) | Durable state directory |
| `FLEET_QUEUE_LOCK_TIMEOUT` | 5 | Spawn queue flock timeout |
| `FLEET_INSTANCE_ID` | default | Namespace for multi-instance isolation |
| `FLEET_SUMMARY_INTERVAL_CYCLES` | 10 | Cycles between forced fleet-summary heartbeats |
| `FLEET_RECONCILE_TIDS` | (unset) | Space-separated tid scope for `fleet_reconcile_orphans`; unset = global scan (startup path) |
| `FLEET_RECONCILE_EPIC` | (unset) | Re-enqueue reason `campaign-resume from {epic}` instead of `orphan-reconciliation` |
| `FLEET_RECONCILE_DRY_RUN` | (unset) | Non-empty (not `0`/`false`) = dry run: report intents, write nothing |

## Dependency Bridge

Fleet controller depends on two libraries defined in `ticket-auto-pipeline/`:
- `linear-api.sh` — GraphQL API client (used by `fleet-dispatch.sh` for Linear queries)
- `heartbeat.sh` — Heartbeat log helpers (used by `fleet-monitor.sh`, `fleet-dashboard.sh`, `fleet-intervene.sh`)

These are sourced from `~/.claude/skills/lib/` (synced by the ticket-auto-pipeline SessionStart hook). Fleet controller does not maintain its own copies — it bridges to the canonical sources.

## Crash Recovery

- **Monitor loop**: Exits on stop-file detection. Cron or a watcher restarts it.
- **Spawn queue**: Survives reboot (workspace-relative). Entries are consumed idempotently — re-dispatching an already-queued ticket is a no-op.
- **Run registry**: Written at spawn. At restart, prior generation is read to compute the next increment.
- **Fence markers**: Persist until cleared by a new generation spawn. Ensure zombie mutations are blocked even across controller restarts.
- **Pipeline logs**: Fleet controller reads pipeline logs; it never writes to them except for intervention markers (`META|fleet-intervention`, `META|outcome`, `META|kill-unverified`).

### fleetd's own restart is externally supervised

fleetd does not supervise itself — a crashed daemon is restarted by the host's
init system, not by fleetd. See [Process Supervision](process-supervision.md):
a shipped systemd unit (`Restart=always`, bounded `RestartSec`) is the primary
path, with a documented cron-watchdog fallback for non-systemd hosts. The
existing single-instance `flock` guard composes with both: a supervisor
restart racing a still-shutting-down instance fails the lock instead of
running two supervisors.

### Startup orphan reconciliation

A worker that dies *while fleetd is down* leaves a stale run-registry entry
that `scan_workers` deletes — without this step the ticket would be silently
lost. Once at startup, immediately after worker adoption and before the first
detection cycle, fleetd runs `fleet_reconcile_orphans` (bash,
`fleet-controller/lib/fleet-reconcile.sh`):

1. Glob every `{tid}-pipeline.log` in the state dir (scoped by
   `FLEET_RECONCILE_TIDS` when set — dispatch passes an epic's children; the
   startup path leaves it unset and scans globally).
2. Skip tickets with an adopted-live worker (the just-adopted set is passed
   in) or an unconsumed spawn-queue entry.
3. Classify the rest read-only (no Linear/gh calls): `done` (terminal outcome
   or gate-stop), `gate-held` (waiting on the human), `incomplete` (mid-flight).
   A `stopped: fleet-kill` outcome classifies `incomplete` — kill is a pause,
   the stop-file pin is the stop — unless a gate-stop marker exists. A
   gate-stop marker counts only in the current run (from the last
   `META|run-id` line on): a run that crashed after a person resumed an
   earlier gate-stop is `incomplete`.
4. Re-enqueue `incomplete` tickets via the shared `_fleet_queue_append`
   (same flock/retry/dead-letter logic as normal dispatch). Entries carry no
   branch/epic context — the re-spawned `ticket-auto` resolves or rehydrates
   its own, exactly as for any other re-invocation. Entry reason is
   `orphan-reconciliation` on the startup path, `campaign-resume from {epic}`
   when `FLEET_RECONCILE_EPIC` is set. `FLEET_RECONCILE_DRY_RUN` prints
   would-resume/would-dead-letter lines and writes nothing.
5. Restart counting and the cap use the **existing**
   `fleet_can_restart`/`_count_restarts`/`FLEET_MAX_RESTARTS` mechanism — a
   live-reap restart and an orphan restart are the same event type and share
   one counter. At the cap the ticket is dead-lettered with reason
   `orphaned-after-max-restarts` instead of looping forever, unless flow.sh
   holds the ticket's lock: it is then judged again at the next reconcile.

A reconciliation failure logs and continues — it never blocks daemon startup.

With two users (a deployment file, 0.132.0) the logs are scanned in the log
directory, and an `incomplete` ticket is queued only when fleetd's own record
says it was started before. Otherwise one line names it and a person dispatches
its epic; with no answer from the record fleetd asks again after 60 seconds,
then up to every 15 minutes. A scan with an epic scope is a person's dispatch
and asks for no record. See `control-trust-debt.md` section 13c.

### Stop pins every child that could otherwise resume

`fleet_stop_initiative` resolves the epic's children from Linear (light
`issue(id) { children { nodes { identifier } } }` query) and:
- **purges** queue entries whose reason matches `planned-dispatch from
  {epic}` OR `campaign-resume from {epic}` (space-terminated match), or
  whose tid is one of the resolved children;
- **kills** running workers whose run-registry reason matches the same
  alternation, or whose ticket is one of the resolved children (a child
  started by the orphan reconcile or by a person has another reason);
- **pins** — the stop-file `tickets` array is the union of purged, killed,
  and every child whose pipeline log classifies `incomplete` (fallback when
  the classifier is unavailable: log exists without `|META|outcome|`).

A stop with an empty queue and no live workers therefore still pins its
mid-flight children — the `tickets: []` gap that once let an orphan be
re-adopted after a stop. A children-query failure degrades with a warning;
the stop never aborts on a Linear outage. The child set is then every
pipeline log in the workspace: every incomplete one is pinned, queue
entries are purged by that list, and a worker is killed by its run reason
only, because the list names other epics' tickets too.

### fleetd's consume check mirrors the bash classifier

`_consume_queue_locked` (supervisor.py) evaluates each queue entry's
pipeline log with `_log_reached_terminal` — the Python mirror of the
resume-relevant rules in `fleet_ticket_terminal_state` (a completed outcome
and a dead-letter are terminal; a kill outcome, a `held: <kind>` outcome, a
`stopped: gate-stop` outcome and a `stopped: exit <n>` outcome are not: the
last two are `gate-stopped`, resumed only under an explicit epic scope).
The raw `|META|outcome|` grep it replaces would have dropped the
campaign-resume entries the classification fix produces. Keep the two in
sync: both sides carry cross-referencing comments.

A queue entry with `override_terminal: true` bypasses this check on both
sides — `_consume_queue_locked`'s call to `_log_reached_terminal` and
`fleet-monitor.sh`'s `_spawn_queue_consume` call to
`fleet_ticket_terminal_state` both look for the field on the entry itself
before classifying, not inside the classifier. Only the explicit
`fleet_requeue_dead_letter` helper (`fleet-dispatch.sh`) sets it; normal
dispatch and reconciliation never do. Without the field, both consume paths
classify exactly as before — dead-letter is still permanently terminal. See
"Dead-lettered tickets are surfaced" below for the operator-facing replay
procedure this exists for (GitHub #332).

### Generation continuity across stale-registry deletion

Before `scan_registry` deletes a stale `{tid}-run.json` (dead PID or
unverifiable ownership), it preserves the entry's `generation` to
`{tid}-last-generation` in the same state dir. The next spawn computes
`generation = max(fence's fenced_generation, registry generation,
preserved last-known generation) + 1` — so a reconciled re-spawn continues the
existing generation sequence instead of restarting at 1. This continuity
holds on the fleetd path (fleetd computes the generation itself); the
cron/monitor path trusts the queue entry's `generation` field, which writers
always emit as 1 — a monitor-spawned restart of a fenced ticket runs at
generation 1 and IS rejected by `fleet-generation-fencing`.

### Dead-lettered tickets are surfaced

Every dead-letter write (queue-contention-exhausted from the append path,
orphaned-after-max-restarts from reconciliation — or, when
`_fleet_dead_letter_reason` recognizes the EXEC-phase-silent-exit-after-a-
clean-Task-return signature described in GitHub #331, the more specific
`exec-silent-exit-after-subagent-return`) also emits a structured line
— `fleet-dead-letter|tid=<TID>|reason=<REASON>` — and the reconciliation path
writes a `META|dead-letter|warn|reason=<REASON>` marker to the ticket's own
pipeline log. The dead-letter file is human-readable, but **do not** feed its
lines back through plain `_fleet_queue_append` — a fresh entry appended that
way is accepted onto the queue and then silently dropped the moment either
consume loop reads it, because the ticket's own pipeline log still ends in
that `META|dead-letter` marker and `_log_reached_terminal` /
`fleet_ticket_terminal_state` correctly (and permanently) classify it as
terminal. The queue empties, no worker spawns, and nothing distinguishes
that outcome from a successful requeue (GitHub #332).

**To actually requeue a dead-lettered ticket**, feed the dead-letter line
through `fleet_requeue_dead_letter <entry_json> <queue_file>`
(`fleet-dispatch.sh`) instead of `_fleet_queue_append` directly. It stamps
`override_terminal: true` onto the entry before appending — a field both
consume paths check for and bypass the terminal-state guard on, precisely
for this entry, without weakening the guard for anything else still on the
queue. In a managed deployment it also writes `by: person` and the time of the
call, which make it a person's new start:

```bash
source fleet-controller/lib/fleet-dispatch.sh
tail -1 "${state_dir}/fleet-default-spawn-queue-dead-letter.jsonl" \
  | while read -r entry; do
      fleet_requeue_dead_letter "$entry" "${state_dir}/fleet-default-spawn-queue.jsonl"
    done
```

The requeued run gets a fresh generation the normal way (fleetd/the monitor
resolve it at spawn time, same as any other entry) — `override_terminal`
only affects the terminal-state check, nothing else about how the entry is
consumed. Once the new run produces its own terminal outcome (a fresh
`META|outcome` or `META|dead-letter` line), that becomes the ticket's new
last line and governs future consume decisions normally; the override is
per-entry, not sticky.

Every drop and every bypass is logged with a structured, greppable marker so
a silent one never happens again: a stale entry dropped as terminal prints
`fleet-stale-queue-drop|tid=<TID>|reason=pipeline-log-terminal` (fleetd
stdout, or the monitor's `FLEET_LOG_FILE` for the cron/monitor path); an
override bypass prints `fleet-requeue-override|tid=<TID>`. No shipped
consumer scans dead-letters yet (`/ticket-overseer` does not); wire one
before assuming visibility. A permanently-stuck ticket no longer sits
silently on disk, but it needs an operator (or a future dashboard) to see
it.

## Related Docs

- [Process Supervision](process-supervision.md) — systemd unit + cron watchdog fallback for keeping fleetd itself running
- [Fleet-controller robustness critique](fleet-controller-robustness-critique-2026-07-15.md) — deep-dive analysis of pre-escalation gaps
- [Root CLAUDE.md](../CLAUDE.md) — marketplace-wide conventions
- [ticket-auto-pipeline CLAUDE.md](../ticket-auto-pipeline/CLAUDE.md) — pipeline-level guidance
