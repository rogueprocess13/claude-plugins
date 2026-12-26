# fleet-controller

Parent orchestrator above `ticket-planner` and `ticket-auto-pipeline`. Dispatches planned tickets from initiative epics, watches every running pipeline via 16 detection engines, kills and restarts stuck runs, and feeds execution results back to the planner.

**Bash-only — zero Claude agents.** Every detection and intervention is a deterministic script. Nothing here reasons; it measures and acts on thresholds.

## When you need this

You don't need the fleet controller to run tickets — `/ticket-auto CRE-47` works on its own. You need it when:

- You want **many tickets running unattended** rather than one at a time
- Runs **hang** and you want them detected and restarted without watching a terminal
- You're executing a **planner initiative** and want its tickets dispatched in dependency order
- You want the planner to **learn from what actually happened** during execution

## Install

```bash
# Add the marketplace first (one-time)
claude plugin marketplace add willard-pro/claude-plugins

# fleet-controller depends on libraries from ticket-auto-pipeline — install both
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
claude plugin install fleet-controller@willard-pro-claude-plugins
```

`ticket-auto-pipeline` is a hard dependency: fleet-controller sources `linear-api.sh` and `heartbeat.sh` from it rather than keeping its own copies. See [Dependency bridge](#dependency-bridge).

**Install every plugin from the same marketplace.** A plugin named `ticket-auto-pipeline` is also published in a public marketplace. On a host that runs fleet-controller, install the pipeline from the marketplace you installed fleet-controller from, and do not add the public one. With two copies, both write `~/.claude/skills`, and fleetd's workers enable the pipeline under the marketplace name in `FLEET_WORKER_PLUGIN_MARKETPLACE` (default `willard-pro-claude-plugins`), so a pipeline from another marketplace is not loaded in a worker.

fleetd checks this at each start. When the pipeline it resolves comes from another marketplace than fleet-controller, or than the one workers enable, it writes one warning line to its log, sends one Slack notice, and shows a `Marketplace:` line on the dashboard and `marketplace_mix` in `GET /health`. It still starts. To fix it: `claude plugin uninstall ticket-auto-pipeline@<other marketplace>`, install it from the marketplace fleet-controller came from, start one new session so the scripts sync, and restart fleetd. If you added the marketplace under another name, set `FLEET_WORKER_PLUGIN_MARKETPLACE` to that name.

## Quickstart

**1. Confirm the pipeline is configured.** Fleet controller reads the same environment as `ticket-auto-pipeline` (`LINEAR_API_KEY`, `REPOS_ROOT`, and the pipeline logs). If `/ticket-env-check` passes, you're set — there is nothing extra to configure.

**2. Look before you touch anything:**

```
/fleet-controller status
```

One-shot health dashboard for every active pipeline. Read-only — it never intervenes. Run this first.

**3. Start supervising, in dry-run mode:**

```bash
FLEET_DRY_RUN=true
```

```
/fleet-controller monitor
```

Detection runs and interventions are **logged but not executed**. Watch a few cycles and confirm the decisions it *would* make are ones you'd want.

**4. Go live** once the dry-run output looks right — unset `FLEET_DRY_RUN`.

> **`FLEET_DRY_RUN` is conservative by default** (`false` = interventions execute). Crash/orphan restarts are **enabled by default**; detection-driven KILL+RESTART needs `FLEET_AUTO_RESTART=true` set explicitly (unset, it degrades to KILL). Both are capped at `FLEET_MAX_RESTARTS` (default 2). For kill-only operation, set `FLEET_AUTO_RESTART=false`.

## Modes

| Command | What it does |
|---------|-------------|
| `/fleet-controller status` | One-shot health dashboard + markdown report. Read-only. |
| `/fleet-controller monitor` | Continuous detection loop with automated intervention. Does not start workers: queued tickets run only under fleetd with `FLEETD_SPAWN_ENABLED=1`. |
| `/fleet-controller intervene <TICKET_ID>` | Manually kill or restart one pipeline. |
| `/fleet-controller dispatch <INITIATIVE_ID>` | Queue an initiative's planned tickets for execution. |
| `/fleet-controller feedback` | Aggregate execution results back to the planner. |

Two companion skills:

| Command | What it does |
|---------|-------------|
| `/fleet-controller:fleet-env-check` | Validates the env vars, CLAUDE.md fields and CLI tools fleetd needs. Read-only. |
| `/fleet-controller:fleet-features` | Lists every opt-in feature flag in the marketplace, whether it is on in this workspace and where the value comes from (env, `fleet-start.sh`, `settings.local.json`, or default), and recommends what to enable, prerequisites first. Read-only. |

### status

Renders a health table (ticket, phase, stall time, severity, anomalies) to the terminal and writes `logs/reports/fleet-dashboard.md`. Start here when something looks wrong.

Tickets that stopped without finishing are not in the health table, because no detector watches them. They are listed in a separate **Needs Attention** section with the reason and a next step: a gate-stop (for example `EXEC_NO_ARTIFACT`), an exhausted retry loop (`VERIFY_EXHAUSTED`, `PR_REVIEW_EXHAUSTED`), a non-zero exit, or a dead-letter (for example the restart cap was reached).

### monitor

Polls every `FLEET_POLL_INTERVAL` seconds (default 30). Each cycle: run all detectors, render the dashboard, and execute interventions at KILL and above.

`monitor` does **not** start workers. It leaves spawn-queue entries in place for fleetd (`FLEETD_SPAWN_ENABLED=1`) and prints one `PENDING:spawn tid=...` line per waiting entry, so a queue nobody is draining is visible. It drops only stale entries whose pipeline already finished. A KILL+RESTART also goes to the queue, so the restart happens when fleetd picks it up.

Stop it by creating the stop file it checks each cycle:

```bash
touch "${FLEET_STATE_DIR}/fleet-default-controller-stop"
```

(Replace `default` with your `FLEET_INSTANCE_ID` if you set one.)

### intervene

```
/fleet-controller intervene CRE-47             # kill, then restart if eligible
/fleet-controller intervene CRE-47 --kill      # kill only
/fleet-controller intervene CRE-47 --restart   # restart (kills first)
```

### dispatch

```
/fleet-controller dispatch INIT-42             # queue all planned child tickets
/fleet-controller dispatch INIT-42 --dry-run   # preview
```

Requires the epic manifest's `dispatch` field to be `true` (the planner stamps this one-way once all child tickets are created and verified — no Linear label involved). Finds child tickets listed in the epic manifest that aren't yet dispatched, skips any still blocked per its own manifest `blocked_by` field, and writes to the spawn queue. **Idempotent** — re-running won't double-queue.

Dispatch only *queues* work. **Only fleetd started with `FLEETD_SPAWN_ENABLED=1` executes it.** `monitor` does not start workers: it leaves queued entries in the queue for fleetd and prints a `PENDING:spawn` line for each one so you can see they are waiting.

### feedback

```
/fleet-controller feedback                       # all initiatives
/fleet-controller feedback --initiative INIT-42  # one
/fleet-controller feedback --dry-run             # preview
```

Scans pipeline logs for `META|planner-feedback`, groups by initiative, computes confidence drift (what the planner predicted vs. what happened), and writes `$REPOS_ROOT/.ticket-auto/initiatives/{ID}/feedback/{rundate}.json`. The planner ingests this on `/ticket-planner replan` — but only when the epic carries a `Regenerate` label.

## What it detects

12 engines run against every active pipeline each cycle:

| Detector | Catches | Severity |
|----------|---------|----------|
| Phase failures | `fail` entries on non-MAINTENANCE phases | WARN |
| Stalls | Stale heartbeats | WARN → KILL → KILL+RESTART by elapsed time |
| Zombies | `waiting` entries with no terminal status | WARN → KILL by age |
| Loops | Loop-back counts exceeding configured caps | KILL+RESTART |
| Abandonment | Log exists but no `META\|outcome` past threshold | WARN → KILL+RESTART |
| Flow failures | `flow.sh` retry failures | WARN (1) → KILL (2+) |
| Auto-mode blocks | Approval-check failures + denial patterns | WARN (1) → KILL (2+) |
| Tool errors | Deduplicated tool-call errors | WARN (1–2) → KILL (3+) |
| Planner feedback | Uncollected feedback entries | WARN |
| Blocked-by resolution | Tickets whose blocker is now Done | WARN |
| Initiative dispatch | Dispatch-eligible epics (manifest `dispatch=true`) with undispatched tickets | WARN |
| Epic-branch readiness | Epics with all children Done, ready to integrate | WARN |

The last four aren't failures — they're **work waiting to happen**. That's how the controller notices it should dispatch or unblock something.

### Epic walkthrough message

The epic scan also tells you when an epic can be watched as one video. The first time a scan finds every ticket of an epic Done, and at least one of them has recordings (it ran with `--record`), fleet sends one Slack message with the command:

```
bash ~/.claude/skills/lib/record-stitch.sh video --epic <EPIC>
```

Fleet renders nothing. A person runs the command from the tickets root, and the recording rules (`RECORD_ALLOWED`) apply then. The video shows each ticket as it was verified on its own branch, not the integrated epic. Turn the message off with `FLEET_EPIC_WALKTHROUGH_NOTIFY=false`.

What to know:

- "Done" is the pipeline's own record (its log and the merge record), not the tracker column.
- The message is sent at most once per epic. A mark file in the state dir, `<EPIC>-walkthrough-notify.json`, is written before the post. The dashboard, `fleet-monitor.sh` or fleetd may be the sender, whichever scans first.
- The message is a hint and can be missed. It is lost when Slack fails after the mark is written. A wiped state dir lets it be sent again. There is no message for an epic that is already at stage Done when fleet first sees it, for a ticket added to the epic after the message, or for an epic with a cancelled ticket.
- The command works without the message.

### Epic cleanup ticket

A PR review writes a finding below the fix threshold as a note and does not fix it. With `FLEET_EPIC_CLEANUP_SWEEP=true` (default `false`), fleetd turns the notes of an epic into one ticket:

1. A fleetd scan finds every ticket of the epic Done.
2. It collects the review notes of those tickets. With no note, nothing is created.
3. It creates one `chore` ticket, "Cleanup: review notes for `<EPIC>`", and attaches it to the epic.
4. The epic is not ready to integrate until that ticket is Done.

What to know:

- Only fleetd creates the ticket. The dashboard and `fleet-monitor.sh` run the same scan and create nothing. fleetd marks its own scan with `FLEETD_SCAN=1`; do not set that variable yourself.
- It needs `LINEAR_API_KEY` and `REPOS_ROOT`. The ticket starts by itself only with `FLEET_AUTO_DISPATCH=true` and one Linux user; otherwise dispatch it yourself. The epic waits either way.
- The ticket runs like any other. In `semi-auto` mode a complex cleanup ticket waits for a person's approval. A pull request with a Rough or Hard outcome waits for a person's merge.
- To let the epic go on without it, cancel the cleanup ticket (`/ticket-cancel`). Only the cleanup ticket releases its epic this way.
- When the ticket cannot be created, fleet tries again after 5 minutes and after 30 minutes. After the third failure it sends one Slack message, writes one line to `cleanup-sweep.log` in the state dir, and the epic goes on without a cleanup ticket. Nobody has to act.
- While a create is unsettled, fleet opens no integration PR for that epic. This hold applies only while the flag is on.
- The first fleetd scan with the flag on marks every epic that is already complete, whatever its dispatch setting. Those epics never get a cleanup ticket.
- An epic that a person already moved to Review or UAT gets no cleanup ticket. When it has notes, `cleanup-sweep.log` has one line that says so.
- Turning the flag off stops new cleanup tickets. One that is already attached still holds its epic.
- One ticket per epic. Fleet takes a lock per epic and keeps a state file. If a create is interrupted, the next scan finds the ticket again by a random marker line in its description, never by its title, so a ticket someone else creates with the same title is not picked up. If the state dir is also wiped at that moment, the first ticket is left unattached and a second one is created; close the first by hand.
- Files in the state dir: `<EPIC>-cleanup-sweep.json` (state), `<EPIC>-cleanup-sweep.lock`, `<EPIC>-cleanup-sweep-notified` (the notice was sent), `cleanup-sweep-enabled-at` (the first scan with the flag on has run), `cleanup-sweep.log`. Do not delete a state file to retry.

### Escalation

```
OBSERVE (0) → WARN (1) → KILL (2) → KILL+RESTART (3)
```

- **OBSERVE** — record only
- **WARN** — surface on the dashboard, nothing destructive
- **KILL** — verified escalation: stop-file → grace → `SIGTERM` → grace → `SIGKILL` → re-verify. The pipeline log is finalized **only after the PID is confirmed gone**, then a generation fence marker blocks any superseded zombie from mutating Linear.
- **KILL+RESTART** — kill, then spawn a fresh `/ticket-auto {ID} --auto` (the autonomy flag is `FLEET_WORKER_AUTONOMY`, default `auto`; a ticket whose log records a stricter mode keeps that stricter mode, and a restart never loosens it). Enabled unless `FLEET_AUTO_RESTART=false`, and restart count below `FLEET_MAX_RESTARTS`; at that count the worker is killed and no new one is started.

## fleetd — the supervisor daemon

`fleetd` is a stdlib-only Python 3 daemon that owns worker process lifecycle. It's the recommended way to run the fleet continuously, replacing cron-based invocation.

```bash
FLEETD_SPAWN_ENABLED=1 bash fleet-controller/bin/fleetd-start.sh --state-dir /path/to/workspace
```

The start script runs `python3 <installed folder>/fleetd/__main__.py`. `python -m fleet-controller.fleetd` still works from a source checkout, but with `FLEET_CONTROL_FACTS=true` fleetd refuses that start (`CONTROL_FACTS_START_NOT_SEEN`): see `docs/process-supervision.md`.

Health API: `bash ~/.claude/skills/lib/fleetd-http.sh GET /health` (TCP `127.0.0.1:21001` by default, or fleetd's Unix socket with `FLEETD_LISTEN`; see "HTTP API") → live workers, queue depth, cycle status.

**Default is observe-only** — without `FLEETD_SPAWN_ENABLED=1` it runs detection and serves health, but spawns nothing.

### Why it exists

| Cron-based | fleetd |
|-----------|--------|
| Monitor cannot start workers | Real PIDs — fleetd forked the process |
| Kill escalation unreachable (no PID to signal) | Full escalation with process-group signalling |
| Spawn instructions printed, unconsumed | Forks `claude` directly |
| No health endpoint | `GET /health` |

Single-instance enforced via `fcntl.flock` on a pidfile (default `/tmp/ticket-auto-<euid>/fleetd.pid`, the private per-user scratch dir, or `<FLEET_CONTROL_STATE_DIR>/fleetd.pid` when that setting is set; override with `FLEETD_PIDFILE` or `--pidfile`), and on a lock beside the store (`<state dir>/fleet-state.db.lock`), so two fleetds with different pidfiles never run on one state directory. On restart it verifies surviving PIDs against `/proc/<pid>/stat` start time before adopting them, so a recycled PID can't be mistaken for a live worker.

## Control and exchange directories

Optional, off by default. `FLEET_CONTROL_STATE_DIR`, `FLEET_WORKER_EXCHANGE_DIR` and an absolute `FLEET_PIPELINE_LOG_DIR`, set together, put fleetd's own files (store, queue, fence, run registry, exit records, the notifier's marks, the pidfile) in one directory, the few files a worker and fleetd hand to each other in `<exchange>/<ticket>/`, and the per-ticket logs in the log dir. The two path settings are not in `features.json` (that catalogue holds boolean and enum settings).

**This is a layout, not a protection.** fleetd and its workers are one Linux user, so a worker can still write every one of these directories. What stays forgeable by a worker: the control directory itself (store, fence, run registry, queue, fleetd's copies of hook records, the notifier's marks), another ticket's exchange files, its own hook record until it exits, and every worker-written input that a control decision reads (the pipeline log, manifests, the outbox, `notes.md`, the plan, `runs.jsonl`, liveness; `docs/control-trust-debt.md`). The layout exists so that a later release, which runs workers as a second user, has directories to give and to withhold.

**With the settings set:**

- There is no migration yet. fleetd refuses to start (`NOT_MIGRATED`) when the state directory used before holds a store, a spawn queue, a fence or a run record and the control directory holds none. Use the settings on a new deployment only.
- Going back is not symmetric. Files fleetd made in the control directory are not read after the settings are removed; fleetd then runs on the old state directory again.
- A person's shell needs the same settings. `fleet-dispatch.sh`, the dashboard and `fleet-stop.sh` need `FLEET_CONTROL_STATE_DIR`; pipeline scripts a person runs (`cancel.sh`, `detect-resume.sh`) need `FLEET_STATE_DIR` set to the control directory.
- The Stop hooks look the ticket up in fleetd's store from inside the worker. That works with one user. It will not work as it is when workers are a second user without write access to the control directory.
- A control setting that is not an absolute path: fleetd refuses to start, the notifier sends nothing and prints one stderr line that names the setting, and `/fleet-controller:fleet-env-check` shows a failing `CONTROL_STATE` row.
- `FLEET_BOARD_PUSHER_ENABLE=false` is refused (`PUSHER_OFF`). A fleetd that cannot load its pusher or its hold module is refused too (`PROJECTION_UNAVAILABLE`): nothing would reach the tracker.
- **Tracker updates for a fleetd worker wait for fleetd** (0.85.0, with ticket-auto-pipeline 0.196.0). The board cursors and their locks are in the control directory, and the drain at `flow.sh`'s exit does nothing inside a fleetd worker. fleetd's pusher projects that ticket's events: every 45 seconds by default (`FLEET_BOARD_PUSHER_INTERVAL` still wins), and once when it records the worker's exit (after crash recovery, with a budget of 10 seconds for all tickets of one reap; the rest wait for the next pass). So a card can be up to one interval behind while a worker runs. A person's own command projects at once only when its shell has the setting (see the marker below).
- A dead letter still needs about 25 minutes of a tracker outage (`FLEET_BOARD_MAX_ATTEMPTS`, default 5): with the settings set, at most one failed attempt is counted per 300 seconds for a ticket and board, whatever the interval.
- A board cursor an earlier version left beside the outbox is taken over once as the start point and is left in place. A symbolic link, a non-regular file or a file over 4096 bytes at that name is refused: that board is skipped, with one stderr line per pass, until you remove the file.
- **A command run without the settings does not project.** fleetd writes the file `$REPOS_ROOT/.ticket-auto/projection-by-fleetd` at start. A command run in a shell without `FLEET_CONTROL_STATE_DIR` (`approve.sh`, `/ticket-cancel`, a manual `/ticket-auto`) sees it and leaves the tracker update to fleetd's next pass. Set the setting in that shell for an immediate update. Without the file such a command would send the ticket's whole history to the tracker again, because it cannot see fleetd's cursors, and a tracker failure in the middle would leave the card in an old column. The file is in a directory workers can write: a forged file only delays a person's update by one pass, and a removed file gives back that replay. A fleetd started without the settings removes the file.

- fleetd also refuses to start when the control directory is inside the workers' scratch directory, the fleetd workspace or the state directory used before (`ROOTS_NESTED`); when it exists and is a symbolic link, another user's, or writable by its group or by others, or its parent is writable by another user and not sticky (`CONTROL_DIR_UNSAFE`; make it with `mkdir -m 700`); and when the kernel setting `fs.protected_hardlinks` is not 1 (`HARDLINKS_UNPROTECTED`).
- `FLEET_WORKER_EXCHANGE_DIR` without `FLEET_CONTROL_STATE_DIR` is read by nothing: not by fleetd, not by the worker's hooks, not by the stop-file code.

**Without the settings, one thing changed in 0.84.0:** fleetd no longer writes through a symbolic link or a FIFO at the name of the pipeline log, the heartbeat log, `runs.jsonl` and its lock, or the log-dir anchor, and no longer reads a ticket manifest, the Stop hook's record or a worker's output capture through one. Other reads of those files are not changed yet.

- **What a refusal looks like.** A refusal is one line on fleetd's stderr (the file fleetd's output goes to, `fleetd.log` in the usual start script): `fleetd: <what> refused (<reason>): <path>`, with a reason of `link`, `not-regular`, `oversize`, `malformed`, `wrong-type`, `bad-name` or `error`. It is printed once per file and reason for the life of the process, the loop goes on, a refused read counts as "nothing there" and a refused write is skipped. A line fleetd would have appended is dropped.
- **What to do.** A deployment whose log dir holds symbolic links at these names (for example a pipeline log that is a link to another disk) must replace them with real files, or make the directory itself the link.
- **Snapshots with hard links are tolerated.** A file with a second hard link is read and written as before, with one warning per file (`fleetd: warning: <path> has a second hard link; the write goes on`). So a snapshot of a logs or tickets directory made with hard links (`cp -al`, rsnapshot) costs nothing. The link count is a best-effort check against accidents and never a protection: it can change between the check and the write. What stops a user from hard-linking a file they do not own is the kernel setting `fs.protected_hardlinks=1`.

