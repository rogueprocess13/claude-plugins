# CLAUDE.md — fleet-controller

Plugin-level guidance for Claude Code when working inside this plugin directory. See also: [repo-level CLAUDE.md](../CLAUDE.md) for marketplace-wide conventions.

## Plugin purpose

Parent orchestrator above ticket-planner and ticket-auto. Fleet controller dispatches planned tickets from initiative epics, monitors all active pipeline health via 19 detection engines, and aggregates execution feedback back to the planner. Bash-only — zero Claude agents, zero LLM reasoning. All detection and intervention is deterministic.

## Directory layout

```
fleet-controller/
  .claude-plugin/plugin.json      # Plugin manifest (name, version, hooks)
  features.json                   # Feature-flag catalog (read by lib/fleet-features.sh, enforced by its drift gate)
  skills/fleet-controller/        # /fleet-controller
  skills/fleet-env-check/         # /fleet-controller:fleet-env-check
  skills/fleet-features/          # /fleet-controller:fleet-features
  lib/                            # Shared bash libraries
  lib/tests/                      # Test suites
  fleetd/                         # Python 3 supervisor daemon (stdlib-only)
  fleetd/schema.sql               # Fleet state store schema (SQLite, v2)
  fleetd/store.py                 # State store module — fleetd is its sole writer
  fleetd/phase_dispatch.py        # Phase-level dispatch — table loader, classifier, spawn construction, loop caps, spawn bracket
  fleetd/gate_hold.py             # Hold reconciliation on its own cadence, kind-dispatched (a hold is a row, not a process)
  fleetd/orchestration.py         # Executor for the table's declared between-phase steps — bash gates, flow triggers, auto-merge
  fleetd/preamble.py              # Once-per-ticket preamble caller — env file, log init, branch context, preflight
  fleetd/router_step.py           # Caller for the router's own lib/router-step.sh and lib/prescan-run.sh (FLEET_ROUTER_STEP_SHELL)
  fleetd/pusher.py                # Tracker event-board pusher (tracker-event-board-pusher) — drains ticket outboxes to board drivers
  bin/fleetd-start.sh             # Starts the installed fleetd: resolves the fleet-controller folder on every start (installed-root-resolution)
  fleetd/plugin_root.py           # Python twin of lib/plugin-root.sh — the one lookup of a plugin's installed folder
  fleetd/version_drift.py         # FLEETD_VERSION_CHECK: own version against the install record, warn or drain-then-exit 75
  fleetd/lib_sync.py              # Per-cycle shared-script freshness check — runs lib/lib-sync-check.sh entry (installed-root-resolution)
  fleetd/log_dir.py               # Per-ticket log-dir resolver + anchor writer — Python twin of ticket-auto-pipeline's lib/log-dir.sh (state-root-anchor)
  fleetd/state_files.tsv          # Catalogue of every state file: kind, name pattern, zone, where it is today, who writes it (control-state-split)
  fleetd/control_state.py         # The one resolver for the control root, the exchange directory and the paths of the kinds that will move
  fleetd/worker_file.py           # Hardened reader and writer for files in a directory a worker can write: no link followed, regular files only, limits
  fleetd/otel.py                  # OTel exporter — the ONLY module with a third-party dep
  fleetd/requirements-otel.txt    # That dep, optional and deliberately not project-wide
  docs/                           # Architecture and reference docs
```

## fleetd supervisor daemon

`fleetd` is a long-lived Python 3 daemon that owns worker process lifecycle. It replaces cron-based fleet invocation for spawn and kill operations. Detection engines remain in bash; fleetd invokes them as subprocesses.

**Key properties:**
- **Real PIDs**: Every worker's registry PID is the PID of a process fleetd forked. No sentinel zeros. (The bash monitor no longer writes owner records at all — it cannot spawn, so it leaves the queue for fleetd. A PID=0 sentinel can still appear in a registry file written by an older version; startup reconciliation's live-process check compensates so such workers are not re-enqueued.)
- **Single-instance**: `fcntl.flock` on a pidfile; kernel releases on death. The default pidfile is `fleetd.pid` in the private per-user scratch dir (`phase_dispatch.ticket_tmp_dir`, the same rule as `ticket-tmp.sh`), not shared `/tmp` (#624); `FLEETD_PIDFILE`/`--pidfile` override it. Any pidfile is opened `O_NOFOLLOW` and refused unless it is a regular file owned by fleetd's euid, not group/other writable, with a link count of 1, so a planted symlink or hard link can never get another file truncated. On the default path, fleetd also refuses to start while an older fleetd of the same uid still holds the legacy `/tmp/fleetd.pid` (read-only probe, never written).
- **Kill escalation**: Cooperative stop → SIGINT → SIGTERM → SIGKILL, signalling the process group, with a liveness re-check + zombie reap + fence write after each rung. The SIGINT rung exists because a headless `claude -p` worker exits **0** on SIGINT, not a signal-derived code — so `killed_by_fleet` attribution comes from `kill_worker()`'s own success, never from an exit code (a bare `exit 143`/`0` is not proof of anything). See "Worker exit records" below.
- **Crash recovery**: On restart, verifies surviving PIDs via `/proc/<pid>/stat` start time before adoption. When `/proc` start-time verification is unavailable, falls back to a cmdline substring match — a known limitation: a reused PID whose command line happens to contain the ticket ID could be misadopted (documented and tested, not fixed). Stale registry deletion preserves the last-known generation to `{tid}-last-generation` so a reconciled re-spawn continues the generation sequence. Startup orphan reconciliation (pipeline-log-based, read-only) re-enqueues `incomplete` tickets whose workers died while fleetd was down; the restart cap reuses the existing `FLEET_MAX_RESTARTS` mechanism.
- **Generation fencing**: Supervisor assigns generations above any fenced predecessor.
- **One per-ticket log dir** (state-root-anchor): `fleetd/log_dir.py`'s `resolve_log_dir` resolves like bash's `ticket_log_dir` (absolute `FLEET_PIPELINE_LOG_DIR`, then the `$REPOS_ROOT/.ticket-auto/log-dir` anchor; `fleetd/tests/test_log_dir.py` reads the same shared case table as bash's test). `supervisor._resolved_log_dir` adds today's value (`FLEET_PIPELINE_LOG_DIR`, else the state dir) as the last resort and makes it absolute; every worker env, every script subprocess, the gate-hold outbox reader and the pusher/otel/observer accessors use it. So does every pipeline log path fleetd builds itself (0.81.0): `supervisor._pipeline_log_path(state_dir, tid)` is the one place that names `{tid}-pipeline.log`, and `_pipeline_log_tids` the one scan (`fleetd/tests/test_pipeline_log_dir.py` fails when another function in `supervisor.py` names the file). A `{tid}-pipeline.log` in the state dir, when the log dir is another directory, is never read, appended to, adopted or deleted; `Supervisor.report_stray_pipeline_logs` prints their count once at start-up. At boot, after the lock, `Supervisor.ensure_log_dir_anchor` writes fleetd's own log dir as the anchor when it is absent (write-once, `log_dir.write_anchor`; REPOS_ROOT from fleetd's env, unset → a stderr line and no write). `router_step.project_dir_for` logs, never raises, when its `logs` is not the resolved dir.
- **CLI alignment**: The `/fleet-controller` skill writes kill requests to `{state_dir}/kill-requests/`; fleetd processes them.
- **Worker identity**: fleetd generates a `--session-id <uuid>` before exec (not the `SessionStart` hook — that can't fire for a worker SIGKILLed before startup completes) and appends `--output-format json` for machine-readable `session_id`/`stop_reason`/`total_cost_usd`/`permission_denials`/`is_error` on the final turn. `FLEET_WORKER_PID` and `FLEET_WORKER_START_TICKS` (the child's own PID + `/proc` start-ticks) are stamped into the worker's env so the ticket-auto-pipeline watchdog (`spawn-helper.sh`) can tell a live worker from a stale/reused PID instead of trusting its own continued existence as a liveness proxy. `FLEET_GENERATION` (the worker's generation number) and `FLEET_VERSION` (the fleet-controller plugin version, read once from `plugin.json`, fail-soft to `''`) are stamped alongside them (Commercial Evidence MVP Branch C) so ticket-auto-pipeline's `run-identity.sh` can carry real `gen`/`fleet` values in `META|run-id`/`META|version` instead of the permanent `null` those fields carried for every fleetd-dispatched run before this.
- **Explicit permission mode**: fleetd appends `--permission-mode ${FLEET_WORKER_PERMISSION_MODE:-bypassPermissions}` unless `CLAUDE_CMD` already specifies one. `dontAsk`/`auto` are deliberately never defaulted to — `auto` has no turn boundary in non-interactive mode, so one classifier denial silently poisons the rest of the run.
- **Headless-worker isolation** (headless-worker-isolation): root-caused from a live WIL-77 failure — three consecutive generations of a fleetd-spawned `/ticket-auto` worker ran `ps aux | grep ticket-auto`, matched their own command line, concluded a conflicting worker was already running, and stopped to ask a nonexistent human which one should win; each false stop became a claude-mem observation that seeded the next generation's context, compounding the mistake across restarts. Every spawned worker (`_build_worker_cmd`) now carries `HEADLESS_WORKER_CONTRACT` via `--append-system-prompt` — no questions, no process-table inspection, `detect-resume.sh` output is the only router — unless `CLAUDE_CMD` already sets `--system-prompt`/`--append-system-prompt` itself. Independently, `FLEET_WORKER_ISOLATE_SETTINGS` (default true) appends `--setting-sources project,local` plus a `--settings` override re-enabling only the `ticket-auto-pipeline`/`fleet-controller` plugins — live-probed (`claude -p ... --setting-sources project,local`) as the mechanism that actually silences claude-mem's plugin SessionStart hook (the 12KB "recent context" block that seeded the false positive above), the learning/explanatory output-style hooks, and caveman mode, all three enabled only at user scope. Neither mechanism touches secrets (`LINEAR_API_KEY`, `GITHUB_PERSONAL_ACCESS_TOKEN`, `CLAUDE_CMD`, ...) — those reach the worker via `worker_env = dict(os.environ)`, fleetd's own process environment populated by `fleet-start.sh` from project-scoped `.claude/settings.local.json`, never via Claude Code's own user-settings merge.
- **Deterministic-failure circuit breaker**: a streak of `FLEET_DETERMINISTIC_FAILURE_COUNT` consecutive fast (`< FLEET_DETERMINISTIC_FAILURE_SECS`) non-zero-exit workers halts dispatch (`spawn_enabled=False`) instead of burning `FLEET_MAX_RESTARTS` per ticket — a bad `CLAUDE_CMD` or expired auth would otherwise restart every ticket in the fleet to the cap before anyone noticed.
- **Startup env-check gate**: `__main__.py`'s `_run_startup_env_check()` shells out to `lib/fleet-env-check.sh` before constructing the `Supervisor` and refuses to start (nonzero exit) if it reports any issue — the daemon-process equivalent of ticket-auto-pipeline's Step-0 `validate-env` prose guard, which fleetd has no LLM turn to run inline. Reads `PROJECT_DIR` from fleetd's own cwd, same as a manual `/fleet-controller:fleet-env-check` run, and passes fleetd's own log dir as `FLEET_ENV_CHECK_LOG_DIR` (`supervisor.fleetd_own_log_dir`: `FLEET_PIPELINE_LOG_DIR`, else the state dir, made absolute), so the check's `LOG_DIR_ANCHOR` row fails the boot with `log-dir-anchor-mismatch` when `$REPOS_ROOT/.ticket-auto/log-dir` names another dir (state-root-anchor: fleetd and the router would write two state roots). Opt out with `FLEET_STARTUP_ENV_CHECK=false` (used by fleetd's own subprocess-spawning tests, which exercise supervisor mechanics only and have no reason to depend on a real `LINEAR_API_KEY`/`CLAUDE_CMD`).

**Invocation:** `python -m fleet-controller.fleetd [--port PORT] [--state-dir DIR]`

**Gating:** Set `FLEETD_SPAWN_ENABLED=1` to enable worker spawning. Default is observe-only (detection + health API, no spawns). Startup itself is gated separately by the env-check above — this flag only controls whether an already-running fleetd spawns workers.

**HTTP control surface (on-demand, loopback-bound):** alongside `GET /health`, fleetd serves `POST /dispatch` (scoped dispatch of one epic against the running daemon — same `fleet_dispatch_initiative` the skill and auto-sweep call, spawns immediately instead of waiting for the poll cycle), `POST /stop` (epic-scoped stop: purge queue, escalate-kill workers, write `stop-{epic}.json`; the single bash implementation is `fleet_stop_initiative`, also reachable via the skill's `stop` subcommand with the daemon down), and read-only `GET /workers`, `GET /workers/<tid>` (phase/anomalies/tokens/confidence per worker), `GET /queue`, `GET /epics`. Use these as an alternative to the `/fleet-controller dispatch` skill (on-demand, no restart-to-reconfigure) and to the fleet dashboard (per-ticket detail without re-rendering the whole fleet). Dispatch is the single start/resume/un-stop entry point: a stop-file gates every dispatch trigger path until an explicit `resume: true` clears it; the auto-sweep never clears. See README "HTTP API" for request/response shapes. **The two POST routes are CSRF/auth-guarded (BE-13)**: a request carrying an `Origin` header gets 403 (browsers always send one on POST; curl/scripts never do), the `X-Fleetd-Token` header must match `{state_dir}/fleetd-{FLEET_INSTANCE_ID}-http.token` (created 0600 at startup by `ensure_control_token`, kept across restarts) or 401, and `Content-Type` must be `application/json` (415) so a cross-site browser request needs a preflight fleetd never answers. A token file fleetd could not write fails closed (503). GET routes stay open — read-only. Handler `timeout = 10` so a stalled client cannot block the single-threaded server forever. Any new in-repo POST caller must send the header.

## Phase-level dispatch (two invocation modes)

fleetd can run a ticket through the pipeline two ways:

- **Ticket-level** (the original mode, still the default): fleetd spawns one
  `claude -p '/ticket-auto-pipeline:ticket-auto {tid} --auto'` worker (the
  autonomy flag is `FLEET_WORKER_AUTONOMY`, default `auto`), and
  that worker — an LLM reading `ticket-auto/SKILL.md`'s dispatch table —
  sequences every phase itself inside one long-lived process. Plugin-qualified
  since headless-worker-isolation Task C: a bare `/ticket-auto` can resolve to
  a stale personal skill of the same name under `~/.claude/skills/` instead of
  the plugin's own current version (WIL-77's actual root cause — the worker
  ran a skill months out of date), and the qualified form cannot be shadowed.
- **Phase-level**: fleetd spawns one short-lived `claude -p '/ticket-<phase>
  {tid} ...'` worker per phase and sequences them itself in Python, deciding
  done/fail deterministically from exit code, log markers and
  `META|phase-result` rather than reading agent prose.

Both modes read the same canonical file, `ticket-auto-pipeline/skills/ticket-flow/dispatch-table.json`
— the manual path's rendered `SKILL.md` table and phase-dispatch's in-memory
phase sequence are two views of one JSON, which is what keeps a table edit
from silently diverging the two paths (a coverage test asserts every
`step_id` has a phase-dispatch handler; see "Dispatch table" in
`ticket-auto-pipeline/CLAUDE.md`).

Four `fleetd/` modules implement the phase-level path, each replacing one
slice of what the router (an LLM) does inline on the manual path:

| Module | Replaces | What it owns |
|--------|----------|---------------|
| `preamble.py` | `SKILL.md` Step 0.1 (`ticket-preamble.sh`) | Once-per-ticket setup: env file, pipeline-log schema line, branch context, Linear preflight. Calls `ticket-auto-pipeline/lib/ticket-preamble.sh` rather than reimplementing it — idempotent, so fleetd re-entering mid-ticket after a restart just gets the same result back. |
| `phase_dispatch.py` | The router's step-to-step sequencing | Loads the dispatch table, builds and forks each phase's `claude -p` command, records dispatch position and worker rows in the state store as it goes (so resume never needs to re-derive position from the log), evaluates the four loop-type steps' caps, and opens/closes each phase's log bracket. |
| `gate_hold.py` | The router's `GATE_HELD`/`RECONCILE_CYCLE` handling | A held ticket as a kind-agnostic `tickets` row (`held`, `hold_kind`, `hold_id`, `reconcile_cycle`), reconciled from `run_observe`'s live loop on its own `FLEET_GATE_RECONCILE_INTERVAL` cadence rather than every detection sweep or the (still dormant) phase-dispatch path — an indefinite human-approval wait survives a fleetd restart because it was never a process to begin with. Release-predicate dispatch is keyed on `hold_kind`: `'gate'` maps to `run_entry_gate` (`gate-check.sh --mode entry`), or to `run_reapprove_gate` (`--mode reapprove`) when the row's `hold_reason` is one of the reapprove gate's (`gate_hold.REAPPROVE_HOLD_REASONS`); `'human'` (human-hold-protocol) maps to `_reconcile_human_hold`, which reads Linear comments via `probe_human_answer` (three conditions: posted after `held_at`, non-bot author, body contains `hold_id`) instead of re-running a bash gate. After a `human` hold is released, `_hold_reconcile_pass` calls `clear_needs_info_on_release`, which runs `flow.sh <tid> needs-info-resolved` only when the manifest carries `needs-info` — the release-side mirror of the `needs-info` that `post_human_hold_comment` applied at creation, so an answered ticket does not stay `FLAG_NEEDS_INFO`/not-ready. Any other kind still resolves to `UNAVAILABLE`, never a release or a gate-stop. Auto mode (auto-mode-no-complexity-hold, 0.72.0): when the ticket's log is in effective mode `auto`, the entry probe itself writes the policy approval (`flow.sh human-approve --provenance policy`, run from the fleetd process, which needs `REPOS_ROOT` and a resolvable `flow.sh`), so a `complex-ticket` or `plan-changed-since-approval` row with no open question closes on the next pass; an `open-human-questions` row stays held until a person runs `approve.sh`; a `default-fallback` or `reapprove-plan-changed` row is retried each pass. Before probing, `_gate_passed_since_hold` reads the real log: when its last gate line (`GATE\|gate\|…`, or `GATE\|reapprove\|…` for a reapprove row) is a `done` line stamped at or after the row's `held_at` and not later than now, and the ticket's manifest agrees (`_manifest_confirms_gate_pass`: `approved` at `Ready`, or stage `Review`/`UAT`/`Done`, with `last_approval.at` at or after `held_at`; provenance `human` unless the reason is `complex-ticket` or `plan-changed-since-approval` in effective mode `auto`), the row is released with no probe and no write, so a ticket a person resumed by hand is not approved a second time. A log line alone releases nothing (agents can append to the log); the probe then decides. The gate also refuses that write for a ticket at Review, UAT or Done (`gate-check.sh` stage guard). |
| `orchestration.py` | The non-agent steps the router interleaves between phase spawns | Executor for each step's `pre_dispatch`/`post_dispatch` array in the dispatch table — `return-completeness-check.sh`, `outcome-label-check.sh`, `flow.sh` triggers, auto-merge, worktree release. Declared in the table, not enumerated in Python, for the same reason `phase_dispatch.py` loads the table instead of transcribing it. |

### Router-step delegation

`fleetd/router_step.py` (fleetd-shared-router-steps) is a fifth, thin module in
the `preamble.py` mould: it calls the scripts the manual router calls —
`ticket-auto-pipeline/lib/router-step.sh` (`post-spawn`, `inspector`,
`inspector-done`, `retro-check`) and `lib/prescan-run.sh` (`gate`, `done`) —
parses their eval-safe output, and maps every failure (missing script,
`OSError`, timeout, non-zero exit, output without the result keys) to the
fail-closed or advisory value. It holds no decision logic.

Gated by `FLEET_ROUTER_STEP_SHELL` (default `false`, read on every call).
Phase-level dispatch requires it: fleetd refuses to start with
`FLEET_PHASE_DISPATCH_ENABLE=true` and this flag off
(`__main__.phase_dispatch_refusal`, gate-stop code
`FLEETD_PHASE_DISPATCH_NEEDS_ROUTER_STEP`, not skipped by `FLEET_STARTUP_ENV_CHECK=false`), so rolling it back means
turning phase dispatch off as well. With it on, under phase-level dispatch:

- **STEP_6** uses `router-step.sh retro-check --no-drift-log` instead of
  `phase_dispatch.needs_retro`. The supervisor still writes the
  `META|drift|warn` line, with the router's own text (`RETRO_DRIFT_MSG`). A
  script failure reads as "retro not needed".
