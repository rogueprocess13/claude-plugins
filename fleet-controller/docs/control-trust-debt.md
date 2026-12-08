# Control-side trust debt

fleetd is the control side of phase-level dispatch. A worker is one `claude -p` phase process. Today both run as one operating-system user, and fleetd runs scripts and reads files that a worker can change. This page lists every such place, as built. It is the input list for the later work that separates the two sides; nothing here is fixed by this page.

The page names classes of site and the code that holds them. It gives no steps for misuse.

A site belongs to one or more of these classes:

- **E, whole environment**: a child process gets fleetd's whole environment, credentials included.
- **S, script from a shared place**: fleetd runs or sources a script from a folder a worker can write (the synced scripts in the user's home, the plugin cache).
- **G, git in a worker repository**: fleetd runs `git` or `gh` inside a repository a worker has written, so that repository's configuration and hooks apply.
- **R, worker-written input decides**: a decision of fleetd rests on a file or log line a worker wrote.
- **W, shared file written by control**: fleetd writes into a file a worker also writes.

## 1. Child processes with the whole environment (E, S)

| Site | What runs |
|---|---|
| `router_step._run` | `router-step.sh` (`post-spawn`, `inspector`, `inspector-done`, `retro-check`), `prescan-run.sh`, `playwright-scrub.sh` |
| `orchestration._item_env` (fallback when the caller gives no environment) | pre-dispatch items such as `plan-commit.sh` |
| `orchestration.effective_autonomy` | `autonomy.sh` over the ticket's log |
| `orchestration.run_worktree`, `run_finalize` | worktree release, `pipeline-finalize.sh` |
| `phase_dispatch.phase_terminal_write`, `phase_bracket_open`, `capture_phase_return` | `spawn-helper.sh` writers |
| `phase_dispatch.adopt_position_via_detect_resume` | `detect-resume.sh` |
| `phase_dispatch.resolve_ticket_type`, `resolve_ticket_complexity` | bash that sources `notes-parse.sh` |
| `phase_dispatch.run_gate_check` | `gate-check.sh`, which sources the ticket's env file |
| `preamble.run_preamble` | `ticket-preamble.sh`, which reads project settings files |
| `gate_hold.py` (gate probe, hold comment, `needs-info` triggers) | `gate-check.sh`, `flow.sh`, tracker calls |
| `pusher.py` | `board-cursor.sh` and the board drivers |
| `supervisor.py`: detection scan, `_bash_dispatch`, merge-poll sweep, score export sweep | `fleet-detect.sh`, `fleet-dispatch.sh`, `merge-poll.sh`, `run-score-export.sh` |
| `__main__.py` startup check | `fleet-env-check.sh` |
| `lib_sync.check` | the installed plugin's sync hook, which rewrites the shared script folder |
| `worker_env.preflight` (from `fleet-env-check.sh`, `allowlist` mode only) | `git --version`, `gh auth status`, the worker binary's `--version`, with the worker's allow-list environment, not the whole one |
| `Supervisor.spawn_worker` | the worker itself: `worker_env` is a copy of fleetd's environment |
| `Supervisor.maybe_spawn_otel`, `maybe_spawn_observer` | the two sidecars: fleetd's whole environment in both modes of `FLEET_WORKER_ENV_MODE` |

`fleetd/tests/test_orchestration_runner.py` counts the whole-environment copies in `orchestration.py`; the count may only go down. No test counts the other modules yet.

**The worker's environment, by mode.** With `FLEET_WORKER_ENV_MODE=inherit` (the default) the `Supervisor.spawn_worker` row stands as written. With `allowlist`, `fleetd/worker_env.py` passes listed names only, and these groups of it are debt, each for a later phase to remove:

| Group | What a worker still gets |
|---|---|
| `github` | the GitHub token and host names of `orchestration._ENV_SECRETS` |
| `tracker` | the tracker key and team |
| `model` | the model client's key, token, endpoint and cloud-provider names |
| `telemetry` | the exporter endpoint names, and the header value fleetd sets under `OTEL_EXPORTER_OTLP_HEADERS` |
| `verify` | the UAT test password and the browser settings |
| `toolchain` | build tool homes, the ssh agent socket, git identity names |
| operator list | whatever `FLEET_WORKER_ENV_ALLOW` names, except a never-list name |

Neither mode is a boundary while both sides are one user: a worker can read fleetd's own environment from `/proc`. `fleetd/tests/test_worker_env_children.py` holds what a worker's own environment and the files fleetd writes at a spawn carry.

## 2. Child processes with a named environment (S)

These get `orchestration.build_item_env`: a fixed list of names, plus every `FLEET_` and `TICKET_` setting, plus a credential group only when named. The script is still found in the shared script folder.

| Site | Credential group |
|---|---|
| Post-dispatch `bash` items (`outcome-label-check.sh`, `planned-feedback-write.sh`, `return-completeness-check.sh`) | none |
| `run_flow_trigger` (`flow-run.sh`, then `flow.sh`, which drains the outbox at exit) | tracker |
| `run_auto_merge`, `router_step.pr_feedback_check` | GitHub |
| `router_step.plan_review_prepare`, `plan_review_done`, `plan_review_revise`, `plan_review_state` | none |
| The sequence close (`gitnexus-refresh.sh`) | GitHub |
| `gate_hold.hold_question` (`hold-question.sh`) | none; its own short list of names |

Debt: the `FLEET_`/`TICKET_` pass is by prefix, not by name. A credential stored under such a name would reach every item.

## 3. git and gh in a repository a worker wrote (G)

| Site | Call |
|---|---|
| `planned-feedback-write.sh` | `git -C <repo> rev-parse`, `git diff` |
| `gitnexus-refresh.sh` | `git fetch` and a detached checkout in the index worktree, then the indexer, with the GitHub group |
| `plan-commit.sh` (through `openspec-tracking-check.sh commit`) | a commit of the plan in the tickets workspace |
| Worktree release (`run_worktree`) | `git worktree` calls |
| `fleet-dispatch.sh`, `epic-branch.sh` | branch create, sync and push in every working repository |
| `run_auto_merge` (`_gh`) | `gh pr view`, `gh pr merge`; the repository name comes from the log |
| `merge-poll.sh` | `gh pr view` |

## 4. Scripts that source or evaluate worker-reachable content (S, R)

| Site | What is read as code |
|---|---|
| `gate-check.sh` through `ticket-env.sh` | the ticket's env file in the scratch folder, written by the preamble and readable and writable by a worker |
| `plan-review.sh` | the output of `ticket-dir.sh` (evaluated); `plugin-cache.sh` (sourced) |
| `outcome-label-check.sh`, `planned-feedback-write.sh` | `manifest-write.sh`, `confidence.sh` from the shared script folder |
| `phase_dispatch.resolve_ticket_complexity` | `notes-parse.sh`, sourced, over `notes.md` |
| `preamble.run_preamble` | values of fields in project settings files |

## 5. Worker-written inputs that decide (R)

| Decision | Input | Reader |
|---|---|---|
| Phase done or failed | `META\|phase-result`, terminal lines, gate-stop lines in the pipeline log | `phase_dispatch.classify_phase` |
| Next step | the same log, loop counters counted from it | `phase_dispatch.next_step`, `evaluate_loop` |
| Resume position when the store has none | the log | `adopt_position_via_detect_resume` |
| Merge or not | mode, Merge Policy and integration branch from the env file; class from `notes.md`; outcome, pull request number and ticket branch from the log; repository from `META\|pr-created` | `orchestration.gather_merge_inputs`, `decide_merge` |
| Which pull request is asked for feedback | the pull request number in the log | `router-step.sh pr-feedback-check` |
| Plan review verdict | the reviewer's return text and its result file | `plan-review.sh done` |
| Whether a plan review runs | class in `notes.md`, the write-once mark in the log | `plan-review.sh prepare`, `state` |
| Policy approval at the gate | mode from the log, class and open questions from `notes.md` | `gate-check.sh` |
| Text given to the EXEC worker on a revise | a file under `logs/` that `plan-review.sh` wrote from the reviewer's findings | `spawn_phase(…, instructions=)` |
| Where all per-ticket state is | the anchor `$REPOS_ROOT/.ticket-auto/log-dir` | `fleetd/log_dir.py` |
| Approval itself | the ticket manifest under `$REPOS_ROOT`, a file a worker can write | `gate-check.sh`, `gate_hold._manifest_confirms_gate_pass` |
| Supersede check | manifest stage `Canceled`, stop pins in the state dir | `Supervisor._record_stale_reason` |

## 6. Files both sides write (W)

- The pipeline log. fleetd writes the review terminals, the plan-review bracket, the EXEC terminal of a router-marked ticket, `META|post-dispatch`, `META|sequence`, `META|worker-exit`, gate-stop lines and trace context into the file the worker appends to.
- The pending record `<state dir>/<tid>-post-dispatch.json`. It is written by fleetd only, but the state dir is not closed to a worker. The later separation has to move it to a place only control can write.
- The fence file `<tid>-fence`, read by `flow.sh` inside a worker.
- The ticket manifest and the outbox, written by `flow.sh` whoever runs it.
- The per-ticket scratch folder (env file, spawn-meta).

## 7. Other open items

- **Armed merge.** `gh pr merge --squash --auto` leaves GitHub's auto-merge armed. A later supersede, stop, cancel or `PR_FEEDBACK_EXHAUSTED` does not disarm it.
- **Merge before the feedback check.** `run_auto_merge` runs before `pr-feedback-check`, so a person's comment that arrives late is read after the merge call.
- **Association is not permission.** The feedback check routes on `authorAssociation` (`OWNER`, `MEMBER`, `COLLABORATOR`). A `MEMBER` may have read access only.
- **Worker merge.** The PR-review worker still holds a merge tool. fleetd records `observed: merged by worker` and cannot refuse it.
- **Reviewer tools.** The plan reviewer is forked with `claude -p`. Whether its agent's tool restriction applies to that process, so that it cannot write outside its result file, is not yet confirmed on a live run.
- **Position format.** `transition_hook` receives the position as stored (`STEP_5#1`). A consumer has to use `phase_dispatch.parse_position`.
- **Triggers inside workers.** Most `workflow.json` triggers fire inside a worker (see `phase-transitions.md`, section 3). `transition_hook` sees them only at the next boundary.
- **Serial off-lock jobs.** Network items run one after another on the main loop; the worst case for one STEP_4_6 record is about 9 minutes, and reaping waits that long.
- **Child entries in memory.** An `INSPECTOR` or `PRESCAN` child and its parked decision live in memory only.
- **Brackets.** fleetd opens and closes only the brackets named in section 6. Every other phase bracket is the worker's.
- **Foreign run.** A person can start `/ticket-auto` for a ticket fleetd already dispatched; fleetd defers only when it sees the run at dispatch time.