## HTTP API

fleetd serves an on-demand control/query surface on `http://127.0.0.1:21001` (loopback-bound). The five GET endpoints are read-only and need no credentials. The two POST endpoints change fleet state, so fleetd guards them against a web page in your browser calling them (cross-site request forgery):

- **Token.** Send the `X-Fleetd-Token` header. fleetd creates the token at startup in `{state_dir}/fleetd-{FLEET_INSTANCE_ID}-http.token` (mode `0600`, so only your user can read it) and keeps it across restarts. A missing or wrong token gets `401`. If fleetd could not write the file, POST returns `503`.
- **No `Origin` header.** Browsers always send one on a POST; curl and scripts do not. A request with `Origin` gets `403`.
- **`Content-Type: application/json`** is required (`415` otherwise). A browser cannot send that type cross-site without a preflight, which fleetd never answers.

**From a script, use the helper.** `fleet-controller/lib/fleetd-http.sh` (synced to `~/.claude/skills/lib/`) is the one way a script talks to fleetd, so no script builds its own curl line:

```bash
bash ~/.claude/skills/lib/fleetd-http.sh GET /health
bash ~/.claude/skills/lib/fleetd-http.sh POST /dispatch '{"epic_id": "INIT-42"}'
```

It finds fleetd from the settings fleetd itself reads (`FLEETD_LISTEN`, else `FLEETD_BIND` and `FLEETD_PORT`), sends the token on a POST without putting it on the command line, and prints the response body. Exit codes: 0 for a 2xx answer. The helper's own start at 100, which curl never uses: 100 for a wrong call or setting, 101 when a POST has no token file, 102 without curl, 103 for TCP in a two-user deployment, 104 when this user cannot enter the socket's folder, 105 when there is no socket file, 106 for another HTTP status (the body is still printed). A value below 100 is curl's own (7: nobody listens, 28: timed out). The curl lines below show what it sends on TCP.