- **After an IMPLEMENT, VERIFY or PR-REVIEW worker is reaped**, fleetd runs
  `router-step.sh post-spawn` on the worker's return text (capture,
  `META|phase-result`, VERIFY verdict recompute, IMPLEMENT return
  completeness) and then re-reads the log, so `classify_phase` rung 2 sees the
  phase-result record, and rung 5 sees the independent checks
  (`phase_dispatch.verifier_overrides`: a VERIFY `META|claim-delta` with
  `direction: optimistic`, an IMPLEMENT `RETURN_INCOMPLETE` gate-warn). With
  the flag off nothing writes those records on the phase-dispatch path. One
  exception: after a VERIFY worker whose post-spawn did not run (flag off) or
  returned `ok=False`, fleetd runs `playwright-scrub.sh` on its own
  (`router_step.playwright_scrub`, same cwd, env and `META|playwright-scrub`
  line as post-spawn's step 2b), so a typed test password is never left in
  `.playwright-mcp/` snapshots (#819).
  **Fail closed (Track 0.5):** a loop-bearing phase that exits 0 with no
  usable verdict (no record, or `UNKNOWN`) classifies `fail`, never `done`, so
  a VERIFY whose agent forgot its PHASE_RESULT block retries implement against
  its loop cap instead of reaching PR review. IMPLEMENT's result does not
  change its transition (`next_step` advances it to VERIFY either way), and a
  PR-REVIEW with no verdict was already a terminal "pr-review blocked".
  `classify_phase` and `next_step` stay Python: the router has no bash
  counterpart, because its RESULT/VERDICT is the agent's judgement.
- **Then `router-step.sh inspector`.** When it asks for an inspector, fleetd
  forks a `guidance-extractor-agent` worker (`spawn_router_aux`, synthetic
  step `INSPECTOR`) and parks the already-computed `next_step` decision on the
  child entry's `aux`. That worker's reap runs `inspector-done` and then acts
  on the parked decision. The inspector never changes or blocks a decision; a
  failed prelude or spawn acts on it at once.
- **Before the first dispatch** (`_dispatch_phase_locked`), `prescan-run.sh
  gate` runs with the dispatch position as `--resume-step`. A stale repo gets
  a `ticket-prescan-agent` worker (synthetic step `PRESCAN`); its reap runs
  `done`, re-runs the gate with `--after`, and dispatches the parked step when
  no stale repo is left.

Timeouts: 30s (post-spawn, retro-check, inspector-done, prescan done), 60s
(inspector), 180s (prescan gate); `FLEET_ROUTER_STEP_TIMEOUT` overrides all.
The script runs in its own session and a timeout kills its process group.
Calls run from the directory that holds the pipeline log's `logs/`, because
the scripts write `./logs/<tid>-<phase>-agent.log` the way `spawn_capture`
does. Known gap: an `INSPECTOR`/`PRESCAN` child entry lives only in memory,
so a fleetd restart while one runs loses the parked decision. An inspector
parked on an advance records the next step as the store position first, so a
restart loses only the advisory inspection; otherwise the ticket resumes from
its recorded position, as any interrupted phase does.

Tests: `tests/test_router_step.py` (wrapper, stubbed `_run`, plus a real
process-group kill), `tests/test_router_step_supervisor.py` (wiring, every
call stubbed, no worker forked) and `tests/test_router_step_parity.py`
(the bash scripts against the retained Python port; deleted with the port).
`test_supervisor.py` is not to grow.

**Rollout is not switched on.** Every step of the table has an owner under
phase dispatch since 0.78.0, and both flags still default to `false`
(`fleetd/tests/test_phase_transitions_doc.py` fails when a catalog default
changes). Two reference pages, kept out of this file:

- `docs/phase-transitions.md`: every stage and step transition, who makes it,
  whether it fires inside a worker, the next fleetd boundary and where its
  inputs come from; also the paths where one process still runs several
  phases. The same test fails when a `workflow.json` trigger, a table step or
  a route function is not on the page.
- `docs/control-trust-debt.md`: every control-side place that runs a script
  with the whole environment, runs git in a worker repository, or decides on
  worker-written content.

**Before enabling `FLEET_PHASE_DISPATCH_ENABLE`** (checklist; every item must
hold on the host):

- [ ] `FLEET_ROUTER_STEP_SHELL=true` on the same fleetd (enforced at boot).
- [ ] One real ticket run with both flags on shows a `META|phase-result` line
      after every IMPLEMENT, VERIFY and PR-REVIEW bracket, and a
      `META|claim-delta` after every VERIFY. A VERIFY with no verdict
      retries implement (Track 0.5), so a missing record shows up as a
      `VERIFY_EXHAUSTED` gate-stop, not as a passed ticket.
- [ ] A real ticket's `META|branch-context` line carries `ticket=`, and a
      passed review leaves `PR-REVIEW|pr-review|done|OK` followed by
      `META|pr-auto-merge|…` (`run_auto_merge` refuses a PR whose number is
      not numeric or whose head is not that branch).
- [ ] A complex ticket with plan review on shows `EXEC|plan-review|waiting`,
      one reviewer worker and the bracket's `done` or `fail` line before the gate.
- [ ] STEP_5 shows one worker per sub-step and one
      `MAINTENANCE|maintenance|done|clean` line.

**Before the defaults change (owner-gated).** Only the owner runs this check
and decides the flip; no agent ticks these. On one fleetd with both flags on
and no manual router run:

- [ ] Three real tickets from dispatch to merge: one simple, one complex with
      plan review on, one whose pull request got a person's comment (so
      STEP_5_5 is seen).
- [ ] One verify retry or one PR iteration.
- [ ] One fleetd restart in the middle of a ticket.
- [ ] Each post-dispatch item ran exactly once per ticket, and no outbox
      event is duplicated.
- [ ] The reviewer worker wrote nothing outside its result file.
- [ ] Every item of the checklist above ticked, with the log lines quoted.

The flip and the removal of the Python `needs_retro` port are a separate
change.

### Table items: who runs each one (phase-dispatch-complete)

Every `pre_dispatch` and `post_dispatch` item in `dispatch-table.json` has a `fleetd` field that names its executor under phase dispatch. `orchestration.coverage_problems(table)` lists what has no owner, and `fleetd/tests/test_phase_dispatch_coverage.py` holds the list of gaps still open (`OPEN_GAPS`), which is empty since 0.78.0: no step is left to the manual router, and the test fails when a gap is added.

| `fleetd` | Who runs the item |
|---|---|
| `run` | fleetd, through `fleetd/orchestration.py` |
| `post-spawn` | `router-step.sh post-spawn` or `inspector`, called on the reap path |
| `in-phase` | the phase skill, inside the worker |
| `spawn` | fleetd's spawn construction (`build_phase_spawn`) |
| `router-only` | the manual router only; the item also needs `fleetd_reason` and `fleetd_takeover` |

Rules of the item runner (`run_bash_item`, `run_flow_trigger`):

- `{TICKET_ID}` and `{LOG_FILE}` in `args` are filled from the caller's `ctx`. A placeholder with no value, or any other name, fails the item; the literal text never reaches a script.
- The ticket id is the first argument unless the item says `"tid_first": false`.
- `build_item_env(ctx)` builds the script's environment by name (`PATH`, `HOME`, `REPOS_ROOT`, the log variables, every `FLEET_`/`TICKET_` setting). A caller passes it as `ctx['env']`. New code does not copy fleetd's whole environment; the copies that exist are counted by a test and may only go down.
- **Credentials by group** (0.77.0). The base environment carries no credential. `ctx['secret_env']` (`orchestration.secret_env()`) holds two groups: `tracker` (`LINEAR_API_KEY`, `LINEAR_TEAM_ID`) and `github` (`GITHUB_PERSONAL_ACCESS_TOKEN`, `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN`, `GH_HOST`, `GH_CONFIG_DIR`, and what `gh` needs to reach GitHub: `XDG_CONFIG_HOME`, `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`, `SSL_CERT_FILE`, `SSL_CERT_DIR`). Every name is listed in `_ENV_SECRETS`; nothing is passed by pattern. An item gets a group only when its kind needs it (`ITEM_SECRETS`: `flow_trigger` the tracker group, because `flow.sh` drains the outbox to the board at exit; `auto_merge` and `pr_feedback_check` the GitHub group) or when the table names it (`"secrets": ["github"]`). A `bash` item gets neither.
- A `flow_trigger` item calls `lib/flow-run.sh --log-file <log> <TID> <trigger> [--generation N] [--state-dir D]`. The item environment sets `FLEET_STATE_DIR` and `FLEET_PIPELINE_LOG_DIR` as `spawn_worker` does, so the fence check reads fleetd's own state dir. With `ctx['generation']` set, a superseded generation is refused by the fence (exit 10). An unset `REPOS_ROOT` is exit 13, a failed item.
- **`ROUTER_STEP_UNAVAILABLE`** (gate-stop code, written by fleetd). The synced router scripts can be older than fleetd. An item whose script answers with usage or an unknown subcommand on stderr (stdout carries results and is never searched), prints none of the item's `expects` result keys, or (for a trigger) reports an unknown trigger, a missing `flow.sh` or no `FLOW_RC` line has status `unavailable`. The runner stops the sequence and writes `META|router-step|fail|ROUTER_STEP_UNAVAILABLE — <script>: <reason>`; the supervisor ends the step with `META|gate-stop|fail|ROUTER_STEP_UNAVAILABLE`. It is never read as a route. Fix: update ticket-auto-pipeline, start one new session so the scripts sync, restart fleetd.

**Post-dispatch items are executed** (`fleetd/post_dispatch.py`, fleet-controller 0.76.0). When a phase worker is reaped with a done result and the decision is an advance, fleetd runs the step's `post_dispatch` items marked `run`, for the steps in `post_dispatch.STEPS` (STEP_4, STEP_4_5, STEP_4_6, STEP_5_5) and the kinds in `RUN_KINDS` (`bash`, `flow_trigger`, `auto_merge`, and the feedback check below).

- **Order.** The table's, which is the manual router's: for STEP_4 `outcome-label-check.sh`, `planned-feedback-write.sh run`, the inspector, `implement-complete`. Items listed after the `inspector` item run when the inspector worker is reaped (or at once when no inspector is spawned). For STEP_4_5: `return-completeness-check.sh --refresh`.
- **Pending record.** `<state dir>/<tid>-post-dispatch.json`, written by fleetd before the first item: ticket, step, generation, the next step, and a done mark per item. The store position is moved to the next step at the same point. `_dispatch_phase_locked` finishes an open record first and then dispatches the step it names, so a restart never spawns the finished phase again. An item whose mark was not written runs once more (one file write wide). It is a file and not a store table, so a rolled-back fleetd does not meet a newer store schema.
- **Failures.** A failed item that does not block writes `META|post-dispatch|warn|<step> <item> failed (continuing): …` and the transition goes on. A blocking failure makes the step a `fail` for `next_step`; `ROUTER_STEP_UNAVAILABLE` ends the step. In both cases the record stays open and the stopping item is not marked: when the ticket is dispatched again that item runs again and the rest (`implement-complete` among them) follow. A retry spawn of the failed step closes the record, since the new attempt opens its own. A blocking failure after the inspector or on resume, where no phase result is at hand, ends in gate-stop `POST_DISPATCH_BLOCKED`. An item with `"fail_log": "info-once"` (the verify refresh, whose "not complete yet" is an answer) is logged once per log as `info`, not as a warn each time. An error in the runner itself is printed and the next step is still spawned.
- **Stale record.** On resume a record is not run when the fence supersedes its generation (`fenced_generation` at or above it, or an unreadable fence), when the stored position is neither the record's step nor its next step, or when it is older than 7 days (`post_dispatch.MAX_AGE_S`). It is closed with `META|post-dispatch|warn|stale record of <step> gen=N closed: <reason>; not run: <items>` and the stored position is dispatched. Its unrun items belong to the superseded attempt and are dropped.
- **Restart.** The startup orphan reconcile queues a ticket whose log has no outcome as incomplete; the queue leads to `_dispatch_phase_locked`, which finishes the record. A gate-stopped ticket comes back only by a person's resume.
- **Bounds.** 30 s for a script, 60 s for a trigger, 90 s for the feedback check; `FLEET_ROUTER_STEP_TIMEOUT` overrides them. Each runs in its own session through `router_step.run_group`, and the whole process group is killed on a timeout.
- **Off the lock** (0.77.0). Only `LOCAL_KINDS` (`bash`) run under the supervisor's lock. `OFF_LOCK_KINDS` (`flow_trigger`, `auto_merge`, `pr_feedback_check`) talk to the network, so they never do. The reap path runs the record's local items, then parks the rest (`_park_offlock_locked`: a job in `_offlock_jobs`, the ticket in `_offlock_busy`). `_drain_offlock()` runs on the main loop's thread after the lock is released (after `_reap_children` and after the queue pass): the items run with no lock, and the result is applied under the lock, where the transition hook is asked and the next step is spawned. This is the supervisor's existing pattern (`reconcile_orphaned_tickets`, `dispatch_epic`), not a new thread. A busy ticket is not dispatched (`_dispatch_phase_locked` returns False) and fleetd does not exit for a version change while a job is parked. The open pending record is the state: a fleetd that stops between park and drain finds it at the next dispatch and runs what is not marked done. A superseded ticket runs no network item: `_record_stale_reason` (`post_dispatch.stale_reason` over the fence generation and the stored position, then a stop pin from `_collect_stop_pinned_tids`, then manifest stage `Canceled`, all read fresh; the manifest is looked up under the ticket's own `REPOS_ROOT`) is asked under the lock directly before it is released (`_drop_superseded_job_locked`), before each off-lock item (`ctx['superseded']`, `orchestration.superseded_reason`, which counts a check that cannot answer as superseded), and in `run_auto_merge` directly before `gh pr merge` (status `SUPERSEDED`, `META|pr-auto-merge|warn|superseded: <why>, not merging <n>`). The record is then closed with `META|post-dispatch|warn|stale record … not run: …` and its result is dropped. Remaining window: a restart that lands after that last check and before GitHub acts on the call. A job that raises writes `META|post-dispatch|warn|off-lock items not run: <exception type>` (the type only) and is applied as gate-stop `POST_DISPATCH_BLOCKED`, record or none; so is a `SUPERSEDED` result when the check under the lock finds nothing stale (`superseded_result`, `META|post-dispatch|warn|<step> <kind>: stopped as superseded (…)`). Neither spawns the next step. **Shutdown:** `_shutdown_event` (set by SIGTERM/SIGINT) is read before each job and, as `ctx['shutdown']`, before each off-lock item; what is left stays in the open record for the next start, and a half-run record is not applied. The item in flight is not interrupted, so a shutdown waits for it. **Worst case for one job** is the sum of its items' bounds: 60 s per flow trigger (`TIMEOUT_FLOW`), the merge (two `gh` calls of 120 s each, plus its local reads: about 30 s per lib script and the supersede checks at 10 s per manifest read, so near 6 minutes if everything hangs), and 90 s for the feedback check (`TIMEOUT_PR_FEEDBACK`). For STEP_4_6's record that is about 9 minutes; `FLEET_ROUTER_STEP_TIMEOUT` moves the trigger and feedback bounds, not the merge's. Jobs run one after another on the main loop, so reaping and dispatch wait that long.
- **Not after a failed phase.** The manual router runs the verify refresh after every verify; fleetd runs it after the verify that passes, which is the one a review follows.
- `requires.tsv` names ticket-auto-pipeline 0.193.0: an older preamble does not read `TICKET_PLAN_REVIEW_DISPATCH` (0.191.0 added `router-step.sh pr-feedback-check`, 0.190.0 `planned-feedback-write.sh run`).

**After a PR review** (0.77.0; `fleetd/tests/test_auto_merge_supervisor.py`). For a review that passed (`ONLY_WHEN_NEXT`: a WARN or a block opens no record):

- **Terminal lines.** fleetd writes the terminal line of STEP_4_6 and STEP_5_5 at reap (`phase_dispatch.REVIEW_TERMINAL_STEPS`, `phase_terminal_write`, which is `spawn-helper.sh`'s writer): `PR-REVIEW|pr-review|done|OK|WARN|BLOCK — …` and `PR-REVIEW|pr-reconcile|done|cycle#N reconciled`. The merge reads the first; the `ITERATION` and `PR_FEEDBACK_CYCLE` caps count them, so both loops now end at their cap. A write that fails is `META|review-terminal|warn|<step> terminal line not written`. No other step's bracket is opened or closed by fleetd; that is still open work.
- **Auto-merge** (`orchestration.py`). `gather_merge_inputs(ctx)` is the only reader: mode, Merge Policy and integration branch from the worker's env file, class from `notes.md`, outcome, PR number and ticket branch from the log, the review route from `phase-route.sh`, the repository from `META|pr-created`. `decide_merge(inputs)` is pure and answers `merge`, `skip`, `observed` or `live` (read the pull request, then ask again). `run_auto_merge` executes. Rule for rule `auto-merge.sh`, plus one: a pull request GitHub reports MERGED is `META|auto-merge|info|observed: merged by worker`, and nothing is merged. Every skip is `META|pr-auto-merge|skip|<CODE>: <reason>, not auto-merging`, never silent. Codes: `MERGE_INPUT_MISSING` (names the input: autonomy, complexity, outcome label, PR number), `NOT_ELIGIBLE`, `MERGE_AUTHORIZATION`, `PR_REVIEW_NOT_OK`, `PR_NUMBER_INVALID`, `PR_BRANCH_UNRECORDED`, `PR_HEAD_UNREADABLE`, `INTEGRATION_PR_GUARD`, `PR_HEAD_MISMATCH`, `PR_CLOSED`. A merge is `META|pr-auto-merge|done|<n>`; a failed `gh pr merge` is `META|pr-auto-merge|warn|…` and the ticket goes on. `lib/tests/fixtures/merge-rule/table.tsv` is asked of `run_auto_merge` and of the reap path; its sixth column names the case rows (review not OK, missing input, two repositories, already merged).
- **Feedback check.** The last entry of the record is `router-step.sh pr-feedback-check` (`router_step.pr_feedback_check`), run after the merge, off the lock. Its `NEXT` is stored in the record and passed into `next_step(…, pr_feedback=…)`, which only routes on it (`route_pr_feedback`): `STEP_6` merged or closed, `STEP_5_5` an account whose `authorAssociation` is `OWNER`, `MEMBER` or `COLLABORATOR` commented (an association, not a permission: a `MEMBER` may be read-only; other comments are counted in one `META|pr-feedback-check|info|ignored <n> comment(s) …` line and route nowhere) (unless `PR_FEEDBACK_CYCLE` reached the table's cap, which is gate-stop `PR_FEEDBACK_EXHAUSTED`), else `STEP_5`. A failed `gh` call is `STEP_5` plus the script's `META|pr-feedback-check|warn` line; a timeout is the same with fleetd's line; a script with no such subcommand is `ROUTER_STEP_UNAVAILABLE`. A finished STEP_5_5 runs the check again. A reconcile agent that exits non-zero or stops at a gate ends the ticket.
- **`PR_ITERATE`** is a table row with `"render": false` (not in SKILL.md, no alias), built by `build_phase_spawn` like every step. After it is reaped fleetd runs `gate-check.sh --mode reapprove` as it runs the entry gate: exit 0 spawns STEP_4, exit 1 is a gate hold that resumes at STEP_4 (detail `reapprove-needs-human` or `reapprove-plan-changed`, from the gate's own outbox record), exit 2 ends the ticket.

Tests: `fleetd/tests/test_post_dispatch.py`, `fleetd/tests/test_auto_merge_supervisor.py`.

**Plan review, STEP_2_2** (0.78.0; `fleetd/tests/test_plan_review_steps.py`, `test_plan_review_dispatch.py`). `lib/plan-review.sh` decides; fleetd calls it through `router_step.plan_review_prepare|done|revise|state`, under the lock (local scripts, named environment, 60 s bound) and whatever `FLEET_ROUTER_STEP_SHELL` says.

- `preamble.run_preamble` sets `TICKET_PLAN_REVIEW_DISPATCH=fleetd`, so a new ticket's log records `router` and ticket-appraise-exec skips its inline review. The mark is write-once: an `inline` ticket stays inline and never reaches STEP_2_2. So with phase dispatch on and `TICKET_ROUTER_PLAN_REVIEW` unset, a new ticket is marked `router` where it was `inline` before 0.78.0, and a complex one gets the separate reviewer worker.
- Dispatch: `prepare`. `spawn` opens the `EXEC|plan-review|waiting|` bracket, then forks the reviewer with the instructions file's text (`spawn_phase(…, instructions=, bracket_open=True)`; the spawn-meta gets `CLOSED=0`). `skip` asks `plan-review.sh state`, and `phase_dispatch.plan_review_skip_decision` maps it: `resolved`/`off` to the gate, `revise` and `stopped` to EXEC, anything else to `PLAN_REVIEW_NO_VERDICT`. `stopped` here is a ticket dispatched again after its `ADVERSARIAL_BLOCKED` stop: EXEC runs from `create-artifact` with its own instructions and a new review follows, as `detect-resume.sh` resumes it.
- Every call gets `--ticket-dir` from `phase_dispatch._resolve_ticket_dir(tid, REPOS_ROOT)`. No workspace is a stop (`META|plan-review|fail|ticket workspace not resolved …`, `PLAN_REVIEW_NO_VERDICT`), never a skip: the script alone would read the ticket as not complex.
- Reap: `done` with the worker's return text, whatever the exit code; the script closes the bracket. `route_plan_review` maps its `PLAN_REVIEW_DECISION`: `advance` STEP_2_5, `retry` STEP_2, `exhausted` `ADVERSARIAL_BLOCKED`, `invalid` or no answer `PLAN_REVIEW_NO_VERDICT`. `next_step` stays pure.
- Revise is read from the log, not from memory: every STEP_2 dispatch of a router-marked ticket asks `state`, and on `revise` spawns EXEC with `--from-step create-artifact` and the `revise` instructions. A fleetd restarted between the review and the revision still spawns the revision. Instructions that cannot be written end the run (`META|plan-review|fail|revise instructions not written`).
- For a router-marked ticket fleetd writes EXEC's `EXEC|exec|done` terminal at reap, unless the worker wrote one: the script goes from `revise` back to `review` on that line. A write that fails ends the run, so a revised plan is never sent to EXEC in a loop.
- Brackets: these two (`EXEC|plan-review`, `EXEC|exec` for a router-marked ticket) and the two review terminals above are all fleetd writes. General bracket handling is still open work.

**Maintenance sequence, STEP_5** (0.78.0; `fleetd/tests/test_sequence_dispatch.py`). One worker per `sequence` entry, built by `build_sequence_spawn`.

- The stored position is `STEP_5#<sub-step>`. `phase_dispatch.sequence_position` is the only writer and `parse_position` the only parser (a test fails when another fleetd module builds or splits one); no index means sub-step 0. Readers of a stored position: `resolve_dispatch_position` and `_dispatch_phase_locked` (parsed), `_record_stale_reason` (parsed to the step), `_transition_allowed_locked` (passed to the hook as stored), `gate_hold.py` (a hold's own position, never a sequence step). `fleet-store.sh` `fleet_store_position` has no caller, and `fleet_store_in_flight` reads ticket ids only.
- A failed sub-step is `META|sequence|warn|<step> failed (exit N, <rung>); warn-continue`, and the next one runs.
- After the last sub-step the position is `STEP_5#<count>` and the closing work is parked for `_drain_offlock`: `gitnexus-refresh.sh` with no lock held (named environment plus the `github` group), then `MAINTENANCE|maintenance|done|clean` and STEP_6 under the lock. `_record_stale_reason` is asked before the refresh and before the closing line; a superseded, stopped or cancelled ticket gets `META|sequence|warn|close skipped: <reason>` and nothing else. A log that already ends with the closing line gets no second one.
- A close parked with no reaped worker (a restart at `STEP_5#<count>`) takes the generation a spawn would get, so the fence check applies to it too.
- A worker adopted after a fleetd restart has no step or sub-step in its child entry (true of every phase worker); the stored position resumes the ticket at the same sub-step, which runs again.
- Rollback: roll back both plugins together or turn phase dispatch off (an older fleetd raises at STEP_2_2 on this table), and clear any `STEP_5#<n>` position (CHANGELOG 0.193.0).

Two seams for the control-plane phases: `spawn_whole_ticket` (`supervisor.py`) is the one builder of a whole-ticket run and refuses when phase dispatch is on; `phase_dispatch.transition_hook(tid, step_from, step_to, position)` is asked before every phase spawn and every terminal, with `position` as stored (`STEP_5#1`; parse it with `parse_position`). It allows everything today. Most triggers fire inside a worker and reach the hook only at the next boundary (`docs/phase-transitions.md`, section 3).

## Worker exit records & recovery

Every worker exit — natural or fleet-killed — is persisted per-generation, never overwriting a prior generation's record:

- `{tid}-gen{N}.json` / `{tid}-gen{N}.stderr` — captured stdout/stderr, opened `O_APPEND` at spawn.
- `{tid}-gen{N}-exit.json` — `{tid, generation, pid, exit_code, exit_type, exited_at, killed_by_fleet, terminal, session_id, last_assistant_message, action, cost_usd}` (+ `suppressed_retry_reason` when set). `killed_by_fleet` is `True` only when written from `kill_worker()`'s own success (never inferred from an exit code); `terminal` reflects whether the ticket's pipeline log already reached `META|outcome|`; `cost_usd` (float or `null`) is the worker's `total_cost_usd`, read from its captured stdout envelope by `worker_cost_usd` (`fleetd/phase_dispatch.py`) on both the reap and fleet-kill paths, **before** the generation-file sweep below runs — reading after would race the sweep and silently return `null` for a file that aged out mid-cycle. `FLEET_WORKER_LOG_RETENTION` (default 3) generations of these files are kept per ticket; older ones are swept at each reap.
- **Cost events**: whenever `worker_cost_usd` finds a value, fleetd appends `{kind:"cost", tid, run_id, gen, phase, usd, observed_at}` to `logs/runs.jsonl` (Commercial Evidence MVP Branch C) via `_append_runs_event` — the same `flock`-guarded, fail-soft append discipline as ticket-auto-pipeline's `run-summary.sh`/`merge-poll.sh` writers to that file. `run_id` is resolved from the last `META|run-id` pipeline-log line only when that line's `gen` matches the reaped/killed worker's own generation; otherwise `null` — an honest gap rather than a mis-attributed run. No cost value found means no event at all, not a null-valued one. Adopted workers (`poll_adopted_workers`) have no captured stdout envelope, so they never produce a cost event.
- `{tid}-gen{N}-hook.json` — written by the `Stop` hook (`ticket-auto-pipeline/hooks/stop-capture.sh`) with `last_assistant_message`, the only channel a headless worker's question travels through (`AskUserQuestion` is absent from the `-p` tool list). Merged into the exit record when present; absent whenever `Stop` doesn't fire — SIGINT and SIGKILL never trigger it, only a cooperative stop or a normal completion do. `hooks/stop-failure.sh` (`StopFailure`) instead appends a `META|worker-api-error|warn|` line to the ticket's own pipeline log when a turn ends on an API error.

A natural (non-fleet-killed) exit over a **non-terminal** pipeline log — the only reliable "did it actually finish" signal — triggers scoped reap-time recovery: `reconcile_orphaned_tickets(scope_tids=[tid])` calls the existing `fleet_reconcile_orphans` (bash), which shares the restart cap / stop-pin / dead-letter logic with startup reconciliation via `FLEET_RECONCILE_TIDS`. Exit code `127` (fleetd's own exec-failure sentinel) and a tripped circuit breaker both skip reconciliation — recorded as `action: "skipped: exec-failure"` / `"skipped: circuit-breaker (...)"` on the exit record — rather than burning a restart credit on a failure that will only repeat.

The pipeline log gains one new `META` step: `META|worker-exit|done|fail|code=<N> type=<T> gen=<G> killed_by_fleet=<bool>`, appended at reap time regardless of recovery outcome.

**Slack notifier** (`lib/fleet-notify.sh`): posts via `chat.postMessage` (never a webhook — webhooks don't return the `ts` a reply thread needs) for a non-terminal natural exit or a dead-letter, never for clean completion. Content is observed facts only — ticket, phase, generation, elapsed, exit classification, recovery decision, and the captured final assistant message when present — deliberately not classified as "question vs. failure." Follow-ups for the same ticket reply into the stored `{tid}-slack-thread.json` thread. Requires `SLACK_BOT_TOKEN` + `SLACK_CHANNEL`; absent or misconfigured, or a transport failure, degrades to a log-only line and never affects reaping, reconciliation, or the daemon.

## Skills

- `fleet-controller` — `/fleet-controller:fleet-controller` slash command. Subcommands: `detect`, `intervene`, `dashboard`, `dispatch`, `feedback`.
- `fleet-env-check` — `/fleet-controller:fleet-env-check` slash command. Validates `LINEAR_API_KEY`, `REPOS_ROOT`, the fleetd worker spawn command (`CLAUDE_BIN`/`CLAUDE_CMD`), and `jq`/`git`/`python3`/`gh`. Read-only, smaller scope than ticket-auto-pipeline's `ticket-env-check` (no hooks/spawn-permission/UAT_URL checks — those are ticket-auto concerns). The same script also runs automatically, deterministically, at fleetd process startup (see "Startup env-check gate" above) — this skill is for a human to run it on demand and see the full table; it is not the only place it runs.
- `fleet-features` — `/fleet-controller:fleet-features` slash command. Lists every opt-in/opt-out feature flag in the marketplace from the catalog `features.json`, the effective value on this host and its source, and recommends what to enable in dependency order. Read-only: `lib/fleet-features.sh --json` does the inventory and value resolution, the skill only presents and recommends and never edits files unless asked. See "Feature catalog" below.

## Shared libraries (`lib/`)

| File | Exports |
|------|---------|
| `fleet-config.sh` | Configuration defaults: `FLEET_STATE_DIR`, `FLEET_KILL_GRACE_SECS`, `FLEET_KILL_VERIFY`, `FLEET_FENCE_ENFORCE`, `FLEET_QUEUE_LOCK_TIMEOUT`. State-directory resolver: `_fleet_state_dir <workspace>`. Control and exchange directories (0.83.0): `_fleet_control_dir [workspace]`, `_fleet_control_dir_or <fallback>`, `_fleet_exchange_dir <tid> [workspace]`; `_fleet_stop_file` builds on the last. All three print today's state directory: see "State file catalogue and resolver". |
| `fleet-log-dir.sh` | `fleet_log_dir_or FALLBACK` — the per-ticket log dir from ticket-auto-pipeline's `lib/log-dir.sh` (bridged from the plugin layout, else `~/.claude/skills/lib`), else FALLBACK. Quiet: no legacy warning, no `STATE_ROOT_STRICT` refusal. Sourced by `fleet-config.sh` (and directly by `fleet-dashboard.sh`, `fleet-feedback.sh`, `fleet-store.sh`); every reader's former `${FLEET_PIPELINE_LOG_DIR:-./logs}` / `./logs` default now goes through it with that old value as FALLBACK, so a host with no anchor reads exactly the dir it read before. |
| `fleet-detect.sh` | 19 detection engines: `detect_phase_failures`, `detect_stalls`, `detect_zombies`, `detect_loops`, `detect_abandoned`, `detect_flow_failures`, `detect_auto_mode_blocks`, `detect_tool_errors`, `detect_planner_feedback`, `detect_blocked_by`, `detect_initiative_dispatch`, `detect_epic_branch_ready`, `detect_runaway_calls`, `detect_workspace_config`, `detect_human_hold`, `detect_observer_findings`, `detect_worker_api_errors`, `detect_stalled_approved_children`, `detect_outbox_staleness`. Aggregator: `fleet_detect_all` outputs JSON. Sourceable library — no `set -euo pipefail`. |
| `pusher.py` (fleetd) | `pusher_pass(log_dir, ...)` / `drain_ticket(tid, ...)` — tracker event-board pusher (tracker-event-board-pusher, Phase B2). Glob-discovers `*-outbox.jsonl` files under the pipeline log directory (never a registry) and, per ticket and per board in `FLEET_BOARD_DRIVERS`, drains unconsumed outbox entries in `seq` order via subprocess calls to `lib/board-cursor.sh` (`get`/`advance`) and the driver's own `apply` CLI — the identical contract `skills/ticket-flow/outbox-drain.sh` uses, so a ticket's board state after a drain never depends on which of the two drained it. Locking is Python's own `fcntl.flock` on the same lock-file path the bash cursor library locks (flock contention is per-inode, so this correctly excludes bash callers too). Wired into `Supervisor.run_observe` on its own cadence (`_board_pusher_pass`, `FLEET_BOARD_PUSHER_INTERVAL`), gated behind `FLEET_BOARD_PUSHER_ENABLE` (default `false`) — `run_observe` does not call it at all while the flag is unset. |
| `fleet-intervene.sh` | Intervention executor: `fleet_kill_pipeline` (verified escalation with PID-reuse guard), `fleet_can_restart`, `fleet_restart_pipeline`, `fleet_stop_background`. flow.sh mutex-aware, `FLEET_DRY_RUN` guard. |
| `fleet-monitor.sh` | Monitor loop: `fleet_monitor_cycle` (one detection + intervention pass), `fleet_monitor_loop` (continuous polling with stop-file gating). Never starts workers (PO-2): restart decisions go to the spawn queue in every mode, and `_spawn_queue_consume` leaves live entries for fleetd (no removal, no owner record), printing `PENDING:spawn tid=...` per entry and dropping only terminal-log stale entries, under `flock`. |
| `fleet-store.sh` | Read-only bash access to the fleet state store via the `sqlite3` CLI: `fleet_store_ready`, `fleet_store_sql`, `fleet_store_pipeline_rows`, `fleet_store_owner`, `fleet_store_is_owned`, `fleet_store_position`, `fleet_store_last_activity_epoch`, `fleet_store_in_flight`, `fleet_store_fence_allows`, `fleet_store_worker_by_session` (session_id → `tid\|generation`, the `ticket-auto-pipeline/hooks/stop-capture.sh` and `stop-failure.sh` resolution path). Every function degrades to "no store" rather than failing, so a host with no fleetd — or no sqlite3 — keeps working on the file path. Ticket ids and session ids are validated against an identifier alphabet before reaching an SQL string, not escaped. |
| `fleet-plugin-cache.sh` | `fleet_cache_find <plugin> <relpath>` ([#468](https://github.com/willard-pro/claude-plugins/issues/468)) — version-aware plugin-cache lookup (`installed_plugins.json` `installPath` first, then numeric version order over cache dirs). fleet-controller's own copy of ticket-auto-pipeline's `plugin-cache.sh` contract, since it has to find that plugin's files through this lookup. Used by `fleet-intervene.sh`'s post-mortem resolver. Always returns 0. Run as a script, `fleet-plugin-cache.sh run [--summary-file] <relpath> [args...]` is the one locator the fleet-env-check and fleet-features skills call (skill-deterministic-extraction 6c): `fleet_cache_find fleet-controller <relpath>`, else `$CLAUDE_PLUGIN_ROOT/<relpath>`, run with bash, output buffered through a private mktemp file (`OUTPUT_FILE_MISSING` when empty). Guarded by `lib/tests/test-fleet-skill-locator.sh`. |
| `fleet-registry.sh` | Run registry + generation fence helpers: `registry_write`, `registry_read`, `registry_pid`, `registry_generation`, `registry_exists`, `registry_clear`, `fence_write`, `fence_read`, `fence_is_superseded`, `fence_clear`. Per-ticket JSON files; no shared-file races. |
| `fleetd/otel.py` | OTel exporter — derives GenAI-convention spans from the pipeline and activity logs, ships OTLP. Pure stdlib at import time; the `opentelemetry` dependency is lazy and inside the exporter process. Supervised by fleetd under the fixed id `otel-exporter`. |
| `fleet-dashboard.sh` | Dashboard renderer: `fleet_render_dashboard` / `fleet_render_dashboard_from_data` (terminal health table) and `fleet_write_report` / `fleet_write_report_from_data` (markdown report). |
| `fleet-dispatch.sh` | Planned-ticket dispatch. Enumerates initiative epics from local epic manifests (`fleet_local_epics`, `tracker-planner-and-fallback-cutover`) filtered to `dispatch=true`, no live Linear query for population — `get_issue` is still called, but only for a child that already passed local eligibility, to read its priority (the one field not in the manifest schema). Ensures the epic branch exists in **every** working repo under `REPOS_ROOT` before enqueue (multi-repo precondition — creation failure in any repo gate-stops with `EPIC_BRANCH_UNAVAILABLE` — emitted to **stdout** (with a stderr copy) since GitHub #381, because `supervisor.py`'s `dispatch_epic` reports the last stdout line to the `/dispatch` caller and a stderr-only gate-stop rendered as a clean empty no-op; the failing push's own reason is appended to the line; sync failure in one repo warns and continues). **Readiness exclusion** (dor-readiness-gate-foundation task 7.1, evaluated before `blocked-by` resolution, independently of it): each child's `ensure_ticket_readiness` is checked (computing and caching a never-scanned child's verdict, never treating "no cached verdict" as permanently excluded) alongside a live, always-fresh `ticket_dispatch_blocked_by_flags` check for a `needs-info` flag — never satisfied from a stale cached readiness verdict, so `/ticket-approve`'s needs-info clear un-gates a child on the very next pass. Either condition excludes the child and counts it under a distinct `not_ready_count` (reported in the dry-run/live summary line as `not_ready N`), kept separate from `blocked_count` so a fleet idling on readiness reads differently from one idling on dependencies. Resolves `blocked-by` dependencies from each ticket's own manifest field against local pipeline-log terminal state, orders tickets by explicit dispatch rank (`Urgent`→`High`→`Medium`→`Low`→`No priority` last), writes spawn queue JSONL with `generation` field via shared `_fleet_queue_append` (flock, retry, dead-letter). Respects `FLEET_MAX_CONCURRENT` and `FLEET_DRY_RUN`. A cancelled child (`ticket_is_cancelled`, GitHub #770) is never enqueued, whatever its `dispatch` flag, and is printed as `  cancelled <ID> — …` on every pass: its epic cannot reach "all children Done" (`epic_branch_children_done`) while it lists that child. The `cancelled:` outcome `/ticket-cancel` writes classifies `done` in `fleet_ticket_terminal_state` and `_log_reached_terminal`, so nothing resumes it. |
| `fleet-feedback.sh` | Feedback aggregation. Scans pipeline logs for `META\|planner-feedback`, groups by `{initiative-id}`, computes confidence drift, writes `$REPOS_ROOT/.ticket-auto/initiatives/{ID}/feedback/{rundate}.json`. **Readiness-gap scan** (readiness-feedback-loop): independently scans every pipeline log for `META\|gate-stop\|fail\|TICKET_NOT_READY` and `VERIFY\|pre-flight\|fail\|No test user found`, regardless of whether that ticket has a `planner-feedback` entry — an initiative whose tickets only gate-stopped (never reached implement) still gets a feedback file, with the summed `summary.readiness_gaps` (gate-stop count, per-code breakdown, no-test-user count, affected tickets) populated and the planner-feedback fields at their explicit empty/zero default. `summary.readiness_gaps` is present, possibly empty, on every written file — never an absent key. Consumed by `ticket-planner`'s `planner-replan.sh` (report-only, see its CLAUDE.md row) and by `ticket-retro`. |
| `fleet-env-check.sh` | Standalone (not sourced) — validates `LINEAR_API_KEY`, `REPOS_ROOT`, `GITHUB_PERSONAL_ACCESS_TOKEN`/`GH_TOKEN` (only required when `FLEET_EPIC_AUTO_PR=true`), `SLACK_BOT_TOKEN` (optional), the fleetd worker spawn command (`CLAUDE_CMD` if set, else `CLAUDE_BIN`) including its permission mode, and `jq`/`git`/`python3`/`gh` presence. `LOG_DIR_ANCHOR` row (state-root-anchor): compares `$REPOS_ROOT/.ticket-auto/log-dir` (REPOS_ROOT from env, else CLAUDE.md) with fleetd's log dir (`--log-dir PATH`, else `FLEET_ENV_CHECK_LOG_DIR` which fleetd sets, else `FLEET_PIPELINE_LOG_DIR`, else `FLEET_STATE_DIR`), `realpath` both sides: `ok` equal, `info` absent or fleetd's dir unknown, `warn` non-absolute anchor, `fail` + an issue (`FAIL log-dir-anchor-mismatch`) when they differ — which fails fleetd's boot gate. Same `NAME\|STATUS\|VALUE\|LOCATION\|NOTE` pipe-delimited contract as ticket-auto-pipeline's `env-check.sh`. Masks secret values to `****` + last 4 chars — never echoes secrets in full. The live permission probe (an actual worker turn) is opt-in via `FLEET_ENV_CHECK_LIVE_PROBE=true` — off by default so `make test`/CI never spawns a real worker. |
| `fleet-features.sh` | Standalone (not sourced) — `fleet-features.sh [--workspace DIR] [--json] [--no-env] [--catalog FILE]`. Resolves every catalog flag's effective value with its source: process env → `export NAME=value` in `DIR/fleet-start.sh` (parsed as text, never sourced or executed; a `$(...)`/`${...}` value is skipped as dynamic) → `.env.NAME` in `DIR/.claude/settings.local.json` → catalog default. `DIR` = `--workspace`, else `$FLEETD_WORKSPACE`, else cwd. Marks unmet `requires` (other flags, env vars by presence only, manual steps). Never prints a value whose name matches `KEY\|TOKEN\|SECRET\|PASS\|HEADERS`. Backs the `fleet-features` skill. |
| `fleet-notify.sh` | `fleet_notify_gate_held <tid> <state_dir> [held_at] [why] [hold_id] [log_file]` (one-approval-action): the 6th argument is the ticket's pipeline log; when given, `_fleet_gate_held_question` runs `hold-question.sh text <tid> auto <log>` (found in `CLAUDE_SKILLS_LIB`, the monorepo sibling, then `~/.claude/skills/lib`; `env -i`, 5 s timeout, same character check as fleetd) and appends the line. `fleet-reconcile.sh` passes it; fleetd does not (it appends its own question to `why`), so nothing is asked twice. With no `why` the message says "The ticket is waiting for a person's approval.", no longer "Complex ticket held at the Approve gate". Deterministic Slack notifier: `fleet_slack_post <tid> <state_dir> <text>` (transport — `chat.postMessage`, persists/reuses `{tid}-slack-thread.json`'s `ts`), `fleet_notify_worker_event <tid> <state_dir> <event_type> [detail]` (`event_type`: `non-terminal-exit`\|`dead-letter` — builds the message from the ticket's exit record + pipeline log). Called from `supervisor.py`'s reap path and from `fleet-reconcile.sh`'s dead-letter branch. `fleet_notify_hold <tid> <state_dir> <transition>` (`transition`: `created`\|`escalate`, human-hold-protocol) reads the latest valid `META|human-hold` record straight from the pipeline log — REASON, BLOCKS, numbered questions, observed facts only, never a classification of what the question means — and posts once per hold, escalating once more at `FLEET_HOLD_ESCALATE_HOURS`. Its idempotency deliberately does **not** key off the fleet state store's `notify_state` column despite design.md D7 naming that column authoritative: a bash library has no write access to the store (fleetd is its sole writer), and the row carries no question text regardless. It keeps its own per-ticket sidecar instead (`{tid}-hold-notify.json`), the same pattern `fleet_slack_post` already uses for its own thread-ts bookkeeping — restart-safe and failure-retried by construction, just not through the row. `fleet_notify_readiness <tid> <state_dir> <reason>` (`reason`: `stale`\|`blocking-sibling`, dor-readiness-gate-foundation Decision 10) is D-18's own notifier, built on the identical sidecar-with-a-content-key idiom — one JSON object per ticket keyed by reason rather than one sidecar file per reason, since a ticket can be both stale and blocking a sibling at once and each reason's own "sent" state must survive the other reason's write. Fires at most once per `(tid, reason)`; never touches severity — every severity-capped-at-1 detector in this codebase pairs its cap with an active push, since a WARN nobody actively reads is the same failure shape as the invisible-hold incidents `fleet_notify_hold` (PR #326) already fixed once. `fleet_notify_gate_stop` (any terminal `META|gate-stop`) ends with the next step for its code (`_fleet_gate_stop_next_step`): `REGRESSION_RISK_UNACKNOWLEDGED` names `bash ~/.claude/skills/lib/regression-ack.sh <TID>` first (plus a manifest fix for `reason=record-failed`), since a resume alone stops on the same gate; every other code gets the generic `fleet-dispatch.sh <EPIC> --resume` line. For `REGRESSION_RISK_UNACKNOWLEDGED` it also posts one tracker comment (`_fleet_gate_stop_comment`, linear-api.sh `save_comment`) with the same instruction and a fixed sentence per `reason=` value, never the raw log detail; it has its own sidecar (`{tid}-gate-stop-comment.json`, keyed on code + detail), so it is posted once per stop, without Slack configured too, and a failed post is retried on the next pass without resending Slack. All fail-soft throughout. Epic walkthrough (epic-walkthrough): `fleet_epic_walkthrough_sidecar <epic> <state_dir>` (the mark's path), `fleet_epic_walkthrough_text <epic>` (the message), `fleet_epic_walkthrough_claim <epic> <state_dir> [child_count]` (exit 0 for the one claimant; exit 1 when the mark exists, the state dir is not writable, or the epic id has a character outside `[A-Za-z0-9_-]`) and `fleet_notify_epic_walkthrough <epic> <state_dir> [child_count]` (claims, then `fleet_slack_post`; always returns 0). See "Epic walkthrough message" below. |
| `run-score-export.sh` | `run_score_export_sweep RUNS_FILE` (langfuse-evidence-layer Phase 5 — run-score-export). Reads `runs.jsonl`, ships one Langfuse score per finished-run field (outcome, verify/review/fix/reconcile counters, cycle time, cost, complexity-estimate accuracy, gate-stopped, failure class/phase from `exit-path.sh`, bridged from ticket-auto-pipeline the same way `linear-api.sh` is) plus a ticket-level rollup (`ticket_runs`, `ticket_cost_total`, `ticket_cycle_ms`, `ticket_first_pass_success`) once a merge decision is known for that run — resolved from a separate `merge`-kind event, never the run event's own (possibly stale, append-only) field. Off by default (`FLEET_SCORE_EXPORT_ENABLE`) and credential-gated (`LANGFUSE_HOST`/`LANGFUSE_PUBLIC_KEY`/`LANGFUSE_SECRET_KEY`); no credentials, an unreachable backend, a request timeout, or a malformed record each warn and continue, never gating the sweep's caller. Idempotent via a per-run-id cursor (`score-export-cursor.json`) that is advisory only — every score's `id` is a deterministic hash of `(run_id, score name)`, so a lost cursor re-ships harmlessly. Cost prefers a `cost` event; when a worker was killed before writing one, falls back to `run.tokens` × a local, fleetd-owned `fleetd/model-pricing.json`, stamping `cost_source=tokens` vs `envelope`. Invoked from `supervisor.py`'s `_score_export_sweep`, on the same periodic cadence as `_merge_poll_sweep`. |

### Canonical library sources (dependency bridge)

Fleet controller depends on libraries defined in `ticket-auto-pipeline/`:
- `linear-api.sh` — GraphQL API client (used by `fleet-dispatch.sh` for Linear queries)
- `heartbeat.sh` — Heartbeat log helpers (used by `fleet-monitor.sh`, `fleet-dashboard.sh`, `fleet-intervene.sh`)
- `exit-path.sh` — `derive_failure_class`/`derive_failure_phase` (used by `run-score-export.sh` to score a finished run's failure class and phase)
- `planner-context-extract.sh` — the anchored, fence-aware Planner Context block reader (used by `fleet-feedback.sh`'s `_fleet_confidence_predicted`, which reads the `**Confidence:**` field the planner actually writes — GitHub #513)

These are sourced via `_source_if_missing` from `~/.claude/skills/lib/` (synced by the ticket-auto-pipeline SessionStart hook). Fleet controller does NOT maintain its own copies — it bridges to the canonical sources.

## Feature catalog (`features.json`)

Every boolean feature flag in the marketplace — fleet-controller, ticket-auto-pipeline and ticket-planner — has one entry in `fleet-controller/features.json`: `name` (env var), `plugin`, `default` (as the code applies it), `on_value` (the value that means enabled; `true` unless stated, `1` for `FLEETD_SPAWN_ENABLED`, `on` for `TICKET_CREATE_GUARD`), `category` (`feature` \| `safety` \| `strictness` \| `debug-escape-hatch` \| `intentional-off`), `summary`, `values` (optional: the allowed values of an enum setting such as `FLEET_WORKER_AUTONOMY`; the gate then also matches `${NAME:-v}` and `os.environ.get('NAME', 'v')` with any literal default), `requires` (`{"flag": X}`, `{"env": X, "or_env": Y}`, or `{"step": "..."}`), `recommend` (`on` \| `off` \| `situational`), `why`, `docs`, and optional `default_exceptions` for a flag whose call sites genuinely disagree (`FLEET_AUTO_RESTART`: the detector/dashboard read unset as `false` — KILL+RESTART degrades to KILL — while `fleet_can_restart` reads unset as `true`, so orphan-reconciliation restarts happen by default; `DOR_STRICT_TEST_DATA`: unset is `true` on Source-contract bodies only).

**Adding a new opt-in flag requires a catalog entry.** `lib/tests/test-fleet-features.sh` is a drift gate: it scans plugin source (`*.sh`, `*.py`, `skills/**/SKILL.md`; tests, fixtures and openspec excluded) for shell `${NAME:-false|0|off|true|on}` and Python `os.environ.get('NAME', 'D') ==|!= '<bool>'` (multi-line too) and fails on any name that is neither catalogued nor in its commented `IGNORE_FLAGS` list (counters, parsed results, test seams), on any catalog `default` that disagrees with the code, and on a catalog entry no longer found in code.

## Detection engines (19 total)

| # | Detector | What it catches | Severity range |
|---|----------|----------------|----------------|
| 1 | `detect_phase_failures` | `\|fail\|` entries on non-MAINTENANCE phases | 0–3 |
| 2 | `detect_stalls` | Stale heartbeats (last `orchestrator-waiting` or `watchdog\|alive`) | 0–3 |
| 3 | `detect_zombies` | Unresolved `\|waiting\|` entries with no matching terminal | 0–2 |
| 4 | `detect_loops` | Excessive `decision\|loop-back` counts vs configured caps | 0–3 |
| 5 | `detect_abandoned` | Pipeline log exists but no `META\|outcome` after threshold | 0–3 |
| 6 | `detect_flow_failures` | `retry\|flow-sh\|fail` entries in heartbeat log | 0–2 |
| 7 | `detect_auto_mode_blocks` | `check-approval\|fail` + denial patterns in agent logs | 0–2 |
| 8 | `detect_tool_errors` | Deduplicated tool errors in `{tid}-tool-errors.log` | 0–2 |
| 9 | `detect_planner_feedback` | Uncollected `META\|planner-feedback` entries | 0–1 |
| 10 | `detect_blocked_by` | Tickets with `blocked-by:{ID}` where blocker is Done — merge-aware since GitHub #412: a completed blocker whose PR is open, closed unmerged, or of unknown merge state is not Done (`ticket_pipeline_terminal_done`, shared with dispatch's blocked-by resolution, which also names the state in its `blocked by` line). A cancelled blocker (manifest stage `Canceled`, `/ticket-cancel`, GitHub #770) is never Done: dispatch prints `blocked by <ID> (cancelled — …)` on every pass and the dependent stays blocked until a person cancels it too or re-plans | 0–1 |
| 11 | `detect_initiative_dispatch` | Dispatch-eligible epics (local manifest `dispatch=true`, `tracker-planner-and-fallback-cutover`) with undispatched planned tickets — population enumerated from epic manifests, no live Linear query. **Readiness split** (dor-readiness-gate-foundation task 7.3): each undispatched child's `ensure_ticket_readiness` is checked (self-healing a never-scanned child, never a bare read of a possibly-absent `ready` field) and reported in a separate `not-ready` bucket alongside the pre-existing `undispatched` count, rather than the two being folded into one number — so an operator reading the finding can tell "nothing has picked this up yet" apart from "something tried and it isn't ready" | 0–1 |
| 12 | `detect_epic_branch_ready` | Directive-carrying, dispatch-eligible epics with all children Done (per each child's own local pipeline-log terminal state); when `FLEET_EPIC_AUTO_PR=true`, actuates by calling `epic_branch_open_pr` once per tracked repo (never auto-merged). The same scan (`_fleet_scan_epic_branch_ready`) also runs the walkthrough check and the cleanup sweep check for every local epic; see below. An epic whose cleanup sweep is unsettled gets no integration PR | 0–1 |
| 13 | `detect_runaway_calls` | Tool-call count within the current open spawn bracket above `FLEET_RUNAWAY_CALL_THRESHOLD`. Per-ticket. The inverse of `detect_stalls`' activity dimension: a runaway agent never stops calling tools, which looks as healthy to the watchdog as a stalled one looks dead | 0–1 |
| 14 | `detect_workspace_config` | Fleet-wide. The pipeline log directory is missing, is not a directory, or is unreadable. `FLEET_PIPELINE_LOG_DIR` defaults to the *relative* `./logs`, so a fleetd started from the wrong working directory monitors nothing and reports a clean bill of health — this is the only engine that fires when there is no pipeline to inspect. An existing but empty directory is a genuinely idle fleet and stays silent | 0–1 |
| 15 | `detect_human_hold` (human-hold-protocol) | A ticket parked waiting on a person (`held: human` outcome), or a `META|human-hold` record the parser rejected (`parse_status: invalid`, visible regardless of hold state — a swallowed ask is the defect this detector exists to catch). Runs only inside the held-ticket branch, alongside `detect_abandoned`. **The one detector that never exceeds severity 1, for any hold age — this is deliberate, not a bug to "fix" by raising it.** In this codebase severity 2 is already an intervention (`KILL: touch stop files, finalize the pipeline log`). A held ticket has no process to kill — the router exited cleanly when the agent asked — so finalizing would overwrite the `held:` outcome that is the hold's own audit record and the exact line both terminal classifiers key on, making the waiting ticket look *finished* to the machinery that was just taught to recognise it. A future contributor raising this cap would silently reintroduce the log-overwrite bug this detector exists to prevent. Escalation for a long-unanswered hold lives in `fleet_notify_hold` instead (louder notification at `FLEET_HOLD_ESCALATE_HOURS`), never in severity | 0–1 (hard cap) |
| 16 | `detect_observer_findings` (agent-observer) | A `HIGH`-severity finding recorded by the observer sidecar (`fleetd/observer.py`) for the ticket's current open spawn bracket — claim contradictions, scope violations, unexpected tools, runaway cost, etc. Scoped to the bracket via `_spawn_bracket_info`, same pattern as `detect_runaway_calls`: only findings logged (`META\|observer-finding`) since the bracket's `start_iso` count, so a finding from a prior, already-closed bracket never re-fires. **Hard-capped at severity 1, same rationale as `detect_human_hold`** — the observer is deliberately non-authoritative (it never gate-stops or kills a phase on its own), so its bash-side surfacing must never let a finding escalate a healthy-looking pipeline to a `KILL` intervention the observer itself has no authority to request | 0–1 (hard cap) |
| 17 | `detect_worker_api_errors` (issue #341 finding 5) | `META\|worker-api-error\|warn\|` (written by `ticket-auto-pipeline/hooks/stop-failure.sh` when a turn ends on an API error) for the ticket's current open spawn bracket, same `_spawn_bracket_info` scoping as `detect_runaway_calls`/`detect_observer_findings`. Previously write-only — read back only by `exit-path.sh`'s post-hoc retro classification, never while the ticket was still live. **Hard-capped at severity 1, same rationale as `detect_human_hold`/`detect_observer_findings`** — an API error ending a turn is not necessarily this pipeline's fault (a transient provider-side outage reads identically to a genuinely stuck worker from here), so this exists to make sure a human sees the pattern, never to drive a KILL/RESTART on its own | 0–1 (hard cap) |
| 18 | `detect_stalled_approved_children` (issue #342) | Fleet-wide, like #11/#12, enumerated from local epic manifests. For each child of a dispatch-eligible epic: flags one whose manifest `stage` is in `{Ready, Approve, Review, UAT}` (not `Backlog` — dispatch's own Step 2 population; not `Done` — finished) and whose manifest `approved` field is `true`, but has neither a live worker (a `fleet-state.db` `workers` row with `status='running'`, falling back to the same file-based liveness checks dispatch itself uses when no store is available) nor a pending spawn-queue entry. Closes the gap between dispatch's two existing scheduling paths — Step 2 (new, not-yet-dispatched children only) and Step 1.75's `fleet_reconcile_orphans` (resumes a mid-flight child only when ITS PIPELINE LOG shows a crash/orphan/stall signature) — neither of which notices a child fixed/re-approved *outside* the pipeline (directly via `ticket-flow`), which leaves no such log signature and would otherwise sit idle forever, blocking every ticket that names it in its manifest `blocked_by` field. **Readiness gate** (dor-readiness-gate-foundation task 7.4): before any of the above, each candidate child's `ensure_ticket_readiness` is checked first — a not-ready child is never reported as a stalled/liveness finding (that framing implies "something should resume this," which is wrong for a ticket a person hasn't finished specifying) and never auto-resumed. Instead `_fleet_sa_report_not_ready` (task 7.5) emits a distinct finding, but only for a not-ready child that is either stale (not-ready for longer than `FLEET_READY_STALE_HOURS`, default 48h, measured from the manifest's own `ready.checked_at`) or named in a sibling's `blocked_by` array — a not-ready ticket with neither trait is silently skipped, unchanged from the pre-readiness "not reported as stalled" behaviour. Both readiness finding shapes call `fleet_notify_readiness` (task 7.9, mirrors `fleet_notify_hold`'s sidecar idiom, fires at most once per `(tid, reason)`). **Actuation**: opt-in via `FLEET_AUTO_RESUME_STALLED` (default `false`), mirroring `FLEET_EPIC_AUTO_PR`'s exact detect-then-optionally-actuate shape (see #12) — when `true`, enqueues a resume entry for the flagged tid via the same `_reconcile_entry` (`fleet-reconcile.sh`) the manual-requeue/campaign-resume workaround already uses (`dispatch_type` stays `"initial"`, matching every entry this codebase writes — there is no `"resume"` dispatch_type; resume vs. fresh dispatch is distinguished only by the `reason` string). With actuation off (default), the finding is reported and nothing is enqueued — a diagnostic `POST /dispatch` call never gains an unconditional side effect of starting new implementation work on a ticket nobody just decided to move forward | 0–1 |
| 19 | `detect_outbox_staleness` (tracker-event-board-pusher; real projection since tracker-flow-projection-cutover) | Compares a ticket's event outbox latest `seq` against each configured board's own cursor file (`.{tid}-cursor-{board_id}.json`, read directly via `jq` — never the locked cursor library, since detection only needs a read). Flags a `(ticket, board)` pair whose oldest unconsumed entry is older than `FLEET_OUTBOX_STALE_THRESHOLD_SECS`. Also checks the ticket's pipeline log for a `META\|board-dead-letter` marker — a dead-lettered entry reports as a **lost** mutation, not a pending one. Runs regardless of held/not-held — staleness is a property of the outbox/cursor files, not of a live process. **Hard-capped at severity 1, same rationale as `detect_human_hold`/`detect_observer_findings`/`detect_worker_api_errors`** — there is no process to kill. Detection only — never drains, dispatches, or mutates anything; `BOARD_PROJECTION_STALLED` (raised by the pusher/`outbox-drain.sh` itself at dead-letter time, not by this detector) is the louder operator signal for the lost-mutation case | 0–1 (hard cap) |

**Epic walkthrough message** (epic-walkthrough, 0.71.0; `FLEET_EPIC_WALKTHROUGH_NOTIFY`, default `true`). `_fleet_scan_epic_branch_ready` calls `_fleet_epic_walkthrough_check <epic> <workspace>` for each local epic, directly after the epic id is read and before the stage and branch filters. So the check also covers an epic with no Branch Directive and an epic at Review or UAT. It is not a detector: it prints nothing on stdout, always returns 0 and never changes the scan's JSON result or severity.

- **When the message is sent.** Six checks, cheapest first: the flag is not `false`; the epic's manifest stage is not `Done`; the mark does not exist; every child is Done (`epic_branch_children_done`); at least one child has a non-empty `artifacts/recordings/manifest.jsonl` (ticket dirs are looked up with `resolve_ticket_dir` under the current directory, then under `REPOS_ROOT`); the claim succeeds. Then `fleet_notify_epic_walkthrough` posts fixed text plus the epic id: `Every ticket of <EPIC> is Done. To watch the epic as one film, run from the tickets root: bash ~/.claude/skills/lib/record-stitch.sh video --epic <EPIC>. It builds the video when usable frames exist.` (the command is in backticks in the message). Fleet renders nothing.
- **"Done" is the pipeline's terminal-done** (`ticket_pipeline_terminal_done`: the pipeline log and the merge record). It is not the tracker column.
- **The mark.** `<state_dir>/<EPIC>-walkthrough-notify.json`, `{"claimed_at": "<UTC>", "children": <n>}`. `fleet_epic_walkthrough_claim` writes it with `set -o noclobber` in a subshell, before the post, so the write fails when the file exists and only the claimant posts.
- **Any process that runs the scan may send it.** The scan runs inside `fleet_detect_all`, which the one-shot dashboard, `fleet-monitor.sh` and fleetd (through a bash subprocess; there is no Python port) all call.
- **Limits, accepted because the message is a hint.** It is sent at most once per epic. It is lost when Slack fails after the claim (`fleet_slack_post` returns 0 in every case, so the caller cannot tell). A wiped state dir lets it be posted again. No message for an epic first seen at stage `Done`, for a child added after the message, or for an epic with a cancelled child (its children are never all Done). No message while the scan returns early (`get_issue` or `epic-branch.sh` not loadable), and none while a child's ticket dir cannot be found from the scanner's current directory or `REPOS_ROOT`; that last case marks nothing, so a later scan from the tickets root sends it. With Slack not configured the epic is still marked; the log-only line goes to the scan's stderr, which `fleet_detect_all` hides.
- **Tests.** `lib/tests/test-detect-epic-branch-ready.sh` (cases named `walkthrough: …`; the file exports the flag as `false` for its older cases and the walkthrough cases unset it) and `lib/tests/test-fleet-notify.sh` (`test_walkthrough_*`).

**Epic cleanup sweep** (epic-cleanup-sweep, 0.73.0; `FLEET_EPIC_CLEANUP_SWEEP`, default `false`). `_fleet_scan_epic_branch_ready` calls `_fleet_epic_cleanup_sweep_check <epic> <workspace>` for each local epic, right after the walkthrough check. It is not a detector: it prints nothing on stdout, always returns 0 and never changes the scan's JSON result. The work (collect the notes, create the ticket, mark and attach it) is ticket-auto-pipeline's `lib/epic-cleanup-sweep.sh`; fleet owns only when it runs.

- **Guards, in order.** The flag is `true`; `FLEETD_SCAN=1` (only fleetd's scan subprocess has it); the epic id has only `[A-Za-z0-9_-]`; `LINEAR_API_KEY` and `REPOS_ROOT` are set (else one stderr line). Then, under `flock -n` on `<state_dir>/<EPIC>-cleanup-sweep.lock`: first-enable baseline; a final state (`baseline`, `none`, `done`, `failed-final`) returns; the epic manifest has `dispatch=true`; every child is Done; the stage is not Review, UAT or Done. A scan that cannot take the lock skips the epic. A state of `creating`, `created` or `failed` skips the last three guards and calls the script again; a `failed` state is not called before its `next_try_at`.
- **State.** `<state_dir>/<EPIC>-cleanup-sweep.json`, written by the script. Fleet itself writes only `baseline` and `none` (an epic already at Review or UAT; with notes there is also one warn line). Other files in the state dir: `<EPIC>-cleanup-sweep.lock`, `<EPIC>-cleanup-sweep-notified`, `cleanup-sweep-enabled-at`, `cleanup-sweep.log`. Never delete a state file to retry.
- **First enable.** The first fleetd scan with the flag on is the baseline scan. At its end `_fleet_ecs_baseline_all` gives `baseline` to every local epic whose children are all Done and that has no state file, whatever its `dispatch` flag (the scan itself lists only `dispatch=true` epics), and then `cleanup-sweep-enabled-at` is written. A `baseline` epic is never swept, also when dispatch is turned on later. A scan killed half way is a baseline scan again.
- **`FLEETD_SCAN`.** `supervisor._detection_scan_env` sets it on the scan subprocess only, not in fleetd's own environment, so no worker has it. A person must not set it.
- **Adoption.** The script adopts a ticket found by the duplicate check only when it is the single, fresh ticket with the nonce marker line in its description, never by its title (see the `epic-cleanup-sweep.sh` row in `ticket-auto-pipeline/CLAUDE.md`). Fleet passes the resolved `create.sh` in `EPIC_CLEANUP_SWEEP_CREATE_SH`.
- **The hold.** `_fleet_epic_cleanup_sweep_holds` reads the state file. While it says `creating`, `created` or `failed` and the flag is on, the scan skips the integration PR and the epic state advance for that epic, for every caller of the scan. The finding text does not change.
- **Giving up.** At `failed-final` the check sends one Slack message (`fleet_slack_post`) and writes one line to `<state_dir>/cleanup-sweep.log`, once per epic (mark `<EPIC>-cleanup-sweep-notified`). The epic is not held.
- **Files.** The script, `create.sh` and the notes collector are found in the sibling `ticket-auto-pipeline` checkout first, then under `~/.claude/skills` (`_fleet_pipeline_file`). Without `create.sh` the script is not called.
- **Dispatch.** The cleanup ticket's own manifest says initiative `_adhoc`; it is dispatched because the epic's `children[]` lists it. A cancelled cleanup ticket does not get the "cannot integrate" line (`fleet-dispatch.sh`); it prints `cancelled <ID> — not dispatched; it is the cleanup ticket of <EPIC> and does not hold the epic`.
- **Limits.** The walkthrough message, when not yet sent, waits until the cleanup ticket is Done. Turning the flag off stops creation only: an attached cleanup ticket still holds its epic, and an unsettled state holds nothing. Without `FLEET_AUTO_DISPATCH` the cleanup ticket and its epic wait for a person. The ticket follows the normal approval and merge rules (`semi-auto`: a complex one waits for a person; a Rough or Hard pull request waits for a person's merge). An epic moved to Review or UAT by a person before the sweep gets no ticket. A Slack failure after the notice mark loses the message; the log line is still written. After a crash between create and the state write plus a wiped state dir, the first ticket stays an orphan and a second is created. An unreadable state file is one stderr line per scan and never settles by itself.
- **Tests.** `lib/tests/test-detect-epic-branch-ready.sh` (cases named `sweep: …`, stubbed script), `lib/tests/test-fleet-dispatch.sh`, `fleetd/tests/test_detection_scan_env.py`.

## Fleet state store (SQLite)

`fleetd/store.py` over `fleetd/schema.sql`. One database holding fleet-controller's operational state, replacing both the per-ticket JSON file conventions and the habit of answering "what is happening right now" by globbing `logs/*-pipeline.log` and re-parsing them on every sweep.

**Authorship decides authority.** Two classes of table, and the distinction is the design:

| Class | Tables | Authority |
|-------|--------|-----------|
| fleetd-authored | `tickets`, `workers`, `phase_runs` | Authoritative. fleetd performed the dispatch, so it knows these first-hand rather than inferring them. Nothing else writes them. |
| projection | `log_events`, `phase_results`, `activity_events` | The append-only logs remain the source of truth. On disagreement the log wins. All are rebuildable from the logs alone. |

**fleetd is the sole writer.** Every phase is an independent `claude -p` process and every tool call fires a `PostToolUse` hook; letting either write here would put dozens of uncoordinated short-lived writers on the write path. They keep appending to their logs — no change required of them — and fleetd ingests. WAL mode lets detectors and dashboards read while the writer works. Bash reads through `lib/fleet-store.sh`, which uses `sqlite3 -readonly`.

**Location and lifecycle.** `${FLEET_STATE_DIR}/fleet-state.db` (falling back to the workspace, via the same `_fleet_state_dir` resolver every other piece of fleet state uses), so it inherits the reboot-surviving lifecycle the run registry and fence markers already have. No separate backup: everything that matters for recovery is either derivable from the logs or re-imported from the registry files on next start. `log_events` and `activity_events` are pruned past `FLEET_STORE_EVENT_RETENTION_DAYS` (default 30) — safe because they are projections, and retention is about query cost, not durability. Deleting the database costs a slow cold start, never data.

**Startup.** `scan_workers` runs `_store_bootstrap` after registry adoption: `import_legacy_state` adopts surviving `*-run.json` and `*-fence` files, then `ingest_workspace` projects the logs. Idempotent, and also the recovery path when the database has been deleted. Each detection cycle calls `_store_sync` first, which ingests only the bytes written since the last pass.

**Fail-soft everywhere.** Every store call in `supervisor.py` goes through `_store_do`, which swallows all exceptions and warns once per distinct failure. A supervisor that cannot open its store must still supervise processes: losing the store costs a slower cold start, losing the supervisor loses the fleet. `FLEET_STORE_ENABLE=false` disables it entirely.

**Fence files are still written.** `_write_fence_files` writes both the store row and the `{tid}-fence` marker. `flow.sh`'s fence guard runs inside a worker and still reads the file; dropping it would let a superseded generation's Linear mutations through, which is the one thing the fence exists to prevent. The file goes away when every consumer reads the store.

**Schema versioning.** `store.py:SCHEMA_VERSION` (currently 2) is refused upward unconditionally — a database written by a newer fleetd may have moved a column this code reads by name, and a supervisor that misreads which processes are alive is the one class of error it must not make. A store found at an *older* version migrates forward automatically, but only when every step in the gap is declared `additive` (new column with a default, new index, new table) in `store.py`'s per-version migration table — a rename, drop, type change or tightened `CHECK` refuses with a message distinguishing it from the upward refusal, and the store must be recreated. The v1→v2 rename (`gate_held`/`gate_hold_reason`/`gate_held_at` → `held`/`hold_reason`/`held_at`) is the one declared non-additive exception, taken because no production store existed at the time; every version from v2 onward must either be additive or ship a real migration.

**Hold state is kind-agnostic.** `tickets.held`/`hold_kind`/`hold_id`/`hold_reason`/`held_at`/`hold_generation`/`hold_attempts` describe a hold regardless of what caused it. `Store.set_hold`/`release_hold` are the only two hold transitions and both are conditional `UPDATE`s whose rowcount is the idempotency proof — no lock, no read-then-write window. `hold_kind='human'` (human-hold-protocol) now has a registered release predicate (`gate_hold._reconcile_human_hold`, dispatched the same way as `'gate'`) — but, like `'gate'`, **no live caller creates the row yet**: `store.set_hold` is exercised only by tests for both kinds, a pre-existing, explicitly accepted gap (see `gate_hold.py` above, "has no live caller"). What human-hold-protocol shipped as genuinely live today is the parts that never touch this store at all: the pipeline-log parser, the `held: human` outcome branch, and the log-driven `detect_human_hold`/`fleet_notify_hold`. `notify_state`/`notified_at`/`escalated_at` are likewise schema-only: created, written by nothing — `fleet_notify_hold` keeps its own per-ticket sidecar file instead, since a bash library cannot write this store regardless (see `fleet-notify.sh` above).

**Detector input.** `fleet-detect.sh` reads pipeline-log lines through one seam, `_pipeline_rows`, which returns store rows when a store is available and file lines otherwise. One seam rather than a store-backed variant per engine: the filtering, thresholds and severities stay literally the same code, which is what makes the parity assertion (`lib/tests/test-fleet-store-parity.sh`) cheap and meaningful. The heartbeat-log engines (`detect_stalls`' heartbeat dimension, `detect_loops`) and the Linear-API engines are unaffected — the store does not ingest those inputs.

## OTel exporter

`fleetd/otel.py` derives OpenTelemetry GenAI-convention spans by tailing the
pipeline log and the agent-activity log, and ships them to an OTLP collector.
Off by default (`FLEET_OTEL_ENABLE=false`).

```bash
python3 -m pip install -r fleet-controller/fleetd/requirements-otel.txt
export FLEET_OTEL_ENABLE=true FLEET_OTEL_ENDPOINT=http://collector:4318
# fleetd spawns and supervises it; or run it standalone:
python3 fleet-controller/fleetd/otel.py --log-dir ./logs
```

**Derived, never hand-instrumented (D5).** No phase skill, hook, or fleetd
module emits a span at the point of action. A log `printf` and an OTel SDK call
sitting side by side eventually disagree — a new phase gets one and not the
other — and then two things claim to say what happened. There is one writer of
truth (the log) and one reader that translates it, which also means a new phase
skill is traced correctly by writing its log lines correctly and nothing else.

**Downstream, never authoritative (D5).** `detect-resume.sh`, the gate scripts,
`fleet-detect.sh` and `dashboard.py --fleet` all read the pipeline log directly.
Nothing waits on the exporter or notices its absence. Stopping it, or pointing
it at a collector that is down, costs traces and nothing else — the SDK retries
with backoff and the process exits cleanly.

**Span model (otel-span-identity, langfuse-evidence-layer).** One root span per
**execution** — keyed by `(ticket, run_id)`, not ticket alone, so a ticket's
separate runs are separate, comparable traces — opened on first sight (a
provisional key if the run id isn't known yet, re-keyed on first sight per
SI1) and closed on `META|outcome`, on `META|dead-letter` (LANGFUSE_ROOT_SPAN_UNCLOSED,
issue #360 — see below), or superseded by the next `META|run-id`. One
child span per phase/step bracket (`invoke_agent {phase}.{step}`), from its
`|waiting|` line to its terminal; a `|fail|` terminal sets span status ERROR —
**except a by-design gate hold** (GATE_HOLD_EMITTED_AS_ERROR, issue #358, see
below), which is a `|fail|` terminal too but carries a distinct severity.
Every span — root and child alike — carries session identity set to the
`run_id` (`langfuse.session.id`), never the ticket id, plus filterable
metadata (`langfuse.trace.metadata.*`: ticket id, run id, generation, phase,
step, model, pipeline/skill versions, and the worker's own runtime session id
when the supervisor recorded one) and trace tags (ticket, trigger, complexity,
autonomy, and — on the root at close — outcome). Backend-specific attributes
are additive, never a replacement for the vendor-neutral GenAI conventions —
`gen_ai.system`, `gen_ai.operation.name`, `gen_ai.agent.name`,
`gen_ai.request.model` from `META|model`, `gen_ai.usage.*` from `META|tokens` —
plus `ticket.id` and `pipeline.*`. Per-phase cost attaches from a matching
`runs.jsonl` `cost` event at flush time — present when the evidence exists,
omitted (never zero, never re-exported) otherwise; the per-run score
(`run-score-export.sh` below) is the authoritative cost, this is informational.
Tool calls from the activity log attach to the span that contains them as a
count attribute and bounded span events, not as spans of their own: one span
per tool call would swamp a trace whose useful unit is the phase.

**Why spans wait before emission.** `META|tokens|info|` is written by the
SubagentStop hook a moment *after* the router writes the phase terminal, so a
span emitted the instant its bracket closes always loses its token counts.
Completed spans sit in a buffer for `FLEET_OTEL_SPAN_GRACE_SECS` (30) so late
enrichment attaches. A ticket reaching its outcome flushes its spans
immediately — nothing more can arrive for a finished ticket.

**Every terminal exit path closes the root span (LANGFUSE_ROOT_SPAN_UNCLOSED,
issue #360).** `OtlpEmitter.close_ticket` fires from `Exporter.poll_once`
whenever `TicketTranslator.outcome` becomes non-`None` — previously that
happened only on a `META|outcome` line, which `ticket-auto-pipeline/lib/
pipeline-finalize.sh` writes on every router exit path (completion, gate-stop,
`held: human`, `held: gate` — issue #357). Dead-lettering is the one terminal
state that never goes through that finalizer: `fleet-reconcile.sh` writes
`META|dead-letter|warn|reason=...` from fleet-controller's own reconciliation
pass, *after* the worker process (and the router loop that owns
`pipeline-finalize.sh`) has already exited on a restart-cap exhaustion — so no
`META|outcome` line ever follows, and the root span leaked indefinitely (WIL-70
observed at 97h). `TicketTranslator._feed_meta` now also treats a
`dead-letter` step as terminal — `self.outcome = f'dead-letter: {msg}'`, gated
on `self.outcome is None or str(self.outcome).startswith('held: ')` so a later
*real* outcome is never clobbered, the same "first resolution wins" rule
`META|outcome` itself already followed — but `held:` is deliberately excluded
from that "already resolved" bucket. `TailReader.offset` is in-memory only and
resets to 0 on every exporter cold start, so a ticket's entire pipeline-log
history can replay inside one `poll_once()` batch, and a realistic history is
`held (gate) → resumed under a new run-id → genuinely dead-lettered` — a
gate-hold reconciliation resumes a ticket, which can later exhaust its restart
cap. `held: gate`/`held: human` arrive via this same `self.outcome` field, not
a distinct terminal type, so a bare "already set" guard would lock the stale
held value in and silently drop the real, later dead-letter — `close_ticket`
would then fire with both a stale outcome string and a stale (pre-resume)
timestamp against the resumed run's current root, an end_time predating its
own start_time. `held:` is a pause, not a genuine resolution, so a later
dead-letter overrides it; `completed:`/`stopped:` outcomes still are not. As a
backstop for a future exit path this file has not learned about yet, every
poll cycle also calls `OtlpEmitter.sweep_abandoned`, which force-closes any
root span still open past `FLEET_OTEL_SPAN_MAX_AGE_SECS` (default 24h) with
`pipeline.outcome=abandoned` and ERROR status — a name a cycle-time query can
filter out by rather than discovering only after an implausible duration.

**By-design gate holds are WARNING, not ERROR (GATE_HOLD_EMITTED_AS_ERROR,
issue #358).** `ticket-auto-pipeline/lib/gate-check.sh` writes a by-design
hold — the entry gate pausing for a human on a complex ticket, manual mode,
or an unmet prerequisite — using the *same* terminal `fail` pipeline-log
status a genuine gate-stop failure uses; the `held: ` message prefix (already
relied on by `pipeline-finalize.sh`'s `held: gate`/`held: human` outcome
summaries above) is the only distinguishing signal, by design — see
"Pipeline log format" in the root CLAUDE.md for why the status vocabulary
itself stays untouched. Before this fix every held span and every held root
outcome reached Langfuse at `ERROR`, indistinguishable from a real fault (24x
`"held: complex ticket"` observed at ERROR in one epic window). `otel.py`'s
`_is_held(msg)` recognizes the prefix at both layers — `OtlpEmitter.emit` for
a held phase span, `OtlpEmitter.close_ticket` for a held root outcome — and
sets the explicit, Langfuse-specific `langfuse.observation.level` attribute
to `WARNING` instead of `ERROR` (the same additive-attribute pattern this
module already uses for `langfuse.observation.type`/`langfuse.trace.tags`
elsewhere: backend-specific attributes never replace the vendor-neutral GenAI
ones). The underlying OTel `StatusCode` is deliberately left **UNSET** for a
held span/root, neither `ERROR` (the miscount this issue exists to fix) nor
`OK` (a pass a paused gate did not have) — safe because nothing downstream in
this repo reads OTel span status (D5, "downstream, never authoritative"); a
genuine gate-stop failure, dead-letter, or abandoned outcome is unaffected
and still sets both `langfuse.observation.level=ERROR` and OTel `StatusCode
ERROR`. A hold stays fully visible in the trace either way — this changes
only severity, never whether the hold is recorded (`pipeline.outcome`, the
span message, and every existing attribute are untouched).

**Supervision (task 8.5).** The exporter is a fleetd child under the fixed
identifier `otel-exporter`: spawned through the same `spawn_worker` fork/exec,
a run-registry entry while active, reaped by the same `ChildReaper`, stopped
through the same kill escalation, respawned on crash with a bounded backoff
(5s → 30s → 2m → 10m). Its exit is branched away from the ticket reap path
before anything else runs: sending it down that path would write a
`META|worker-exit` line into an `otel-exporter-pipeline.log`, which
`fleet_detect_all` would then glob and report as a stuck pipeline — the monitor
manufacturing findings about itself.

**The one dependency (D11).** `opentelemetry-sdk` is the repository's first
third-party Python dependency, and it is quarantined to this module.
`supervisor.py` and `store.py` stay pure-stdlib; the SDK import is lazy and
inside the exporter *process*. Without the packages the exporter starts, says
so once on stderr, and emits nothing — fleetd is unaffected. CI runs the whole
suite without them for exactly that reason, then installs them in a later step
so the real SDK path is covered too.

## Worker telemetry env (worker-telemetry-env, langfuse-evidence-layer)

`Supervisor.spawn_worker` stamps `OTEL_RESOURCE_ATTRIBUTES` into every spawned
worker's environment, unconditionally — a separate concern from
`FLEET_OTEL_ENABLE` above, since this feeds the agent runtime's *own* OTel
stream rather than fleetd's log-derived exporter. A runtime with its own
telemetry disabled never reads these vars; one with it enabled joins the run's
session with no trace propagation required (WE2, probed and confirmed: the
runtime copies resource attributes onto every span it emits, and
`langfuse.session.id`/`langfuse.trace.metadata.*` land as first-class,
filterable fields).

`_worker_otel_resource_attributes(run_id, tid, phase, environment)`
(`fleetd/supervisor.py`) builds the value — the run id under the session key,
ticket under the filterable-metadata namespace, and phase too for a
phase-level spawn (omitted, never emitted empty, for a ticket-level one).
Every value is percent-encoded (`_otel_pct_encode`); a value that cannot be
encoded is dropped rather than emitted raw, and a builder failure never
touches the spawn's command line or exit handling. `OTEL_BSP_SCHEDULE_DELAY`
is shortened alongside it (`FLEET_OTEL_WORKER_EXPORT_MS`) so a worker killed
mid-phase has less unexported telemetry buffered at the moment it dies.

`fleetd/supervisor.py` also writes `META|trace-context` at phase-spawn time
(`_write_trace_context`) — run id, the worker's own runtime session id,
generation, phase, a `propagate` flag, and — only when
`FLEET_TRACE_PROPAGATE_ENABLE` is true and the run id was known at spawn time
— the derived `trace_id`/`span_id` (trace-context-propagation, see below) —
respecting the pipeline log's own "nothing after outcome" rule. This is the
one place the exporter can read a phase span's worker session id from,
without reaching outside the pipeline log for it (SI5).

## Trace-context propagation (trace-context-propagation, langfuse-evidence-layer Phase 3)

Two separable concerns share this name, and only one of them is gated by
`FLEET_TRACE_PROPAGATE_ENABLE` (`false` by default):

- **The exporter's own id derivation is unconditional** (fixed for issue
  #361, LANGFUSE_TRACE_REPLAY_INFLATION — a resumed or re-tailed export was
  fanning one pipeline run out into many Langfuse root traces, ~9x
  inflation). `fleetd/otel.py`'s `derive_trace_id_hex(run_id)` and
  `derive_span_id_hex(run_id, phase, step, occurrence)` (bundled as
  `derive_trace_context`) — pure functions, used by both the spawning path
  and this exporter for the *trace* id, so both sides compute the identical
  trace id with no shared state and no ordering requirement (TP1). A trace
  id is `sha256("trace:{run_id}")[:32]`; a phase's span id is
  `sha256("span:{run_id}:{phase}:{step}:{occurrence}")[:16]` — both
  lowercase hex, the W3C traceparent shape. `generation` was the fourth key
  input until #361's follow-up review found two live collisions:
  `generation` (as the pipeline log actually records it) is stamped once at
  a run's first spawn and frozen for every later preamble call, so retries
  within one run shared a span id; and `phase` alone conflated every step of
  a multi-step phase (PR-REVIEW's four steps share one `PHASE` field).
  `step` fixed the second outright. The first fix for the retry collision
  keyed on the bracket's own `|waiting|` timestamp instead, reasoning that
  two brackets of the same `(run_id, phase, step)` are never open at once —
  a second review round found that reasoning false: `phase_bracket_open`
  (`ticket-auto-pipeline/lib/spawn-helper.sh`) stamps at **second**
  resolution (`date -u +%Y-%m-%dT%H:%M:%SZ`, no sub-second component), so a
  fast, deterministic failure immediately followed by its retry's
  `|waiting|` line can land in the same UTC second and collide again. Fixed
  by `occurrence` instead — the 0-indexed count of `(phase, step)` brackets
  completed so far in this run, counted by `TicketTranslator.feed` as it
  reads the log in order and stamped onto each `DerivedSpan` at build time —
  which has no timing dependency at all, so it cannot collide regardless of
  how close together two brackets land, and stays deterministic on replay
  since a re-tailed log is always read in the same order. Nothing new is
  plumbed through the preamble/spawn chain either way — a `DerivedSpan`
  already carries `step`, and now `occurrence` too. `OtlpEmitter` installs a
  queued `IdGenerator` on its `TracerProvider` (`build_queued_id_generator`,
  task 7.6) and always queues the derived trace id before creating a
  ticket's root span, and the derived span id before creating a phase span,
  whenever `run_id` is known — regardless of `FLEET_TRACE_PROPAGATE_ENABLE`.
  This is what makes a resume, or a fleetd/exporter restart that re-tails a
  pipeline log from byte zero with an empty in-memory `_roots` cache,
  idempotent: the same run always derives the same (trace_id, span_id)
  pairs, so a replayed export updates the existing trace rather than opening
  a new root. **Known limitation**, matching design.md's Risks: if the root
  has to open under a provisional key (run id unknown at the moment the
  first phase bracket closes), its trace id was already randomly assigned
  before the run id became known and cannot be changed after creation — the
  derived trace id is adopted only when `run_id` is known at the moment the
  root is first created.
- **Propagating that context into the worker's own environment stays gated.**
  Only when `FLEET_TRACE_PROPAGATE_ENABLE` is true does
  `Supervisor.spawn_phase_worker` derive the pair before spawning, export
  `TRACEPARENT=00-{trace_id}-{span_id}-01` into the worker's environment, and
  record both in `META|trace-context` (TP2) — so the worker's *own* runtime
  telemetry, if it has any, nests under the exporter's derived context rather
  than opening an unrelated trace of its own. Its trace id matches the
  exporter's exactly (both depend only on `run_id`); its span id does not —
  this call runs *before* the worker it is spawning has written that phase's
  `|waiting|` line, so it has no sequential-read occurrence count to key on
  yet, and uses `attempt - 1` (the dispatch table's own 1-based retry
  counter, in scope for free at this call site; `0` when `attempt` is
  unknown) as an approximation rather than a constant. It will not generally
  equal the exporter's own occurrence count, which counts every prior span
  of that `(phase, step)`, not just retry attempts — so the span id this
  derives remains a distinct, deliberately approximate value from the one
  the exporter later derives for the same bracket. **Not yet settled**:
  whether a derived phase span — which reaches the backend *after* the
  children that attach beneath it, since the exporter is a tailing reader —
  actually reconciles into one trace at the real backend, span-id mismatch
  aside. That is phase 4 (design.md Gate verdicts), a live end-to-end ticket
  run this change has
  not
  performed. The flag stays off until it has; the exporter's own idempotency
  above does not depend on it.

## Run score export (run-score-export, langfuse-evidence-layer)

`lib/run-score-export.sh`'s `run_score_export_sweep` turns finished runs in
`runs.jsonl` into Langfuse scores — see its row in "Shared libraries" above for
the full field mapping. Off by default (`FLEET_SCORE_EXPORT_ENABLE=false`) and
requires `LANGFUSE_HOST`/`LANGFUSE_PUBLIC_KEY`/`LANGFUSE_SECRET_KEY`; invoked
from `Supervisor._score_export_sweep`, on the same cadence as
`_merge_poll_sweep`. Failure classification is scoped to the specific run
being scored — `_score_export_run_window` isolates the lines between that
run's own `META|run-id` line and the next one (or EOF) before handing them to
`exit-path.sh`, because a ticket's pipeline log is one continuous file across
every run it ever had and `derive_failure_class` reads a whole file.

## Severity scale

| Code | Name | Action |
|------|------|--------|
| 0 | OBSERVE | Log only, no action |
| 1 | WARN | Alert, no destructive action |
| 2 | KILL | Touch stop files, finalize pipeline log |
| 3 | KILL+RESTART | Kill + spawn new pipeline (unless `FLEET_AUTO_RESTART=false`) |
| 4 | KILL degraded to WARN | KILL severity downgraded (e.g., non-retryable gate-stop) |

## Key design decisions

- **Bash-only, zero LLM**: Fleet controller never spawns Claude agents. Detection, dispatch, intervention, and feedback are all deterministic bash scripts. The skill file is the human interface for manual intervention.
- **Detection engines are sourceable library**: `fleet-detect.sh` exports functions as a sourceable bash library — no `-euo pipefail`. Callers source it and call individual detectors or the aggregator `fleet_detect_all`.
- **Dispatch uses spawn queue file**: `fleet-dispatch.sh` writes to `{state_dir}/fleet-{instance}-spawn-queue.jsonl` (resolved via `_fleet_queue_file` — `FLEET_STATE_DIR` env or the workspace logs dir, never `/tmp`). Only fleetd (`FLEETD_SPAWN_ENABLED=1`) consumes the queue; the bash monitor only reports pending entries. Separation of concerns — dispatch identifies work, the consumer executes it.
- **Feedback writes to REPOS_ROOT, not Linear**: `fleet-feedback.sh` collects and structures data; agents act on it. The determinism boundary — fleet controller scripts are bash, Linear comment posting is an agent responsibility.
- **Intervention respects flow.sh mutex**: Kill/restart operations check for flow.sh locks (`.ticket-flow-{ID}.lock` at the path `ticket-auto-pipeline/lib/flow-lock.sh` resolves — `TICKET_FLOW_LOCK_DIR`, else `$REPOS_ROOT/.ticket-auto/locks`, the same file every flow.sh copy locks), plus the legacy `~/.claude/skills/ticket-flow/locks` file until one release after 0.48.1 (either held defers; an unresolvable new path warns on stderr) before acting. `FLEET_DRY_RUN=true` makes all interventions no-op. Kill escalation is verified: stop-files → grace → SIGTERM → grace → SIGKILL → re-verify, with PID-reuse guard. Fence markers prevent superseded zombie mutations at flow.sh.
- **Owned worker lifecycle**: Run registry (`{tid}-run.json`) records PID + generation at spawn. Generation fencing (`{tid}-fence`) blocks superseded workers at flow.sh (fleet-registry.sh). Per-ticket JSON files avoid shared-file write races. Durable state under workspace, not /tmp.
- **fleetd is externally supervised, not self-supervised**: A shipped systemd unit (`Restart=always`) or a documented cron watchdog restarts fleetd itself — see `docs/process-supervision.md`. The existing single-instance `flock` guard prevents a supervisor restart from racing a still-shutting-down instance into a second concurrent supervisor.
- **Epic branch creation is worktree-safe**: `ensure_epic_branch` creates the branch as a plain ref (`git branch`), never checking it out — the shared clone's checked-out HEAD and working tree are never mutated by branch creation.
- **Dead-letter entries are surfaced**: Every dead-letter write emits a structured `fleet-dead-letter|tid=<TID>|reason=<REASON>` line (and, from reconciliation, a `META|dead-letter|warn|reason=…` marker on the ticket's pipeline log) so a status-reporting script can surface it — nothing sits silently on disk. `fleet_detect_all` is that consumer (PO-5): a genuinely terminal pipeline that did not complete — `stopped:` outcome (gate-stop, `VERIFY_EXHAUSTED`, `PR_FEEDBACK_EXHAUSTED`, non-zero exit) or `META|dead-letter` — still runs no detector and stays out of `pipelines` and every summary count, but `_pipeline_attention_entry` adds it to an additive top-level `attention` array (`tid`, `kind` `stopped`\|`dead-letter`, `reason`, `since`, `age_secs`, `hint`), which `fleet-dashboard.sh` renders as a "Needs Attention" section in both the terminal dashboard and the markdown report. Completed and held pipelines are never listed there. (Note: `/ticket-overseer` still does NOT scan for dead-letters.)
- **Plugin manifest mimics ticket-auto-pipeline structure**: Same `.claude-plugin/plugin.json` conventions. No custom agent types — fleet controller doesn't spawn Claude agents.
- **Dependency bridge**: Fleet controller sources `linear-api.sh` and `heartbeat.sh` from `~/.claude/skills/lib/` (synced by ticket-auto-pipeline's SessionStart hook). Does not maintain its own copies — uses the canonical sources.
- **SessionStart lib sync is version-guarded**: `hooks/lib-sync.sh` copies `lib/*.sh` into `~/.claude/skills/lib/`, except when `CLAUDE_PLUGIN_ROOT` is a marketplace cache copy that `installed_plugins.json` does not record (a session started from an older cached version): then it copies nothing and prints a `systemMessage` (follow-up to [#915](https://github.com/willard-pro/claude-plugins/issues/915); same rule as ticket-auto-pipeline's `hooks/lib-sync.sh`). `FLEET_LIB_SYNC_FORCE=1` syncs anyway. Guarded by `lib/tests/test-plugin-structure.sh`.
- **Sync contract and freshness check** (installed-root-resolution, 0.74.0): after its copy `hooks/lib-sync.sh` writes the stamp `~/.claude/skills/lib/.sync-fleet-controller.json` (version, root, files) and removes the files its own previous stamp listed and this version no longer ships, unless another plugin's stamp lists them (`hooks/sync-contract.sh`, the same file in all four plugins; rules and the two safety limits are in ticket-auto-pipeline's `CLAUDE.md`, `lib-sync.sh` hook row). `lib/lib-sync-check.sh` is a byte-identical copy of the pipeline's (never edit this copy; `scripts/tests/test-shared-copies.sh`). `fleet-env-check.sh`, `fleet-monitor.sh` and `fleet-dispatch.sh` call `lib_sync_entry` first when executed and run themselves again once after a sync (`LIB_SYNC_REEXEC`); `fleet-dashboard.sh`, a sourced library, syncs and never execs. fleetd calls `Supervisor.lib_sync_cycle()` before each detection cycle of `run_observe`: `fleetd/lib_sync.py` `check(root, timeout=10)` runs `bash <own root>/lib/lib-sync-check.sh entry <own root>/fleetd/__main__.py` in its own session, kills the process group on timeout, never raises, and returns `inert` (fleetd runs from a checkout: no process is started), `off`, `missing`, `ok`, `timeout` or `error`. A failure is logged once per distinct problem, a sync once per plugin. `TICKET_LIB_SYNC_CHECK=off` disables all of it. `fleet-env-check.sh` prints one `LIB_SYNC` row per installed plugin (`ok`, or `warn` when stale; never an issue, so the boot gate never refuses on it). Limit until the next change (`plugin_root` resolver and start script): fleetd itself keeps the code it loaded at start, so restart it after an update. **Upgrade note:** after upgrading to these versions (ticket-auto-pipeline 0.188.0, fleet-controller 0.74.0, ticket-planner 0.92.0, grill-me 0.8.0) start one new session and restart fleetd. Leftovers from before these versions are not removed automatically. Guarded by `fleetd/tests/test_lib_sync_cycle.py`, `lib/tests/test-fleet-env-check.sh` and `scripts/tests/test-plugin-update-e2e.sh`.
- **One resolver, start script, minimum versions** (installed-root-resolution PR B, 0.75.0): `lib/plugin-root.sh` (a copy of the pipeline's file) and `fleetd/plugin_root.py` are the only lookups of a plugin's installed folder; neither returns a cache folder the install record does not list. `bin/fleetd-start.sh` resolves the installed fleet-controller on every start and runs `python3 <folder>/fleetd/__main__.py`; `systemd/fleetd.service` starts a stable copy of it and names no version folder. Under a service manager `FLEETD_VERSION_CHECK`'s `exit` drains first (no new worker from the queue, exit 75 when no worker runs), because the unit's default `KillMode=control-group` stops workers with fleetd; with phase dispatch the drain lasts until the running tickets finish or hold. The pidfile is `PID` on line 1 and the version on line 2. `requires.tsv` names the minimum ticket-auto-pipeline version; `fleet-env-check.sh` shows it as a `PLUGIN_REQUIRES` row (`ok` or `warn`), and fleetd's boot gate does not refuse on it. Details: `docs/process-supervision.md`.
- **Detector output format preserved**: Existing 8 detectors produce byte-identical output after migration. New detectors follow same severity convention and pipe-delimited output format.
- **Board pusher, real projection** (tracker-event-board-pusher Phase B2; real mappings landed in tracker-flow-projection-cutover): `fleetd/pusher.py` drains each ticket's event outbox (`ticket-auto-pipeline/lib/events.sh`'s `{tid}-outbox.jsonl`) against every board named in `FLEET_BOARD_DRIVERS`, dispatching unconsumed entries in `seq` order via subprocess calls to `lib/board-cursor.sh` and a driver's `apply` CLI — the same contract `skills/ticket-flow/outbox-drain.sh` (the router's own exit-time drain) uses, so board state after a drain never depends on which of the two drained it. The one shipped production driver (`lib/board-drivers/linear.sh`) now writes real desired state — a column plus at most four human-signal labels — sourced from `workflow.json`'s `board_drivers.linear.events` table, preserving every label it does not own. A permanently-unprojectable event is recorded (`META|board-projection|fail`) and skipped; a repeatedly-failing one is dead-lettered after `FLEET_BOARD_MAX_ATTEMPTS` (default 5) consecutive attempts — `board-cursor.sh`'s `attempts` field tracks the streak, `board_cursor_advance` resets it on success — writing `META|board-dead-letter`, raising a `BOARD_PROJECTION_STALLED` Slack notification, and advancing past the entry so later events for that ticket keep projecting. Cursor state is a flock-guarded flat file beside the outbox (`.{tid}-cursor-{board_id}.json`), never a `fleet-state.db` row — fleetd's store is fleetd-process-only, and the standalone drain must produce identical results with fleetd not running at all. Since board-cursor-first-drain a board with no cursor starts at the outbox's origin sidecar, else its tail, so neither drain replays pre-projection history and the old mandatory fast-forward is optional. `pusher._cursor_get` returns `None` (never 0) when the cursor read fails, and `drain_ticket` skips that (ticket, board) for the pass. `FLEET_BOARD_PUSHER_ENABLE` defaults `true` since 0.51.0 (the live check passed); only an explicit `false` disables it. `detect_outbox_staleness` (#19) reads the dead-letter marker to distinguish a lost mutation from a merely-delayed one.

## Determinism boundary

All fleet controller operations are deterministic bash — no Claude agent involvement, no LLM reasoning. The determinism boundary is:
- **Fleet controller side (bash)**: Detection, dispatch planning, feedback aggregation, verified kill escalation (stop-files → SIGTERM → SIGKILL → fence), pipeline log finalization, run registry and fence marker writes
- **Agent side (Claude)**: Actual ticket-auto pipeline execution, Linear comment posting (feedback acting), ticket appraisal/implementation/verification

Fleet controller reads from pipeline logs and heartbeat logs; it never writes to them except for intervention markers, fence markers, and run registry entries (`META|fleet-intervention`, `META|outcome`) and stop-file touches. Dispatch writes to a separate spawn queue; feedback writes to a separate feedback directory.

## State file catalogue and resolver (`fleetd/state_files.tsv`, `fleetd/control_state.py`)

Since 0.83.0. **Layout only, and nothing moves.** This is not a protection: fleetd and its workers are one Linux user, so a worker can write every directory named here.

- **Catalogue.** `fleetd/state_files.tsv` has one row per file name pattern that fleetd, a fleet script or a pipeline script keeps: kind, pattern, zone (`control`, `control-readable`, `exchange`, `worker`, `outside`), where it is today (`state`, `log`, `scratch`, `repos`, `workspace`, `home`), who writes it, and the read rule a later hardened reader will apply to worker-written content. A new state file needs a row.
- **Completeness test** (`fleetd/tests/test_state_files_complete.py`). A static scan of the code of fleet-controller and ticket-auto-pipeline for file names built from the state directory (bash: `${FLEET_STATE_DIR}/…`, `$(_fleet_state_dir …)/…`, `$(_worker_state_dir)/…`, the control and exchange helpers, a variable named `*state_dir*`; Python: a `/` join, `os.path.join` or f-string on an expression that names `state_dir`). Each name must match a catalogue pattern or have a row in `fleetd/tests/fixtures/state-files/uses.tsv`. Not seen: a state directory held under another variable name, and a name built at run time.
- **Names test** (`fleetd/tests/test_state_files_static.py`). Counts, per fleetd module, the string literals that hold a state file's name, and the `open()` calls in a write mode on a log-directory or exchange-directory path. `fixtures/state-files/literal-baseline.tsv` holds the counts: a higher count fails, a lower one passes with a note and the baseline is lowered in the same change. The failure prints every hit line of the module. A new state file of a kind the resolver does not build is allowed: raise the count with a comment line above it that gives the reason.
- **Resolver.** `control_state.control_root(state_dir)`, `exchange_root`, `exchange_dir(state_dir, tid)`, `log_dir(state_dir)` and `path(kind, state_dir, **parts)` for the kinds `hook-record`, `stop-file`, `bg-ledger`, `hook-accepted`, `board-cursor`, `notify-state` and `pidfile`. `control_state.LIVE` is `False`: `FLEET_CONTROL_STATE_DIR` and `FLEET_WORKER_EXCHANGE_DIR` are not read, every function returns today's directory as given, and every path is the one built before. The bash twins in `lib/fleet-config.sh` are gated the same way (`_fleet_control_state_live` returns 1). The branch for a set control directory is written and tested in both languages (`fleetd/tests/fixtures/state-files/root-cases.tsv`, read by `fleetd/tests/test_control_state.py` and `lib/tests/test-fleet-control-dir.sh`); it is switched on with the start-up checks that refuse a half-set configuration, not before.
- **Callers today.** `supervisor._write_stop_files`, `_read_hook_capture`, `_default_pidfile`; the pusher's cursor peek and cursor lock; `_fleet_stop_file`; the notifier's sidecars through `_fleet_notify_state_dir` in `lib/fleet-notify.sh` (the caller's state directory as given). The pipeline-side scripts that build the same names (`spawn-helper.sh`, `stop-capture.sh`, `board-cursor.sh`) are not changed.
- **Store and activity log.** `Store.ingest_workspace` sweeps the resolved log directory, and `_foreign_run_for_tid` reads `{tid}-activity.log` there. Where the log directory is the state directory, which is the normal deployment, both are unchanged. The database itself stays in the state directory. `_store_bootstrap` rebuilds the projections once (`rebuild_projections`, one stderr line) when the directories differ and a recorded source file (`FleetStore.ingest_sources`) is outside the log directory; with one directory the store is not asked. Still two files where the directories differ: the pipeline's `runs.jsonl` is in the log directory and fleetd's is in the state directory.

## Hardened access to worker-zone files (`fleetd/worker_file.py`)

Since 0.84.0, with no setting. **Not a protection yet**: fleetd and its workers are one Linux user, so a worker can still replace a parent directory, write the same lines fleetd writes, or change a file between two reads. What it removes: a planted link, hard link or FIFO that makes fleetd write into, read from or block on a file outside the directory it meant.

- **Writer.** `append_line`, `write_atomic`, `create_new`, `open_lock` (and a `*_path` form of each). The file name is opened relative to a directory descriptor with `O_NOFOLLOW`; the target must be a regular file with one link. A refused write is skipped: the caller gets a `Result`, one stderr line `fleetd: write refused (<reason>): <path>` is printed once per distinct case, nothing is raised. A missing directory stays silent, as before. An ordinary file gets the same bytes, mode and create-when-absent behaviour as a plain `open(path, 'a')`. The parent directory is opened as named, so a log directory that is itself a link still works.
- **Write sites.** Every fleetd line in the pipeline log (`supervisor._append_pipeline_log_line`, `_write_trace_context`, `gate_hold._append`, `orchestration._append`, `pusher._pipeline_log_append`, the observer's finding line), fleetd's heartbeat line (`phase_dispatch.phase_liveness_heartbeat`), the `runs.jsonl` append and its lock, and the anchor write (`log_dir.write_anchor`). `fleetd/tests/test_state_files_static.py` fails on a bare `open(log_file, 'a')` in a fleetd module.
- **Reader.** `read_one_shot`, `read_json`, `read_tail`, `read_tail_text`: `O_NOFOLLOW | O_NONBLOCK`, a regular file only (a FIFO cannot block the cycle), a size limit for a one-shot file (`ONE_SHOT_LIMIT`, 1 MiB), the last `TAIL_WINDOW` bytes (8 MiB) of an append log, JSON parsed as data with the top-level type checked. Returns a `Result` with a reason code; never raises.
- **Read sites.** The ticket manifest (`gate_hold._read_ticket_manifest`: the gate-pass confirmation and the supersede check), the Stop hook's record (`supervisor._read_hook_capture`), the worker output capture (`phase_dispatch.worker_return_text`, `worker_cost_usd`), and the last-line check of `_write_trace_context`. A capture within the window is read whole. A larger one loses its head: the final `result` frame and the phase-result block are at the end and are still found; a single JSON envelope larger than the window is returned as raw tail text.
- **Not through it yet (Phase 4).** fleetd's other reads of the pipeline log, the heartbeat and activity logs and the outbox; the anchor read; every read and write a bash script makes; the manifest and feedback writes, which scripts make.
- **Tests.** `fleetd/tests/test_worker_file.py` (the module) and `test_worker_file_sites.py` (each write site with a planted link, a second hard link and a FIFO; each read site with a link, a FIFO, malformed content and an oversized capture).

## Worker environment (`fleetd/worker_env.py`)

Trusted control plane, Phase 2. One builder decides the environment of every process fleetd starts through the spawn backend (`fleetd/spawn_backend.py`). `supervisor._build_worker_env` collects the values fleetd sets (generation, state dir, log dir, run id, telemetry, the non-interactive set) and calls `worker_env.build(kind, mode, environ, fleet_values, extra_env)`.

**This is structure, not a security boundary.** fleetd and its workers are one Linux user until the later phase that separates them. `allowlist` removes names from one process's own environment. A worker that means harm can still read `/proc/<fleetd pid>/environ`, read the credential files under `HOME` (model login, `gh`, ssh, netrc), read and write the state directory, the run registry and the report file, edit the service environment file or `FLEET_WORKER_ENV_ALLOW` for the next start, and signal fleetd. A value can also reach a worker in a file or on the command line under another name.

- **Order, both modes.** Start set; minus `FLEET_PLAYWRIGHT_MCP_CONFIG`, `FLEET_WORKER_SETTING_SOURCES` and `LOG_FILE` (never inherited); plus fleetd's values; plus the phase's `extra_env`; in `allowlist` mode minus the never-list; minus the identity pair, which only the backend sets.
- **`inherit` (default).** The start set is all of fleetd's environment: today's behaviour. The recorded environments in `fleetd/tests/fixtures/worker-env/` still match.
- **`allowlist`.** The start set is the names on these lists that fleetd's environment holds. Exact names; no prefix pass, and no rule that guesses a secret from a name.
  - base and network names (`PATH`, `HOME`, locale, proxy and certificate names);
  - every setting in `features.json`;
  - `fleetd/worker_env_settings.txt`: every name a worker-side script reads with a default or a test (`${NAME:-…}`, `os.environ.get('NAME')`), found by a scan of the pipeline's and fleet's `lib`, `skills`, `hooks` and `agents`. A test fails when a script reads a name that is not in the file; `python3 fleet-controller/fleetd/worker_env.py regen` rewrites it. A credential-shaped name (`…TOKEN`, `…SECRET`, `…_KEY`, `…PASSWORD`, `…HEADERS`) is never written to it: it goes in a group, by hand, or stays off;
  - the groups `model`, `github`, `tracker`, `telemetry`, `verify`, `toolchain`. `github` and `tracker` are read from `orchestration._ENV_SECRETS`. Each group is recorded debt and names in the module the phase that removes it. The `model` group holds the cloud-provider switches, region and profile names only: a Bedrock or Vertex credential name (an access key, a session token, a credentials-file path) is on no list and goes on the operator list;
  - the operator's `FLEET_WORKER_ENV_ALLOW`.
- **Never-list (`allowlist` only).** Wins over every source: a list, a group, the operator list, fleetd's own values and `extra_env`. Control secrets by pattern: any name that holds `SLACK`, `*DASHBOARD*TOKEN*`, `*DASHBOARD*SECRET*`, `FLEETD_*TOKEN*`, `FLEET_OTEL_HEADERS`. Loader names: `LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT PYTHONPATH PYTHONSTARTUP PYTHONHOME BASH_ENV ENV NODE_PATH PERL5LIB RUBYLIB PROMPT_COMMAND`. `NODE_OPTIONS` is on no list: it can load code, so it is dropped by default, and it is not on the never-list, so the operator list can add it for a build that needs it.
- **Still passed to a worker in `allowlist` mode.** The GitHub, tracker and model credentials, the UAT test password, and the telemetry header value under `OTEL_EXPORTER_OTLP_HEADERS` (set from `FLEET_OTEL_HEADERS`, as before).
- **Sidecars.** The exporter and the observer get the `inherit` start set in both modes. Narrowing them belongs to a later phase.
- **Report.** `<state dir>/worker-env-report.json`, mode 0600, written at start and when it changes, in both modes: the mode, and for each name of fleetd's environment that `allowlist` drops, the name and the rule (`unlisted`, `never:control-secret`, `never:loader`, `operator-refused`). It also names an operator-list name that is removed all the same (`operator-refused`, `never-inherited`) and, under `dropped_set_values`, a name fleetd or a phase set that the never-list removed. Names and rules only. No value is written or logged anywhere, including an unknown mode value and a malformed operator entry. No step of the report can cost a spawn: the environment is built first, and a failure in the log lines or the report is one log line.
- **Env check.** `WORKER_ENV_MODE` (ok, or a warning for an unknown value, a refused operator name or a malformed entry). In `allowlist` mode `WORKER_ENV_PREFLIGHT` runs `git --version`, `gh auth status` and `<claude binary> --version` with exactly the environment a worker would get and names the command that failed. `worker_env.py preflight` starts them and passes the environment as the child's environment, so no value is on a command line; a command that is not found is reported as not found, not as failed. Both rows are warnings at most, so neither stops fleetd from starting.
- **Rollout.** Stay on `inherit`; read the report beside a real run; put the project's names in `FLEET_WORKER_ENV_ALLOW`; run `fleet-env-check`; set `allowlist` for one ticket that has a verify phase; then keep it. Each change needs a fleetd restart.
- **Maintainers.** `worker_env_settings.txt` ships with fleet-controller, so regenerating it needs a fleet-controller version bump. Version skew is a known limit: a newer ticket-auto-pipeline whose script reads a name an older fleet-controller does not list loses that name in `allowlist` mode; the report shows it as `unlisted`, and the operator list restores it until fleet is updated.
- **Known limits.** A name a script reads bare (`$NAME`, no default) is not found by the scan; the report shows it as `unlisted`. `LD_LIBRARY_PATH` cannot be passed in `allowlist` mode at all. A worker has no notifier token in `allowlist` mode, so a worker-side script cannot post a notice itself; whether fleetd's own pass then sends each such notice has not been checked on a live run.
- **Tests.** `fleetd/tests/test_worker_env.py` (lists, order, never-list, report, the scan) and `test_worker_env_children.py` (real children: what a worker and a sidecar saw, no marker value in any file fleetd wrote, no never-list name in the spawn-meta file, the run record or the command line).

## Configuration

All settings use `${VAR:-default}` pattern for env-var overrides:

| Variable | Default | Description |
|----------|---------|-------------|
| `FLEET_STATE_DIR` | (workspace) | Directory for spawn queue, stop files, run registry, fence markers — survives reboot |
| `FLEET_PIPELINE_LOG_DIR` | (anchor) | The per-ticket log dir. bash and `fleetd/log_dir.py` honour it only when absolute; otherwise they read the anchor `$REPOS_ROOT/.ticket-auto/log-dir` (state-root-anchor). fleetd resolves it once per use (`supervisor._resolved_log_dir`: resolver, else this value or the state dir), always absolute, and exports it to every worker and script subprocess, because a relative value would lose to the anchor in bash while fleetd kept reading the relative dir. The fleet bash readers default through `fleet_log_dir_or`. |
| `FLEET_ENV_CHECK_LOG_DIR` | (set by fleetd) | fleetd's own log dir, passed to `fleet-env-check.sh` for its boot gate's `log-dir-anchor-mismatch` check. Run by hand, use `fleet-env-check.sh --log-dir <fleetd's log dir>` instead. |
| `STATE_ROOT_STRICT` | false | When `true`, a process that cannot resolve the per-ticket log dir (no absolute `FLEET_PIPELINE_LOG_DIR`, no anchor) exits 13 instead of warning `log dir not anchored; using ./logs (legacy)`. Stays `false` for this release; run `state-root-doctor.sh` on each host before turning it on. |
| `FLEET_STARTUP_ENV_CHECK` | true | Gates fleetd process startup on `lib/fleet-env-check.sh` — a nonzero exit refuses to start. Set `false` to skip (used by fleetd's own subprocess-spawning tests) |
| `FLEETD_VERSION_CHECK` | auto | installed-root-resolution. What fleetd does when the installed fleet-controller is another version than the one it runs: `auto`, `warn`, `exit` or `off` (`fleetd/version_drift.py`, `Supervisor.version_check_cycle`). Only a fleetd whose own folder is under `~/.claude/plugins/cache` compares; a checkout never does. The installed version is the install record's (`plugin_root.records()`); an unreadable record is no reading. Drift counts after two differing reads one cycle apart. `warn`: one stderr line per cycle, one Slack notice per version pair (`fleet_slack_post`, pseudo-tid `fleetd-version`), `version`/`installed_version`/`version_drift` in `GET /health`, and `<state_dir>/fleetd-version.json`, which the dashboard, the monitor (`fleet_version_drift_line`) and the overseer read. `exit`: no new worker from the queue, then exit code 75 at a cycle boundary (after the detection cycle) with no spawn or dispatch in flight and no inspector or prescan worker; under a service manager also only when no worker is running, because the manager stops the unit's remaining processes with fleetd. `auto` is `exit` when `INVOCATION_ID` is set, else `warn`. Loop guard: `<state_dir>/fleetd-version-exit.json` holds the pair fleetd exited for; a fleetd that finds the same pair warns and stays up. The check never raises into the cycle |
| `FLEET_KILL_GRACE_SECS` | 10 | Wait for cooperative shutdown before SIGTERM |
| `FLEET_KILL_VERIFY` | true | Fall back to stop-file-only kill when false |
| `FLEET_FENCE_ENFORCE` | true | Enable generation fencing in flow.sh |
| `FLEET_QUEUE_LOCK_TIMEOUT` | 5 | Spawn queue flock timeout in seconds |
| `FLEET_POLL_INTERVAL` | 30 | Seconds between monitor cycles |
| `FLEET_STALL_WARN_SECS` | 600 | Stale heartbeat threshold for WARN. Raised from 300 — background subagents are waited for up to 10 minutes at exit (`CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS`), so 300 false-positived on a worker legitimately still exiting. Must stay strictly less than `FLEET_STALL_KILL_SECS`/`FLEET_STALL_RESTART_SECS` |
| `FLEET_STALL_KILL_SECS` | 900 | Stale heartbeat threshold for KILL |
| `FLEET_STALL_RESTART_SECS` | 1800 | Stale heartbeat threshold for KILL+RESTART |
| `FLEET_ABANDON_WARN_HOURS` | 1 | Abandonment threshold for WARN |
| `FLEET_ABANDON_KILL_HOURS` | 4 | Abandonment threshold for KILL+RESTART |
| `FLEET_ZOMBIE_SECS` | 900 | Unresolved waiting entry threshold |
| `FLEET_ACTIVITY_WARN_SECS` | 240 | Agent-activity staleness → WARN. Second, independent liveness input to `detect_stalls`, read from `{tid}-activity.log` (written per tool call by `ticket-auto-pipeline/hooks/agent-activity.sh`) and applied only while a spawn bracket is open. The watchdog `alive` line proves the *router* is running; this proves the *agent* is. 240s is deliberately well under `FLEET_STALL_WARN_SECS` — an agent that has made no tool call in 4 minutes is anomalous even though a router waiting 4 minutes is not |
| `FLEET_ACTIVITY_STALE_SECS` | 900 | Agent-activity staleness → KILL. Capped at WARN for tickets with no fleetd run-registry entry, so a human running `/ticket-auto` by hand — who reads output and thinks between tool calls — is never escalated to an intervention |
| `FLEET_FOREIGN_ACTIVITY_SECS` | 300 | Seconds of `{tid}-activity.log` silence after which an open pipeline bracket that fleetd does not own reads as a crashed run rather than as another orchestrator's live session. The dual-invocation interlock (`detect_foreign_run`) defers dispatch only when all three hold: an unresolved `|waiting|` bracket, no live fleetd worker, and a tool call inside this window. The window is what separates a **foreign run** from an **orphan** — collapse them and every crash recovery looks like a human at the keyboard, and fleetd stops recovering anything. A cooperative lock was rejected: the manual path is an LLM following prose, and a lock that is usually honoured turns a visible collision into a rare one nobody watches for |
| `FLEET_GATE_RECONCILE_INTERVAL` | 300 | Seconds between hold-reconciliation passes, run from `run_observe`'s live loop (`Supervisor._hold_reconcile_pass`, gated on `gate_hold.is_due(...)`) — deliberately its own cadence, not a step of the 30s detection sweep, and never the still-dormant phase-dispatch path. Detection reads local logs; a held-ticket re-check is a Linear round trip per held ticket, and a human running `/ticket-approve` is not a sub-minute-latency event. For `hold_kind='gate'` the probe re-runs `gate-check.sh --mode entry` (never `--mode reapprove` for an entry hold, which writes `APPROVAL_REVOKED` on any non-pass and would gate-stop a ticket nobody has looked at yet; a hold the reapprove gate itself set, `hold_reason` `reapprove-needs-human`/`reapprove-plan-changed`, is probed with `--mode reapprove`, which holds the ticket until a person approves the current plan) against a scratch log, appending its lines to the real pipeline log only when the answer changed — a ticket held over a weekend must not accumulate one identical `GATE\|gate\|fail\|held:` line per pass. `hold_kind='human'` (human-hold-protocol) probes Linear comments instead via `probe_human_answer` — same cadence, same UNAVAILABLE-on-API-failure discipline. In `auto` mode this probe is not read-only: it performs the gate's policy approval write, so a row held only for complexity closes within one interval of an upgrade or of a `semi-auto` ticket's hold being probed (see `gate_hold.py`). A row whose gate already passed in the ticket's own log, with the approval in its manifest, closes without a probe |
| `FLEET_GATE_HOLD_NOTIFY` | true | When fleetd creates a `hold_kind='gate'` row — `_gate_hold_intake_pass` (approval-type `gate-held` reasons only: `complex-ticket`, `manual-mode`, `default-fallback`, `plan-changed-since-approval`, `reapprove-needs-human`, `reapprove-plan-changed` and, since 0.72.0, `open-human-questions`, whose sentence is `The plan has a question that only a person can answer, so the ticket waits for a person's approval.`) or phase dispatch's `_create_phase_dispatch_hold` — it posts one tracker comment (`gate_hold.post_gate_hold_comment`, the same `save_comment` path as `post_human_hold_comment`) and sends one Slack message (`fleet_notify_gate_held`), each saying why in a plain sentence and giving `bash ~/.claude/skills/ticket-approve/approve.sh <ID>`. Both also state the question (one-approval-action): `gate_hold.hold_question(tid, reason, log_file)` runs ticket-auto-pipeline's `hold-question.sh text <tid> <reason> <log>` once per new hold (lib from `phase_dispatch.ticket_auto_lib_dir()`, 5 s timeout, an environment of `PATH, HOME, REPOS_ROOT, LANG, LC_ALL, TMPDIR` only) and passes the line as `question=` to `gate_hold_comment_body` (after the Why line) and `_notify_gate_held`. The line is the fired complexity axes for a `complex-ticket` hold and, for an entry-gate reason with an open plain-text risk, `Approving also acknowledges the recorded Regression Risk.` (left out when the ticket's log is in effective mode `auto`, where a risk is recorded and not gated); only allow-listed axis names, integer weights and fixed sentences. A missing script, non-zero exit, timeout, more than one line, over 400 characters or a character outside `[A-Za-z0-9 ();:,.-]` gives no question and exactly the earlier text and calls. The announcement still names one command, `approve.sh`. Both creators call one helper, `supervisor._announce_gate_hold_created`, and only when their `set_hold` returned a rowcount, so a repeat pass, restart, repeated event, or a row seen by the other path sends nothing. The Slack sidecar key comes from one bash derivation, `fleet_gate_held_key` (latest `gate-held` outbox record `{seq}@{ts}`, else the `held: gate` outcome line's timestamp; fleetd then falls back to `hold:{hold_id}`), shared with `fleet-reconcile.sh`'s `held: gate` notification, which reads the outbox from `FLEET_PIPELINE_LOG_DIR`. The sidecar also records the hold it was sent for (fleetd's `hold_id`, else the open gate row read from the store), so a later send under another key for the same still-open hold is skipped: one hold, one message, whichever sender runs first. Nothing on release. `false` keeps the row and sends nothing |
| `FLEET_EPIC_WALKTHROUGH_NOTIFY` | true | epic-walkthrough. Inside the epic scan (`_fleet_scan_epic_branch_ready`), `_fleet_epic_walkthrough_check` sends one Slack message per epic (`fleet_notify_epic_walkthrough`) the first time a scan finds every child Done by the pipeline's own record (`ticket_pipeline_terminal_done`, not the tracker column), at least one child with a non-empty `artifacts/recordings/manifest.jsonl`, and an epic stage that is not `Done`. It covers epics with or without a Branch Directive and epics at Review or UAT. The message is fixed text plus the epic id and names `bash ~/.claude/skills/lib/record-stitch.sh video --epic <EPIC>`; fleet renders nothing. The mark `{state_dir}/<EPIC>-walkthrough-notify.json` is claimed with a `noclobber` write before the post, so concurrent scans (dashboard, `fleet-monitor.sh`, fleetd) and restarts post once. Limits: a Slack failure after the mark loses the message; a wiped state dir lets it be sent again; no message for an epic first seen at stage `Done`, for a child added after the message, or for an epic with a cancelled child (its children are never all Done); none when the scan itself returns early (`get_issue` or `epic-branch.sh` not loadable). With Slack not configured the message is a log-only line and the epic is still marked. `false` sends nothing and marks nothing |
| `FLEET_EPIC_CLEANUP_SWEEP` | false | epic-cleanup-sweep. Inside the epic scan, right after the walkthrough check, `_fleet_epic_cleanup_sweep_check` runs ticket-auto-pipeline's `lib/epic-cleanup-sweep.sh` once for an epic whose children are all Done. The script collects the epic's PR review notes into one cleanup ticket and attaches it to the epic, so the epic is not ready again until that ticket is Done. Only fleetd does this: the check needs `FLEETD_SCAN=1`, which fleetd sets on its own scan subprocess, so a dashboard or monitor scan creates nothing and writes no sweep state. It also needs `LINEAR_API_KEY` and `REPOS_ROOT`, and `FLEET_AUTO_DISPATCH=true` for the ticket to start without a person. The first fleetd scan with the flag on gives every epic that is already complete the state `baseline`, whatever its `dispatch` flag, and such an epic is never swept. While the flag is on and the state is `creating`, `created` or `failed`, the scan opens no integration PR and does not advance the epic. After three failed tries the state is `failed-final`: one Slack message, one line in `{state_dir}/cleanup-sweep.log`, and the epic goes on without a cleanup ticket. Turning the flag off stops new tickets only; a cleanup ticket that is already attached still holds its epic. See "Epic cleanup sweep" under the detector table |
| `FLEET_HOLD_WARN_HOURS` | 2 | Age past which `detect_human_hold` reports severity 1 for a `held: human` ticket. Never anything above 1, at any age — see detector #15's table entry for why |
| `FLEET_HOLD_ESCALATE_HOURS` | 24 | Age past which `fleet_notify_hold`'s `escalate` transition sends one additional, louder Slack message, gated on `escalated_at` so it fires at most once per hold. Escalation lives here, not in `detect_human_hold`'s severity — a severity-2+ response would kill or restart a ticket that has no process to kill |
| `FLEET_READY_STALE_HOURS` | 48 | Age (from the manifest's own `ready.checked_at`) past which `detect_stalled_approved_children` (D-18) reports a not-ready child under the `stale` finding and `fleet_notify_readiness` fires its `stale` Slack message, rather than staying silently skipped (dor-readiness-gate-foundation task 7.5) |
| `FLEET_HOLD_MAX_ATTEMPTS` | 3 | Bound on the ask → partial-answer → re-ask loop (`gate_hold.human_hold_attempt_exceeds_max`). A request that would push a ticket's `hold_attempts` past this writes `META\|gate-stop\|fail\|HUMAN_HOLD_EXHAUSTED` instead of creating another hold — matches `RECONCILE_EXHAUSTED`'s shape. `hold_attempts` never resets on release |
| `FLEET_STORE_ENABLE` | true | Set `false` to disable the state store entirely — fleetd stops writing it and every detection engine falls back to reading the log files, which is the pre-store behaviour |
| `FLEET_STORE_EVENT_RETENTION_DAYS` | 30 | Age past which `log_events`/`activity_events` projection rows are pruned. Projections only — nothing fleetd authored is ever pruned, and anything dropped returns on a rebuild |
| `FLEET_ROUTER_STEP_SHELL` | false | Phase-level dispatch runs the router's own `router-step.sh`/`prescan-run.sh` steps (post-spawn, inspector, retro-check, prescan) — see "Router-step delegation". Off: the Python retro port, and no post-spawn, inspector or prescan on that path. Required by `FLEET_PHASE_DISPATCH_ENABLE=true`: fleetd refuses to start without it |
| `FLEET_ROUTER_STEP_TIMEOUT` | (per step) | Seconds; overrides every router-step call's timeout (defaults 30/60/180) |
| `FLEET_ACTIVITY_LOG_MAX_LINES` | 500 | Ring cap on `{tid}-activity.log`. Read by the hook, not the detector: only the last line's age and the current bracket's line count have consumers |
| `FLEET_RUNAWAY_CALL_THRESHOLD` | 300 | Tool calls within one open spawn bracket above which `detect_runaway_calls` emits WARN. The mirror image of the activity-stall signal: a stalled agent stops calling tools, a runaway one never stops, and both keep the router's watchdog chirping. Counted per bracket rather than per log, so a long ticket is not flagged for being long. Must stay below `FLEET_ACTIVITY_LOG_MAX_LINES` — the activity log is ring-capped, so the count saturates there and a threshold above the cap is unreachable. WARN-only by design; a high call count is evidence, never proof |
| `FLEET_MAX_RESTARTS` | 2 | Max automatic restarts before giving up |
| `FLEET_ORPHAN_RESTART_GRACE_SECS` | 60 | GitHub #364. `_count_restarts` (`fleet-intervene.sh`) exempts a `META|fleet-restart` marker from the `FLEET_MAX_RESTARTS` cap when its window shows `META|orphan-reaped` evidence, no phase terminal, and the wall-clock time to the next restart marker (or now) is within this many seconds — an attempt whose whole life was spent reaping a leftover orphan pinger/watchdog and crashing again immediately, not a genuine hang. Two orders of magnitude below `FLEET_STALL_WARN_SECS`/`FLEET_STALL_RESTART_SECS`, so a real hang (which runs for the many minutes those thresholds require before fleet intervenes) is never exempted |
| `FLEET_AUTO_DISPATCH` | false | Must be `true` to enable automatic dispatch of planned tickets from initiative epics. Detection still runs and reports; dispatch is the actuation step. Whether the approval gate then stops a dispatched ticket depends on the worker's autonomy (`FLEET_WORKER_AUTONOMY`; unset, whole-ticket spawn uses `auto` and phase dispatch uses `TICKET_AUTONOMY`, else `manual`): under `auto`, simple and complex tickets are approved by policy and a pull request is merged on a Smooth outcome, and a ticket stops only for an open `[needs-human]` question or an approval that could not be recorded; under `semi-auto`, a complex ticket stops until a person approves it (`bash ~/.claude/skills/ticket-approve/approve.sh <ID>`, run in their own terminal from the tickets root); under `manual`, every ticket stops. |
| `FLEET_WORKER_AUTONOMY` | auto | Autonomy every fleetd-dispatched ticket runs under: `auto`, `semi-auto` or `manual` (review finding PO-9). The two dispatch paths have different defaults. Whole-ticket spawn (KILL+RESTART included): `/ticket-auto {tid} --{mode} --from-planned`, default `auto` when unset — the behaviour that path always had. Phase dispatch: passes it to `preamble.run_preamble` as `AUTONOMY` only when set explicitly; unset, the preamble keeps its own chain, `TICKET_AUTONOMY`, else `manual`, so an unconfigured host keeps human gating there. The two modes differ since 0.72.0 (ticket-auto-pipeline 0.185.0). `auto`: simple and complex tickets are approved by policy, a Regression Risk is recorded and not gated, and a pull request is merged on a Smooth outcome (a Rough or Hard complex pull request waits for a person's merge); the ticket stops only for an open `[needs-human]` question or a policy approval that could not be recorded. `semi-auto` is the earlier behaviour of both: simple tickets auto-approve and auto-merge on a Smooth outcome, complex tickets stop until a person runs `approve.sh` (above), need a risk acknowledgement and a person's merge. `manual` stops every ticket at the gate and never auto-merges. So after an upgrade whole-ticket spawn stops holding for complexity with no setting change; set `FLEET_WORKER_AUTONOMY=semi-auto` to keep the hold. Upgrade fleetd and the worker plugin cache together: a new fleetd with an old worker cache can close a hold row for a ticket the old gate still holds. Workers must run with no production credentials. `fleet-env-check.sh` refuses any other value at startup; with that check off, fleetd falls back to `auto` with a stderr warning. Restarts use this setting, not the ticket's recorded `META\|autonomy` — a ticket started by hand in `--manual` is restarted with this flag and the preamble logs `META\|mode-change`, but the ticket's effective mode is the strictest one its log records (`lib/autonomy.sh`), so it stays `manual`: its gate still holds and its pull request is not merged by the pipeline. A restart can tighten a ticket and never loosen it |
| `FLEET_BOARD_PUSHER_ENABLE` | true | Must not be `false` for `run_observe` to call `_board_pusher_pass` (`fleetd/pusher.py`) at all. No longer guards correctness (board-cursor-first-drain: a cursor-less board starts at the outbox's origin sidecar or tail, so nothing replays); it only decides whether fleetd runs a periodic pass that catches tickets whose own drain failed. On by default since 0.51.0; set `false` to stop the periodic pass. `skills/ticket-flow/outbox-drain.sh` (the router's own exit-time drain) is unaffected by this flag |
| `FLEET_BOARD_PUSHER_INTERVAL` | 300 | Seconds between board-pusher cycles when enabled, `is_due()`-gated exactly like `FLEET_GATE_RECONCILE_INTERVAL` — defaults to the same value since both are periodic passes over ticket state with no sub-minute-latency requirement |
| `FLEET_BOARD_DRIVERS` | linear | Comma-separated board driver names dispatched to by both `fleetd/pusher.py` and `outbox-drain.sh`. A driver script present on disk but not named here is never invoked — configuration is explicit, not disk-discovery |
| `FLEET_OUTBOX_STALE_THRESHOLD_SECS` | 3600 | Age of a `(ticket, board)` pair's oldest unconsumed outbox entry above which `detect_outbox_staleness` reports WARN |
| `FLEET_AUTO_RESTART` | split | Call sites disagree on unset: `fleet_can_restart` (orphan reconciliation, `fleet_restart_pipeline`) treats unset as `true`, but `fleet-detect.sh`/`fleet-dashboard.sh` treat unset as `false` and degrade a severity-3 KILL+RESTART to KILL. Set `true` explicitly for detection-driven restarts; `false` disables both |
| `FLEET_DRY_RUN` | false | When `true`, interventions are logged not executed |
| `FLEET_EPIC_BRANCH_SYNC` | true | Sync base changes into epic branch each dispatch cycle — safety mechanism against branch rot |
| `FLEET_EPIC_AUTO_PR` | false | Automatically open integration PRs when all children Done — detection runs, actuation is opt-in |
| `EPIC_BRANCH_PUSH_VERIFY` | false | Read by `ticket-auto-pipeline/lib/epic-branch.sh`. `true` forces the repo's pre-push hook to run on the epic-branch creation push. The default skips it (`git push --no-verify`) because that ref is asserted identical to `origin/<base>` — zero new commits, nothing for a hook to check — while a repo-local pre-push hook runs its preflight against whatever branch the shared `REPOS_ROOT` clone happens to have checked out, so an unrelated stale checkout could fail the push and gate-stop the whole initiative (GitHub #381). The skip is conditional on the zero-commit assertion, so implement-agent commit pushes are never affected |
| `FLEET_AUTO_DISPATCH` | false | When `false` (the documented default) fleetd sits idle — detection reports, dispatch happens only when explicitly triggered (skill or `POST /dispatch`). When `true`, the global sweep of dispatch-eligible epics (manifest `dispatch=true`) runs unchanged. |
| `FLEET_DISPATCH_LOCK_TIMEOUT` | 5 | Seconds to wait for the epic-scoped dispatch flock (`{queue}.{epic}.dispatch.lock`) per attempt — serializes dispatch/stop per epic across processes |
| `FLEET_MAX_CONCURRENT` | 3 | Max concurrent pipelines for dispatch |
| `FLEET_EPIC_REPOS_DEPTH` | 3 | Levels of non-repo directories `_fleet_repos_under_root` descends into looking for nested service repos (e.g. `microservices/<svc>`) before giving up |
| `FLEET_EPIC_REPOS` | (unset) | Comma- or colon-separated list of explicit repo paths — when set, bypasses `_fleet_repos_under_root` directory discovery entirely; for operators pinning the exact repo set |
| `FLEET_POSTMORTEM_ON_KILL` | false | Run pipeline post-mortem analysis on fleet-killed pipelines (RLVR Phase 3). Opt-in — kills can be mass interventions; network cost and gh rate limits argue for per-kill opt-in. |
| `FLEET_INSTANCE_ID` | default | Namespace for stop files and spawn queues |
| `FLEET_SUMMARY_INTERVAL_CYCLES` | 10 | Cycles between forced fleet-summary heartbeat emissions |
| `CLAUDE_BIN` | `claude` | Worker binary name used by fleetd's `spawn_worker` |
| `CLAUDE_CMD` | (unset) | Full worker command line, overrides `CLAUDE_BIN` — e.g. `claude-deepseek 2 --bypass`. The `-p '/ticket-auto-pipeline:ticket-auto {tid} ...'` invocation is always appended after it |
| `FLEET_WORKER_PERMISSION_MODE` | `bypassPermissions` | Appended as `--permission-mode` unless `CLAUDE_CMD` already specifies one. `dontAsk`/`auto` are not sane defaults for a headless worker — see design.md Decision 9 |
| `FLEET_WORKER_DISALLOWED_TOOLS` | (unset) | Passed through to the worker invocation when set — comma-separated tool names to block. Recommended defense-in-depth given `bypassPermissions` is the default worker mode (e.g. `Bash(rm -rf:*),Bash(sudo:*)`) — not enforced by fleetd, since the pipeline's autonomy model already requires unattended write access to the workspace |
| `FLEET_WORKER_ISOLATE_SETTINGS` | true | headless-worker-isolation Task B. Appends `--setting-sources project,local` plus a `--settings` JSON override re-enabling only `ticket-auto-pipeline`/`fleet-controller` — live-probed as the actual mechanism that silences claude-mem's plugin SessionStart hook, output-style hooks and caveman mode, all of which are enabled only at user scope. Set `false` to opt a worker back into full user-scope settings (loses the isolation) |
| `FLEET_WORKER_PLAYWRIGHT_MCP` | true | Follow-up to GitHub #913. Appends `--mcp-config <ticket-auto-pipeline/mcp/playwright.json>` (last, since it takes several values) to whole-ticket and VERIFY phase workers, so their verify agent has `mcp__playwright__*` tools: under `FLEET_WORKER_ISOLATE_SETTINGS` a user-scope server in `~/.claude.json` is not loaded (live-tested). Skipped when a `.mcp.json` in fleetd's cwd or an ancestor defines `playwright` — live-tested, `--mcp-config` would silently win over it, and a project definition is the operator's deliberate choice — and when `CLAUDE_CMD` carries `--mcp-config`/`--strict-mcp-config`. The file is found through `FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG`, else `<skills lib>/.plugin-root`, the newest plugin cache, this checkout. Each worker gets `FLEET_PLAYWRIGHT_MCP_CONFIG` and `FLEET_WORKER_SETTING_SOURCES` from its own argv (never inherited), which `verify-preflight.sh` reads. Guarded by `fleetd/tests/test_worker_playwright_mcp.py` |
| `FLEET_WORKER_PLUGIN_MARKETPLACE` | `willard-pro-claude-plugins` | Marketplace slug used to build the `<plugin>@<marketplace>` keys in the `FLEET_WORKER_ISOLATE_SETTINGS` override — a property of how a given host added the marketplace, not of the plugins themselves |
| `FLEET_WORKER_NEW_SESSION` | false | `true`: each worker fleetd starts leads its own session and has no controlling terminal (`setsid` in `fleetd/spawn_backend.py`, in place of its own process group in fleetd's session). Read at every spawn; sidecars (exporter, observer) are not affected. Not a security boundary: a worker is the same Linux user as fleetd. Under a service manager nothing changes. For a fleetd run in a terminal, a tool in a worker cannot open `/dev/tty` and closing the terminal sends the worker no hangup. Kill, adoption and Ctrl-C at fleetd's terminal are unchanged: a worker leads its own group either way, and fleetd never signals a worker when it stops. The default flips with the phase dispatch defaults after the owner's live check |
| `FLEET_WORKER_ENV_MODE` | inherit | Which of fleetd's environment names a worker gets (`fleetd/worker_env.py`; see "Worker environment"). `inherit`: all of them, as before. `allowlist`: only the listed names, and never a name on the never-list. Any other value reads as `inherit`, with one log line and a `WORKER_ENV_MODE` warning row. Read from fleetd's environment, so a change needs a restart. Sidecars (exporter, observer) get fleetd's environment in both modes. Not a security boundary: a worker is the same Linux user as fleetd, so it can still read fleetd's environment from `/proc`, the credential files under `HOME` (model login, `gh`, ssh, netrc), the state directory, the run registry and this report, it can edit the service environment file or `FLEET_WORKER_ENV_ALLOW` for the next fleetd start, and it can signal fleetd |
| `FLEET_WORKER_ENV_ALLOW` | (unset) | Names, separated by spaces or commas, that `allowlist` mode passes as well: the project's own settings. Exact names, no pattern. A name on the never-list is refused, logged once by name and shown in the `WORKER_ENV_MODE` row; an entry that is not a name is counted and never printed. A setting that holds `=` anywhere (a pasted `NAME=value`) is not used at all: no name from it is passed, reported or printed, and it counts as one invalid entry. Needs a fleetd restart. It has no catalog entry (`features.json` holds switches and enumerations; this is a list). The same not-a-boundary limits apply |
| `FLEET_WORKER_LOG_RETENTION` | 3 | Generations of `{tid}-gen{N}.json`/`.stderr`/`-exit.json` kept per ticket; older ones are swept at reap |
| `FLEET_MERGE_POLL_CYCLES` | 10 | `run_observe` cycles between periodic merge-poll sweeps (`lib/merge-poll.sh`'s `merge_poll_sweep`, outer `timeout=60`) — the async complement to `pipeline-finalize.sh`'s one-shot post-outcome sweep, catching PRs that merge after the pipeline process has already exited. A missing script is a no-op |
| `FLEET_DETERMINISTIC_FAILURE_SECS` | 5 | A worker exit faster than this counts toward the deterministic-failure circuit breaker streak |
| `FLEET_DETERMINISTIC_FAILURE_COUNT` | 3 | Consecutive fast-failure streak length that trips the circuit breaker (halts dispatch) |
| `FLEET_ENV_CHECK_LIVE_PROBE` | false | Opt-in: `fleet-env-check.sh` spawns one real worker turn to verify `permission_denials == []`. Off by default — never runs in `make test`/CI |
| `SLACK_BOT_TOKEN` | (unset) | Bot token for `fleet-notify.sh`'s `chat.postMessage` calls. Absent → notifications degrade to log-only |
| `FLEET_OTEL_WORKER_ENVIRONMENT` | `pipeline` | `deployment.environment` stamped on every worker spawn (worker-telemetry-env) — separates autonomous pipeline execution from interactive use on the same telemetry backend |
| `FLEET_OTEL_WORKER_EXPORT_MS` | 2000 | `OTEL_BSP_SCHEDULE_DELAY` (ms) stamped on every worker spawn — shortens the runtime's own batch-export interval below its SDK default so a killed worker loses less buffered telemetry |
| `FLEET_OTEL_HEADERS` | (unset) | `key1=val1,key2=val2` extra headers on fleetd's own OTLP exporter requests, and forwarded unchanged as `OTEL_EXPORTER_OTLP_HEADERS` on every worker spawn so both streams authenticate against the same collector |
| `FLEET_OTEL_SPAN_MAX_AGE_SECS` | 86400 | LANGFUSE_ROOT_SPAN_UNCLOSED, issue #360. Age past which `OtlpEmitter.sweep_abandoned` (run every poll cycle, not only at shutdown) force-closes a still-open root span with `pipeline.outcome=abandoned` and ERROR status — a backstop for a terminal exit path this file has not learned about yet, or a `META|outcome`/`META|dead-letter` line that never made it to disk. 24h is generous relative to `FLEET_ABANDON_KILL_HOURS` (4h) — every legitimate fleet-controller intervention has had six times as long to resolve the ticket, or at least write the terminal marker this sweep compensates for the absence of, before the sweep would touch it |
| `FLEET_TRACE_PROPAGATE_ENABLE` | false | trace-context-propagation (langfuse-evidence-layer Phase 3) — the exporter *itself* always derives a trace id from `run_id` and a span id from `(run_id, phase, step, occurrence)` regardless of this flag (fixed for issue #361, LANGFUSE_TRACE_REPLAY_INFLATION; the span key's `generation` input was replaced by `step`/`occurrence` across two follow-up rounds, after `generation` was found frozen across retries and missing `step` entirely — colliding both the router's own VERIFY-retry loop and PR-REVIEW's four steps onto one span id — and after a first `step`/timestamp fix was itself found to still collide, since `phase_bracket_open` stamps at second resolution and two brackets can share a UTC second; `occurrence`, a sequential-read count with no timing dependency, cannot). This flag governs only whether the *trace* id (not the span id — `Supervisor.spawn_phase_worker` runs before the bracket it derives a span id for even exists, so it approximates with `attempt - 1`) is *also* exported into the worker's environment as `TRACEPARENT`, so the worker's own runtime telemetry (if any) nests its observations beneath the exporter's root span instead of opening an unrelated trace. Stays off until a real end-to-end ticket confirms a derived parent span — which reaches the backend *after* the children that attached to it — reconciles into one trace rather than two (design.md Gate verdicts, phase 4, not yet run) |
| `FLEET_SCORE_EXPORT_ENABLE` | false | Gates `run-score-export.sh`'s periodic sweep (run-score-export). Also requires `LANGFUSE_HOST`/`LANGFUSE_PUBLIC_KEY`/`LANGFUSE_SECRET_KEY` — any one missing is a no-op |
| `LANGFUSE_HOST` | (unset) | Base URL for the score-export sweeper's `POST /api/public/scores` calls |
| `LANGFUSE_PUBLIC_KEY` / `LANGFUSE_SECRET_KEY` | (unset) | HTTP Basic Auth credentials for the score-export sweeper |

## Known sharp edges

- **Dependency on ticket-auto-pipeline libs**: Fleet controller bridges to `linear-api.sh` and `heartbeat.sh` from ticket-auto-pipeline. If those change, fleet controller must be tested.
- **Spawn queue is file-based**: No atomicity guarantees for concurrent readers. Single-writer (dispatch) single-reader (monitor) design avoids this in practice.
- **Pipeline log fragility**: `_last_field` correctly uses awk joins for field 5+ (message) to avoid `cut -f5` truncation. New detectors must use `_last_msg` for message fields.
- **Stop file namespacing**: Uses `FLEET_INSTANCE_ID` to avoid collisions between multiple fleet controller instances.

## Related docs

- [Fleet controller architecture](docs/fleet-controller.md)
- [Human Hold schema](../ticket-auto-pipeline/docs/human-hold-schema.md) — the request contract `gate_hold.py`'s `human` predicate and `fleet-detect.sh`'s `detect_human_hold` both consume
- [Root CLAUDE.md](../CLAUDE.md)
- [ticket-auto-pipeline CLAUDE.md](../ticket-auto-pipeline/CLAUDE.md)