**In a two-user deployment the helper never uses TCP.** When the deployment file `/etc/fleet-controller/deployment.json` is there, the helper refuses with exit 103 unless `FLEETD_LISTEN` names the socket, also when the setting is only missing from the caller's shell. A worker could hold the TCP port, and a POST would hand it the control token. With no such file nothing changes.

**On a Unix socket (`FLEETD_LISTEN`).** By default fleetd listens on TCP, as above. With `FLEETD_LISTEN=unix:<absolute path>` it listens on a Unix socket and opens no TCP port:

- The socket file has mode `0600` from the first moment it has its name.
- fleetd checks the peer of every connection and answers only its own Linux user. Any other user gets `403`, root included. The token rule for POST stays.
- The path holds at most 107 bytes (the limit of a Unix socket address). A longer path, a relative path or any other value stops the start. fleetd never uses TCP in place of a socket.
- A socket file left by a fleetd that died is replaced only when nothing listens on it. A live listener, or a file of another kind, stops the start and is left as it is.
- With curl by hand: `curl -s --unix-socket <path> http://fleetd/health`.

This matters when workers run as a second Linux user: a worker can reach a loopback TCP port, and can bind it while fleetd is down. In a two-user deployment the self-check item `fleetd-socket` fails until fleetd is on a socket inside the control directory.

Seven endpoints. A managed deployment has five more, by which a person decides: [docs/decision-interface.md](docs/decision-interface.md). They need the Unix socket and the token, also for a GET.

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `/health` | GET | Daemon health — live workers, queue depth, cycle status |
| `/workers` | GET | Every active worker with live status enrichment |
| `/workers/<tid>` | GET | Live status for one worker (404 when unknown) |
| `/queue` | GET | Spawn queue contents — entries plus malformed lines |
| `/epics` | GET | Epics fleetd's state dir knows: stopped / queued / running |
| `/dispatch` | POST | Dispatch one epic on demand, independent of `FLEET_AUTO_DISPATCH` |
| `/stop` | POST | Epic-scoped stop: purge queue, kill workers, write stop-file |

**GET /health** — `max_concurrent` is the ticket cap in use, and `capabilities` holds `ticket-cap` when this fleetd follows the cap file. `marketplace_mix` is `null`, or `{pipeline, expected, why}` when `ticket-auto-pipeline` is installed from another marketplace than expected (see [Install](#install)). Documented shape (unchanged): `workers` (array), `worker_count`, `queue_depth`, `last_cycle_at`, `last_cycle_success`, `last_cycle_error`, `cycle_count`, `last_summary`, `pipeline_count`. Since 0.94.0 also `log_unreadable`: the tickets held because fleetd cannot read one of their log files, as `[{tid, code: "LOG_UNREADABLE", reason, file, since}]` (`reason` is `link`, `not-regular`, `oversize` or `error`; `file` is a file name, never a path); an empty list when nothing is held. Since 0.96.0 a row with `reason: "replay-failed"` and an empty `file` is a ticket whose log can be read again while what the hold put off (a reap, a reconcile) failed three times; fleetd tries again every 10 minutes and the row goes when a try succeeds. Since 0.120.0, once a spawner has refused a worker start, also `spawn_held`: the tickets whose next worker could not be started; the list is empty again when they start. In a managed deployment (0.135.0) it always has `spawn_held`, `blocked` (tickets that wait for other tickets) and `dropped` (tickets a person must start again); see `docs/control-recorded-facts.md`, "Who starts a run". Since 0.139.16 also `capabilities` (`["queue-waits"]`: a queue entry with `wait_for_blockers: true` waits for the tickets in its `blocked_by` in every deployment). Not managed, `blocked` is there once fleetd has looked at a waiting entry, each row with `since` (when the wait began), and `queue_waiting` counts the entries that wait; `queue_depth` then counts only the entries that may start.

**GET /workers/<tid>** — `tid`, `pid`, `generation`, `started_at`, `reason`, `adopted`, `phase` (latest detection cycle), `anomalies` (same cycle), `tokens_used_so_far` (summed from `META|tokens` pipeline-log entries, computed live per request), `confidence_predicted` (parsed once from the ticket's Planner Context block, then cached for the daemon's lifetime), `confidence_actual` (from the `META|planner-feedback` entry — explicit `null` until it exists, never coerced to 0). `GET /workers` returns the same shape for every worker in the child table; an empty table returns `[]`.

```bash
curl -s http://127.0.0.1:21001/workers/CRE-101
curl -s http://127.0.0.1:21001/workers
```

**GET /queue** — `{entries: [...], malformed: [...]}`. The same parse the queue consumer uses at consume time, so a torn line is reported identically in both places. Missing file → empty arrays.

```bash
curl -s http://127.0.0.1:21001/queue
```

**GET /epics** — one object per epic, derived purely from state-dir files (no Linear calls): `epic_id`, `stopped`, `stopped_at`, `stop_reason`, `tickets` (stop-file pins), `queued` (queue-entry reasons), `running` (worker/registry reasons). An epic fleetd has no local record of is not listed — that is the detector's job.

```bash
curl -s http://127.0.0.1:21001/epics
```

**POST /dispatch** — body `{"epic_id": "...", "dry_run": false, "resume": false}`. Runs the same `fleet_dispatch_initiative` the `/fleet-controller dispatch` skill and the auto-sweep call — label validation, `blocked-by` resolution, and queue idempotency are identical regardless of trigger path. On success it immediately consumes the resulting queue entries (up to `FLEET_MAX_CONCURRENT`) instead of waiting for the next poll cycle, and returns `{"queued": [...], "resumed": [...], "blocked": [...], "spawned": [...], "message": "...", "gate_stop": "..."}` — `resumed` carries tids re-enqueued by the campaign-resume reconcile (Step 1.75), `blocked` carries tids skipped by `blocked-by` dependencies, `queued` the newly enqueued ones, `spawned` those actually forked this call. `gate_stop` names the marker that halted dispatch (`""` when none): dispatch gate-stops are rc-0 by design, so without it a real failure is indistinguishable from a clean empty no-op — when it is non-empty, `message` carries that marker's full line rather than the usual summary. `dry_run: true` reports what would be queued without touching the queue. `resume: true` clears the epic's stop-file before scanning — dispatch is the single start/resume/un-stop entry point. A stopped epic without `resume` returns `200` with `queued: []` and a message naming the stop-file. `resume` and `dry_run` are JSON booleans: a value that counts as true and is not `true` (the text `"true"` or `"false"`, the number `1`, a non-empty list or object) is answered `400` (`resume must be true or false`, `dry_run must be true or false`) and nothing is dispatched; an absent value, `null`, `0`, `""`, `[]` and `{}` read as `false`. In a managed deployment, and with a deployment file that cannot be trusted, the answer is 409 `{"error": "USE_DASHBOARD"}` and nothing is queued.

```bash
TOKEN=$(cat "${FLEET_STATE_DIR:-./logs}/fleetd-${FLEET_INSTANCE_ID:-default}-http.token")

curl -s -X POST http://127.0.0.1:21001/dispatch \
  -H 'Content-Type: application/json' -H "X-Fleetd-Token: $TOKEN" \
  -d '{"epic_id": "INIT-42"}'

curl -s -X POST http://127.0.0.1:21001/dispatch \
  -H 'Content-Type: application/json' -H "X-Fleetd-Token: $TOKEN" \
  -d '{"epic_id": "INIT-42", "resume": true}'
```

**POST /stop** — body `{"epic_id": "...", "reason": "optional"}`. Implements the stop contract: purges the epic's spawn-queue entries, escalate-kills its running workers (via `fleet_kill_pipeline`'s verified escalation), and writes `stop-{epic}.json` pinning the stopped tickets against reconciliation resurrection. Returns `{"purged": [...], "killed": [...], "pinned": [...], "message": "..."}` — `killed` lists only workers whose death was verified; every other ticket recorded for the epic (kill refused/deferred, kill-unverified survivor, worker already dead) lands in `pinned` and in the stop-file union, so a stop never lies about a kill and never leaves a ticket unpinned. Idempotent — stopping an already-stopped epic returns empty lists. Works without the daemon too: the skill's `stop` subcommand calls the same bash implementation directly, since workers outlive a dead fleetd.

```bash
curl -s -X POST http://127.0.0.1:21001/stop \
  -H 'Content-Type: application/json' -H "X-Fleetd-Token: $TOKEN" \
  -d '{"epic_id": "INIT-42", "reason": "operator decision"}'
```

**Dispatch/stop/resume lifecycle:** an epic starts idling (`FLEET_AUTO_DISPATCH=false` is the documented default — detection reports, nothing enqueues). `POST /dispatch` (or the skill) starts it; re-invocation is an idempotent rescan. `POST /stop` stops it; every dispatch trigger path early-exits while the stop-file exists, and fleetd's startup reconciliation skips its pinned tickets. Only an explicit resume (`resume: true` / `--resume`) clears the stop-file.

**Latency note:** POST handlers run on the single background HTTP thread. `POST /dispatch` blocks that thread for the duration of the dispatch scan (a Linear API call, up to 3 retries with exponential backoff) — concurrent GET polls queue behind it. Acceptable for a low-frequency control call; revisit only if it measurably disrupts dashboard polling.

## Configuration

All settings live in `lib/fleet-config.sh` using `${VAR:-default}` — override via environment. Safe defaults; nothing is required.

**Feature flags.** Every boolean on/off flag across the plugins is catalogued in [`features.json`](features.json). Run `/fleet-controller:fleet-features` (or `bash lib/fleet-features.sh --workspace <tickets-dir>`) to see which are on and what you are missing. **Adding a new opt-in flag requires a catalog entry** — `lib/tests/test-fleet-features.sh` fails CI on an uncatalogued flag or a catalog default that disagrees with the code.

**Worker environment.** `FLEET_WORKER_ENV_MODE` (default `inherit`) decides which of fleetd's environment names a worker gets. `inherit` passes all of them, as before. `allowlist` passes only listed names (base names, catalogued settings, the settings the worker-side scripts read, and named groups for the model, GitHub, the tracker, telemetry, verify and the toolchain) and never the notifier, dashboard or fleetd tokens or a loader name such as `LD_PRELOAD` or `PYTHONPATH`. `FLEET_WORKER_ENV_ALLOW` (names separated by spaces or commas) adds your project's own names. `FLEET_WORKER_NEW_SESSION` (default `false`) gives each worker its own session with no controlling terminal.

None of the three is a security boundary. A worker is the same Linux user as fleetd: it can still read fleetd's environment from `/proc`, the credential files in your home folder, and fleetd's state, and it still gets the GitHub, tracker, model and telemetry credentials.

Rollout: stay on `inherit`, read `<state dir>/worker-env-report.json` (names and rules only) beside a real run, add what the project needs to `FLEET_WORKER_ENV_ALLOW`, run `/fleet-controller:fleet-env-check` (rows `WORKER_ENV_MODE` and `WORKER_ENV_PREFLIGHT`), try one ticket with a verify phase, then switch to `allowlist`. Restart fleetd after each change. Details: `CLAUDE.md`, "Worker environment".

**Helper environment.** `FLEET_HELPER_ENV_MODE` (default `inherit`) does the same for the scripts fleetd itself runs. `narrow` gives each one a fixed system `PATH`, the settings, and only the credentials it needs. Not a security boundary while fleetd and its workers are one Linux user. Details: `CLAUDE.md`, "Helper processes and the script root".

**Detection thresholds**

| Variable | Default | Meaning |
|----------|---------|---------|
| `FLEET_POLL_INTERVAL` | 30 | Seconds between monitor cycles |
| `FLEET_STALL_WARN_SECS` | 300 | Stale heartbeat → WARN |
| `FLEET_STALL_KILL_SECS` | 900 | Stale heartbeat → KILL |
| `FLEET_STALL_RESTART_SECS` | 1800 | Stale heartbeat → KILL+RESTART |
| `FLEET_ZOMBIE_SECS` | 900 | Unresolved `waiting` threshold |
| `FLEET_ABANDON_WARN_HOURS` | 1 | Abandonment → WARN; also how long a ticket may wait in the spawn queue with no worker before it shows as a WARN row (`queued-wait`) on the dashboard, not a notice, never a kill |
| `FLEET_ABANDON_KILL_HOURS` | 4 | Abandonment → KILL+RESTART |

**Intervention control**

| Variable | Default | Meaning |
|----------|---------|---------|
| `FLEET_DRY_RUN` | false | `true` = log interventions, don't execute |
| `FLEET_AUTO_RESTART` | split | Unset: crash/orphan reconciliation restarts (`fleet_can_restart` reads unset as `true`), but detection degrades KILL+RESTART to KILL (reads unset as `false`). Set `true` for both; `false` for kill-only With two users unset is `false` everywhere, and only a ticket fleetd started before is restarted; a person's epic dispatch or resume is not refused by it, with one user or two |
| `FLEET_MAX_RESTARTS` | 2 | Restart attempts before giving up |
| `FLEET_MAX_CONCURRENT` | 3 | Tickets worked at once. The value fleetd starts with, not an upper bound. A number in `fleetd-ticket-cap` replaces it while fleetd runs; deleting that file does not lift a cap, write a number: see "Ticket cap" in `docs/fleet-controller.md` |
| `FLEET_KILL_GRACE_SECS` | 10 | Cooperative-shutdown wait before SIGTERM |
| `FLEET_LOG_READ_LIMIT_MB` | 64 | The largest pipeline log, outbox, heartbeat or activity log fleetd reads, in MiB (a whole number of 1 or more; anything else gives 64 and one stderr line). A larger file, a symbolic link or a file that is not a regular file holds that ticket with `LOG_UNREADABLE` until the file is readable again; other tickets go on. See `GET /health` field `log_unreadable` and the dashboard's `Log unreadable:` line. fleetd prints `largest pipeline log seen: <file> <n> bytes` so the real sizes on a host can be checked against the limit |
| `FLEETD_LISTEN` | tcp | Where fleetd's HTTP API listens: `tcp` (on `FLEETD_BIND`:`FLEETD_PORT`) or `unix:<absolute path>` (a Unix socket, mode 0600, only fleetd's own user is answered, no TCP port). Any other value stops the start. See "HTTP API" |
| `FLEET_KILL_VERIFY` | true | `false` = stop-file-only kill (legacy compat) |
| `FLEET_MERGE_POLL_CYCLES` | 10 | `run_observe` cycles between periodic merge-poll sweeps (`lib/merge-poll.sh`) — the async complement to the pipeline's one-shot post-outcome sweep |

**State and fencing**

| Variable | Default | Meaning |
|----------|---------|---------|
| `FLEET_STATE_DIR` | (workspace) | Spawn queue, stop files, run registry, fence markers |
| `FLEET_CONTROL_STATE_DIR` | (unset) | An absolute directory for fleetd's own files (store, queue, fence, run registry). With it set a fleetd worker's tracker updates wait for the pusher (45 s by default). Set it together with `FLEET_WORKER_EXCHANGE_DIR` and an absolute `FLEET_PIPELINE_LOG_DIR`; fleetd refuses to start on a half-set layout. It then replaces `FLEET_STATE_DIR`, and the default pidfile is in it. A layout, not a protection: fleetd and its workers are one Linux user. Needs ticket-auto-pipeline 0.196.0. No migration of an existing deployment yet. See "Control and exchange directories" below |
| `FLEET_SCRIPT_ROOT` | (unset) | An absolute folder that holds a copy of the pipeline's scripts, laid out like `~/.claude/skills`. Build it with `bash <fleet-controller>/bin/fleet-script-root-build.sh /path/to/new-folder` (the folder must be new or empty; nothing builds it for you), set this to the path and restart fleetd. With it set, fleetd, the helpers it starts and fleet-controller's own scripts (detection scan, dispatch, reconcile, feedback, notify, score export) read the pipeline's files from this folder only and say which file is missing instead of reading your home folder. The build refuses a pipeline older than this fleet-controller needs and a copy that is not whole. fleetd refuses to start when the folder cannot be used, lacks a file it reads or was built from a pipeline that is too old (`SCRIPT_ROOT_INCOMPLETE`, with the names), and prints one warning when the folder's owner, mode or place looks wrong. A folder under your home directory always gets that warning while fleetd and its workers are one user; that is expected. Build a new folder after every ticket-auto-pipeline update: nothing compares it with the installed plugin. Scope: the pipeline's files only. Not covered: fleetd's own install folder and `fleetd-start.sh`, the tools on `PATH`, `BASH_ENV`/`ENV`, hooks, and the copy in your home folder, which workers still run and fleetd still keeps in step. A drain run from this folder sends no dead-letter Slack notice (the log line stays). If you run a fleet script by hand with this set, also set `CLAUDE_SKILLS_LIB=<folder>/lib`. Not a security boundary: fleetd and its workers are one Linux user, so a worker can write this folder too |
| `FLEET_WORKER_EXCHANGE_DIR` | (unset) | An absolute directory; each ticket gets `<dir>/<ticket>/` for the Stop hook's record, the stop files and the background-process ledger. Read only with `FLEET_CONTROL_STATE_DIR` set |
| `TICKET_TMP_OWNER_UID`, `TICKET_TMP_GROUP_GID` | (unset) | For a layout with two Linux users; leave unset. In a two-user deployment fleetd sets both from the deployment file and makes the scratch directory at start. Both set (numbers): `TICKET_TMP_DIR` must be set, and the scratch directory is accepted only with exactly that owner, that group and mode `3770`. One without the other is refused |
| `FLEET_INSTANCE_ID` | `default` | Namespace for stop files and queues |
| `FLEET_FENCE_ENFORCE` | true | Generation fencing in `flow.sh` |
| `FLEET_QUEUE_LOCK_TIMEOUT` | 5 | Seconds to wait for queue `flock` |
| `FLEET_EPIC_BRANCH_SYNC` | — | Epic branch sync behaviour |
| `FLEET_EPIC_AUTO_PR` | — | Auto-open epic integration PRs |
| `FLEET_EPIC_WALKTHROUGH_NOTIFY` | true | One Slack message per epic when every ticket is Done and at least one has recordings; it names the `record-stitch.sh video --epic` command. `false` sends nothing and marks nothing. See [Epic walkthrough message](#epic-walkthrough-message) |
| `FLEET_EPIC_CLEANUP_SWEEP` | false | `true` = fleetd collects an epic's PR review notes into one cleanup ticket when every ticket is Done, and the epic waits for it. See [Epic cleanup ticket](#epic-cleanup-ticket) |
| `EPIC_BRANCH_PUSH_VERIFY` | false | `true` runs the repo's pre-push hook when creating an epic branch. Default skips it: the pushed ref is identical to `origin/<base>` (zero new commits), so the hook has nothing to check and would run its preflight against whatever the shared clone has checked out. Commit pushes by implement agents are always verified. |
| `FLEET_AUTO_DISPATCH` | false | `true` = global sweep of dispatch-eligible epics (manifest `dispatch=true`) on each cycle; `false` = idle until explicit dispatch (skill or `POST /dispatch`) Refused in a two-user deployment: a person dispatches |
| `FLEETD_SPAWN_ENABLED` | unset | `1` enables fleetd worker spawning |
| `FLEET_WORKER_AUTONOMY` | auto (whole-ticket) | Autonomy fleetd dispatches tickets with: `auto`, `semi-auto` or `manual`. Unset, whole-ticket spawn uses `auto` and phase dispatch uses `TICKET_AUTONOMY`, else `manual`. Under `auto`, simple and complex tickets are approved by policy, a Regression Risk is recorded and not gated, and a pull request is merged on a Smooth outcome (a Rough or Hard complex pull request waits for a person's merge); a ticket stops only for an open question in its plan. Under `semi-auto`, simple tickets auto-approve and auto-merge and complex tickets stop until a person runs `bash ~/.claude/skills/ticket-approve/approve.sh <ID>` in their own terminal, from the tickets root, and a person merges them; `manual` stops every ticket. A ticket's mode is the strictest one its log records, so a restart can tighten it and never loosen it. Any other value refuses fleetd startup. See [Autonomy and the approval gate](#autonomy-and-the-approval-gate) |

### Autonomy and the approval gate

**Upgrade note (fleet-controller 0.72.0, ticket-auto-pipeline 0.185.0).** In `auto` mode a ticket no longer waits for a person because it is complex.

- **Whole-ticket spawn** defaults to `auto` when `FLEET_WORKER_AUTONOMY` is unset. After the upgrade these workers stop holding for complexity with no setting change.
- **Phase dispatch** (`FLEET_PHASE_DISPATCH_ENABLE`) passes `FLEET_WORKER_AUTONOMY` only when it is set. Unset, the mode is `TICKET_AUTONOMY`, else `manual`, so such a host sees no change until one of the two is set to `auto`.
- **Reference pages for phase dispatch**: [`docs/phase-transitions.md`](docs/phase-transitions.md) (who makes each transition) and [`docs/control-trust-debt.md`](docs/control-trust-debt.md) (where fleetd still trusts what a worker can write). Both flags default to `false`.
- **To keep the earlier behaviour** set `FLEET_WORKER_AUTONOMY=semi-auto`: complex tickets wait for `approve.sh`, a Regression Risk needs an acknowledgement, and a person merges a complex ticket's pull request.
- **A ticket's mode is the strictest one its log records.** A restart can tighten a ticket and never loosen it.

What fleet does with hold rows in `auto` mode:

| Hold reason | What happens |
|---|---|
| `complex-ticket`, `plan-changed-since-approval` (from before the upgrade, or from a stricter run) | With no open question, the next reconcile probe (`FLEET_GATE_RECONCILE_INTERVAL`) writes the policy approval itself and the row closes. |
| `open-human-questions` | One tracker comment and one Slack message. The row stays until a person answers and runs `approve.sh`. |
| `default-fallback`, `reapprove-plan-changed` (a policy approval that could not be recorded) | Each probe tries the write again; the row closes when it is recorded. |

The probe needs `REPOS_ROOT` and a resolvable `flow.sh` in the fleetd environment. A row whose gate already passed in the ticket's own log is closed without a probe when the ticket's manifest records the approval too; a log line alone closes nothing. A ticket stopped at `REGRESSION_RISK_UNACKNOWLEDGED` before the upgrade is not probed: it goes on at its next fleet resume or manual run.

Limits:

- Upgrade fleetd and the worker plugin cache together. A new fleetd with an old worker cache can close a hold row for a ticket the old gate still holds.
- A Smooth complex pull request is merged by the pipeline with no person reading it. A project with no required checks has only agent review before that merge. A squash merge is undone with `git revert`; a migration that already ran is not. Rough and Hard pull requests still wait for a person's merge, except an epic child's: in `auto` mode a child's pull request into its epic branch merges after review and CI, whatever its class, outcome or the epic's Merge Policy. The epic's own pull request into its base still waits for a person, and lists those children.
- Workers must run with no production credentials.
- A recorded Regression Risk is in the ticket's notes.md and plan, not in the tracker's appraisal comment. Fleet sends no message for it.
- A tracker comment a person leaves on a policy-approved ticket is read by no one. To stop such a ticket, cancel it.

Full detail: [ticket-auto autonomy modes](../ticket-auto-pipeline/README.md#ticket-auto--autonomy-modes).

## Where state lives

| What | Where |
|------|-------|
| Health dashboard report | `logs/reports/fleet-dashboard.md` |
| Spawn queue | `${FLEET_STATE_DIR}/fleet-{instance}-spawn-queue.jsonl` |
| Stop file | `${FLEET_STATE_DIR}/fleet-{instance}-controller-stop` |
| Run registry + fences | `${FLEET_STATE_DIR}/` (per-ticket JSON) |
| Kill requests (read by fleetd; nothing in this repository writes them) | `${FLEET_STATE_DIR}/kill-requests/{tid}.json` |
| Aggregated feedback | `$REPOS_ROOT/.ticket-auto/initiatives/{ID}/feedback/` |

Interventions also write audit trails: `META|fleet-intervention` in the pipeline log and `decision|fleet-kill|fired` in the heartbeat log.

## Dependency bridge

Fleet controller depends on two libraries owned by `ticket-auto-pipeline`:

- `linear-api.sh` — GraphQL client, used by `fleet-dispatch.sh`
- `heartbeat.sh` — heartbeat log helpers, used by monitor/dashboard/intervene

Both are sourced from `~/.claude/skills/lib/` (synced by the ticket-auto-pipeline SessionStart hook). Fleet controller deliberately keeps **no copies** — a drifting duplicate would silently break dispatch.

**After a plugin update.** fleetd checks the shared scripts once per cycle and re-syncs them to the installed versions (`TICKET_LIB_SYNC_CHECK=off` disables this); `fleet-env-check.sh` shows one `LIB_SYNC` row per plugin. fleetd itself keeps the code it loaded at start, so restart it after an update. **Upgrade note:** after upgrading to these versions (ticket-auto-pipeline 0.188.0, fleet-controller 0.74.0, ticket-planner 0.92.0, grill-me 0.8.0) start one new session and restart fleetd. Leftovers from before these versions are not removed automatically. **Upgrade note (ticket-auto-pipeline 0.189.0, fleet-controller 0.75.0, ticket-planner 0.93.0, grill-me 0.9.0):** point the fleetd service unit or watchdog at `fleet-controller/bin/fleetd-start.sh` once (install a stable copy, for example `sudo install -m 0755 <fleet-controller folder>/bin/fleetd-start.sh /usr/local/bin/`, and remove any `PYTHONPATH` line). It finds the installed version on every start, so later updates need no edit. A watchdog matches the process with `pgrep -f 'fleetd/__main__.py'`, and a script that reads the pidfile takes line 1 only (line 2 is the version). A fleetd started this way notices when the installed fleet-controller is another version (`FLEETD_VERSION_CHECK`, default `auto`): under a service manager it starts no new worker, exits with code 75 when no worker runs, and is restarted on the new version; otherwise it warns once per version pair. With phase dispatch the drain lasts until the running tickets finish or hold. `fleet-env-check.sh` shows one `PLUGIN_REQUIRES` row per minimum version in `requires.tsv`; a miss is a warning.

**If dispatch fails to find Linear:** launch Claude Code once with `ticket-auto-pipeline` installed so the hook syncs the shared libraries.

## Migrating to board projection (tracker-flow-projection-cutover)

As of `ticket-auto-pipeline` 0.55.0 / `fleet-controller` 0.36.0, `flow.sh` no longer touches
Linear at all — the board's column and four human-signal labels (`needs-info`, `needs-adr`,
`rejected`, `reviewed`) are written asynchronously by `lib/board-drivers/linear.sh`, draining each
ticket's event outbox. Two callers drain: `flow.sh`'s own exit-time drain
(`skills/ticket-flow/outbox-drain.sh`, always on) and `fleetd`'s periodic pusher pass (on by
default since `fleet-controller` 0.51.0; `FLEET_BOARD_PUSHER_ENABLE=false` turns it off).

Every outbox record written before 0.55.0 was already applied to Linear by the old direct path, so
replaying it would flap the ticket's column through every past state. Since board-cursor-first-drain
(`ticket-auto-pipeline` 0.116.0 / `fleet-controller` 0.50.0) no drain replays that history, and **no
operator step is needed**:

- `emit_event` writes an **origin sidecar** (`.{TID}-outbox-origin.json`) the first time it touches
  an outbox: `origin_seq: 0` (`kind: new`) for a new outbox, or the outbox's current max seq
  (`kind: legacy`) for one that already had records.
- A board with no cursor yet starts at the sidecar's `origin_seq`. With no sidecar (a legacy outbox
  no emit has touched since the upgrade) it starts at the outbox tail, so nothing is replayed.

The periodic pusher needs no setup: it runs every `FLEET_BOARD_PUSHER_INTERVAL` (default 300s) and
catches any ticket whose own exit-time drain failed. With `FLEET_CONTROL_STATE_DIR` set it is the
only projection for a fleetd worker (the worker's own drain does nothing), its default interval is
45s, and it also runs once when a worker exits; see "Control and exchange directories". To turn it off, set
`FLEET_BOARD_PUSHER_ENABLE=false` and restart `fleetd`.

`board-cursor-fastforward.sh` is now optional. It makes every cursor explicit, and it is the repair
tool if a sidecar is ever lost. To see what was at risk on a host:

```
FLEET_PIPELINE_LOG_DIR=<your pipeline log dir> \
  bash ticket-auto-pipeline/skills/ticket-flow/board-cursor-fastforward.sh --dry-run
```

**Do not roll back `ticket-auto-pipeline` below 0.116.0 on a host that has not been
fast-forwarded.** Older code ignores the sidecar and reads a missing cursor as 0, so its drains
replay full history. With `fleet-controller` 0.51.0+ the pusher is on by default, so it would
replay every idle ticket's history too, not only tickets that transition.

**Rollback caveat.** Every earlier change in the tracker-decoupling programme was a clean
`git revert` — no label was ever removed from an existing issue, only stopped being written to new
transitions. This one is not: once the driver has applied a real projection, a ticket's tracker
column was set by the driver, not by `flow.sh` re-fetching and asserting, so a revert restores the
old `flow.sh` but it resumes reading a tracker state the reverted code has no memory of writing.
Treat any `BOARD_PROJECTION_STALLED` notification as requiring action (see `META|board-dead-letter`
on the ticket's pipeline log) before rolling back — a dead-lettered entry's column is stale and a
reverted `flow.sh` would compute its next transition from that stale state.

## Documentation

| Document | Audience | Contents |
|----------|----------|----------|
| [docs/fleet-controller.md](docs/fleet-controller.md) | Operators | Detection engines, intervention safety model, dispatch flow, crash recovery |
| [CLAUDE.md](CLAUDE.md) | Claude Code | Plugin architecture, library reference, sharp edges |
| [skills/fleet-controller/SKILL.md](skills/fleet-controller/SKILL.md) | Claude Code | Skill procedure: modes, detection rules, implementation |
| [Root README](../README.md) | Everyone | Marketplace overview and ecosystem flow |

## Ecosystem

```
Business idea → [ticket-planner] → initiative epic + planned tickets
                                       ↓
                              [fleet-controller] → dispatch → monitor → intervene
                                       ↓
                        [ticket-auto-pipeline] → implement → verify → merge
                                       ↓
                              [fleet-controller] → aggregate feedback
                                       ↓
                                [ticket-planner replan]
```

## License

UNLICENSED — proprietary.
