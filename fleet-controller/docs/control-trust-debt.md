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

With `FLEET_HELPER_ENV_MODE=inherit` (the default, fleet-controller 0.119.0) this table stands as written. With `narrow`, which a two-user deployment file forces, every helper row gets the environment of "Helper environment: what the second user needs" below instead; the worker and sidecar rows are not helpers and are unchanged.

| Site | What runs |
|---|---|
| `router_step._run` | `router-step.sh` (`post-spawn`, `inspector`, `inspector-done`, `retro-check`), `prescan-run.sh`, `playwright-scrub.sh` |
| `orchestration._item_env` (fallback when the caller gives no environment) | pre-dispatch items such as `plan-commit.sh` |
| `orchestration.effective_autonomy` | `autonomy.sh` over the ticket's log |
| `orchestration.run_worktree`, `run_finalize` | worktree release, `pipeline-finalize.sh` |
| `phase_dispatch.phase_terminal_write`, `phase_bracket_open`, `capture_phase_return` | `spawn-helper.sh` writers |
| `phase_dispatch.adopt_position_via_detect_resume` | `detect-resume.sh` |
| `phase_dispatch.resolve_ticket_type`, `resolve_ticket_complexity` | bash that sources `notes-parse.sh` |
| `phase_dispatch.run_gate_check` | `gate-check.sh`, which reads the ticket's env file as text (section 4b) |
| `preamble.run_preamble` | `ticket-preamble.sh`, which reads project settings files |
| `gate_hold.py` (gate probe, hold comment, `needs-info` triggers) | `gate-check.sh`, `flow.sh`, tracker calls |
| `pusher.py` | `board-cursor.sh` and the board drivers |
| `supervisor.py`: detection scan, epic dispatch and stop (`_bash_dispatch`), orphan reconcile, predicted confidence, the notices, the verify-retry event, merge-poll sweep, score export sweep | `fleet-detect.sh`, `fleet-dispatch.sh`, `fleet-reconcile.sh`, `fleet-feedback.sh`, `fleet-notify.sh`, `events.sh`, `merge-poll.sh`, `run-score-export.sh` |
| `__main__.py` startup check | `fleet-env-check.sh` |
| `lib_sync.check` | the installed plugin's sync hook, which rewrites the shared script folder |
| `worker_env.preflight` (from `fleet-env-check.sh`, `allowlist` mode only) | `git --version`, `gh auth status`, the worker binary's `--version`, with the worker's allow-list environment, not the whole one |
| `Supervisor.spawn_worker` | the worker itself: `worker_env` is a copy of fleetd's environment |
| `Supervisor.maybe_spawn_otel`, `maybe_spawn_observer` | the two sidecars: fleetd's whole environment in both modes of `FLEET_WORKER_ENV_MODE` |
| `facts.read_directive` (`directive-fetch` row; `FLEET_CONTROL_FACTS` only, fleet 0.114.0) | `directive-fetch.sh <TID>`, with fleetd's whole environment, the tracker key (`LINEAR_API_KEY`) included; its output is read as data (`facts.parse_directive`), never sourced; a `curl` it started can outlive the 30-second timeout |

**One call point, since 0.87.0 (interim).** The helper starts of `orchestration.py`, `phase_dispatch.py`, `preamble.py`, `router_step.py`, `lib_sync.py` and `__main__.py` go through `fleetd/helper.py` (`run_helper`, `run_helper_group`), and `fleetd/helpers.tsv` has a row for each. Every row above still stands in `inherit` mode: the call point hands the environment on as the call site built it. Since 0.89.0 the helper starts of `gate_hold.py` and `pusher.py` go through it too, and none of their `bash -c` texts is built from a value. Since 0.91.0 the rows of `supervisor.py` use it too, and none of its `bash -c` texts is built from a value. Every fleetd module that needs fleetd's environment plus names of its own asks `helper.environ_with` or builds it as before; a static test (`fleetd/tests/test_helper_env_static.py`) holds the count of whole-environment copies outside `helper.py` and `worker_env.py` in a file that only shrinks; since 0.119.0 the count is zero.

**Script root, since 0.87.0; complete for the pipeline's files since 0.101.0 (a layout step, not a protection).** With `FLEET_SCRIPT_ROOT` set, the lookups of the script folder and of the dispatch table answer only inside the folder it names, every helper fleetd starts, except the shared-scripts check (`lib_sync.check`), is told that folder through `CLAUDE_SKILLS_LIB`, and fleet-controller's own scripts read the pipeline's files there. This narrows class S for those sites to one folder; it does not close it, because the folder is writable by a worker while both sides are one Linux user. **What "complete" means: the pipeline's files only.** With the setting set, every ticket-auto-pipeline file that control (fleetd, the helpers it starts, and fleet-controller's own scripts) looks up by name is read from the root and from no other folder. Not covered, with the phase that owns each: fleetd's own install folder and `bin/fleetd-start.sh`'s resolver (Phase 6); the tools found through `PATH` (`bash`, `jq`, `git`, `gh`, `python3`, `curl`; Phase 6); `BASH_ENV` and `ENV` in a helper's environment (Phase 6, with the helper environment narrowing); Claude Code hooks; the synced home folder `~/.claude/skills`, which workers still run; and fleetd running the shared-scripts sync into that home folder, which stops when workers are a second Linux user. By name:

- **Closed in 0.101.0.** (1) An operator script builds the root (`bin/fleet-script-root-build.sh`; never run automatically). Open question for the owner, Phase 6: which identity builds the root in a managed deployment (at image build, or the root stage of the container start, from the pinned plugin version). A worker user and an operator's shell that runs as it must not build it or hold the setting. (2) fleetd refuses a root that lacks a file control looks up by name (`SCRIPT_ROOT_INCOMPLETE`; one list, `fleetd/script_root_files.txt`, plus the dispatch table's scripts and the configured board drivers). (3) The agent files, the detect-resume script and the Playwright server definition, which fleetd read from the install record, are read from the root. (4) A drain run from the root no longer looks for `fleet-notify.sh` in the home plugin folder or the install record (it looks nowhere; no dead-letter Slack notice from that drain), `pipeline-postmortem.sh` run from the root reads its lib files and issue template from the root, and `fence-check.sh` and `spawn-helper.sh` run from the root no longer source fleet-controller's `fleet-config.sh` from beside the root or from the home folder (they source nothing; the one path rule they took from it is in line). (5) The "incomplete" notice and the env check's `warn` row are gone; `fleetd/tests/test_script_root_hermetic.py` is the proof on the set side (fleet-controller with no pipeline beside it, a built root, a tripwire home folder) and the frozen unset fixtures on the other. (6) A warn-only check of the root's owner, mode and place (`script_root.script_root_trust_problem`); it refuses nothing. (7) The build refuses a source below the `ticket-auto-pipeline` line of `requires.tsv` and a copy that is not whole, and writes `pipeline-version` last, after the copy was found whole; fleetd refuses a root without it or below the minimum, every root when `requires.tsv` names no readable minimum, a dispatch table that is not valid JSON or has no list of steps, and a board driver name that is not a plain name. `scripts/tests/test-script-root-path-rule.sh` holds the in-line path rule of `fence-check.sh` and `spawn-helper.sh` equal to `fleet-config.sh`.
- **Still open, by owner.** Phase 6 (second Linux user): fleetd's own install folder and `fleetd-start.sh`'s resolver; `PATH` tools; `BASH_ENV`/`ENV` in helper environments; making the root a folder a worker cannot write; ending fleetd's shared-scripts sync into the worker's home folder. Not owned by a phase yet: nothing compares the root with the installed pipeline (only with the minimum in `requires.tsv`); `control_state._requires_states` reads the install record; the `${CLAUDE_SKILLS_LIB:-…}` defaults in root-run pipeline scripts (fleetd sets the name for its helpers); the optional `~/.claude/skills/config/test-users.json` that `notes-parse.sh` and `verify-readiness.sh` read; the home or install-record fallbacks left in `planned-ticket-check.sh`, `plan-review.sh` and `create.sh` after the copy beside them; state and configuration that stay under the home folder by design (the post-mortem's state base, `~/.claude/state/ticket-flow`, the guidance store, `~/.gitnexus`, `prescan-run-repo.sh` reading `~/.claude/CLAUDE.md`); the trust walk skipping a folder it cannot read; parts of the files list held by no test. The hermetic test does not cover a worker spawn, a whole ticket, the drivers against a tracker, the post-mortem, the env check or the shared-scripts check.
- **Closed in 0.100.0: fleet-controller's own scripts read the pipeline's files from the root.** They are not in the root; fleetd runs them from its install folder (`fleet-detect.sh`, `fleet-dispatch.sh`, `fleet-reconcile.sh`, `fleet-feedback.sh`, `fleet-notify.sh`, `run-score-export.sh`). Each of their lookups of a pipeline file tests `FLEET_SCRIPT_ROOT` itself and, when it is set, reads `<root>/lib` (or `<root>/ticket-flow`, `<root>/ticket-create`) and nothing else; a missing file is one stderr line that names it and the lookup's own "not found" branch (`fleet_script_root_lib`, `lib/fleet-config.sh`; `control-git.sh` included, so dispatch refuses with `CONTROL_GIT_UNAVAILABLE` and never runs git from another copy). Per helper, with the real scripts (`fleetd/tests/test_script_root_supervisor.py`): every pipeline file a helper read from the home folder is read from the root with the setting set, and `HOME_READERS` is empty. With the setting unset every lookup reads what it read before (`lib/tests/test-fleet-script-root-unset.sh`, a frozen table). By design `fleet-env-check.sh` (at start) and `lib-sync-check.sh` (each cycle) read the home folder and the install record, and a worker never gets the setting (`worker_env._NEVER_INHERITED`) and runs the home copy.
- **The event vocabulary is the root's copy** (ticket-auto-pipeline 0.201.0). `events.sh`, the two board drivers, `linear-labels.sh` and `ticket-preamble.sh` look for `ticket-flow/workflow.json` beside their own lib folder (`<lib>/../ticket-flow/`) before the home folder, and a copy that runs from the root (its own folder is `<root>/lib`, by physical path) reads nothing else: a missing file is an error that names the file and the setting, or at three sites a quieter stop (the pipeline CHANGELOG lists each). So the `emit_event` of a root-run script and `flow.sh` read one file. Before 0.201.0 `emit_event` read the home copy, which could disagree with the root's. Seen at the verify-retry event with the real scripts (`test_script_root_supervisor.py`, `TwoCopiesOfTheVocabulary`). The same version makes `gate-check.sh`, `flow-run.sh`, `ticket-preamble.sh` (its config check script), `pipeline-finalize.sh` (the post-mortem and the drain) and `outbox-drain.sh` (its lib folder, which must hold `board-drivers/`) take the root's copy or nothing when they run from the root (`FLOW_RUN_FLOW_SH` still wins in `flow-run.sh`). A copy run from any other folder ignores the setting: a fleetd worker inherits it and runs the home copy, which reads the home folder as before, so the root's and the home folder's `workflow.json` are two files that can differ, each read by the scripts beside it. Since 0.203.0 a drain run from the root looks for fleet-controller's `fleet-notify.sh` nowhere. Before 0.100.0 a fleet-controller script that sources a pipeline file from outside the root (the item above) runs that file's lookups from where it was read.
- `pipeline-postmortem.sh` run from the root reads the root only since ticket-auto-pipeline 0.203.0; its state folder is still under the home folder.
- A `lib_dir` a caller hands a site in code wins over the root (tests do this; no production caller does).
- The folder is writable by a worker while both sides are one Linux user. fleetd refuses a root that is reached through a symbolic link at start; it does not watch the folder afterwards.

It is a layout step. It becomes a protection only when workers are a second Linux user and the folder is one they cannot write.

`fleetd/tests/test_helper_env_static.py` counts the whole-environment copies in every fleetd module outside `helper.py` and `worker_env.py` (`fixtures/helper-env/whole-env-baseline.tsv`). The last 14 copies, in 7 modules, moved to `helper.environ_with` in 0.119.0: the file has no line left and gets none again.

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

### Helper environment: what the second user needs

**Built in 0.119.0 (two-user-split P5), off by default.** `FLEET_HELPER_ENV_MODE` is `inherit` (default: today's environment, the same object, nothing dropped) or `narrow`. A two-user deployment file, or a bad one, forces `narrow` whatever the setting says (`helper.use_deployment`, before the first helper starts). The narrowing is at the one call point (`helper.run_helper`, `run_helper_group`), so it reaches every helper, whatever environment the call site built (`worker_env.narrow_helper_env`). In `narrow` a helper gets:

- `PATH`: the deployment file's `control_path`; with one user, or with no such key, `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`. `HOME`: with two users the home of fleetd's own user from the user database, else fleetd's own.
- The base and proxy names; the names in `features.json` and `worker_env_settings.txt`; four plain names control's scripts read (`FLEET_WORKER_EXCHANGE_DIR`, `FLEET_SCRIPT_ROOT`, `FLEET_CONTROL_FACTS_DIR`, `ANTHROPIC_MODEL`, a label).
- The credential groups of its row in `helpers.tsv` and no others, and the names of the row's `extra_names`.
- `CLAUDE_SKILLS_LIB`, set by fleetd (the script root's `lib` when there is one).
- For one row each, a name `inherit` never sets: `ticket-preamble` gets `FLEET_HELPER_CLAUDE`, the absolute path of the `claude` whose version `META|version` records (with one user the one on fleetd's own `PATH`, else `CLAUDE_BIN` when that is the absolute path of a program, not a name or a command line; with two users only the one on `control_path`, never `CLAUDE_BIN`, which is the worker's program and may be a file the worker can replace), and `fleet-env-check` gets `FLEET_HELPER_NARROWED` (`1`, with two users `two-user`), so its opt-in live probe, which needs a model login, is skipped with a line. With `two-user` its worker-environment preflight also leaves `claude --version` out, for the same reason: control looks whether the worker's `claude` is there and never runs it (0.120.0). A pipeline before 0.213.2 does not read the first; the version is then empty when `claude` is not on the fixed `PATH`, and nothing else changes, so `requires.tsv` is not raised.

Never, from any list: the worker never-list, `LD_*`, `PYTHON*`, `BASH_ENV`, `ENV` and the other loader names, `GIT_*`, `GH_CONFIG_DIR`, `XDG_CONFIG_HOME`. A row's own group wins over the never-list for exactly the names the group holds (the notifier's token in `slack`, gh's settings folder in `github`), and never for a loader name. The worker groups `model`, `telemetry`, `verify` and `toolchain` are given to no helper. A helper id with no row gets no credential. An environment that cannot be built stops the helper (`HelperEnvError`, an `OSError`); it is never started with the whole one. One name is always set: `PYTHONSAFEPATH=1`. Helper scripts run `python3 -c` in a project folder a worker can write, and without it Python puts that folder first on its import path, so a planted `json.py` ran as control (found by the split image's level 4 check). Python before 3.11 ignores the name: the split image has 3.11 or later.

**What the trace found** (every row, by reading each script and everything it loads or runs; no row is `untraced` any more):

| Group | Names | Helper rows |
|---|---|---|
| `tracker` | tracker key and team | `ticket-preamble`, `pipeline-finalize`, `detect-resume`, `gate-check`, `fleet-env-check`, `fleet-notify` (the regression-risk comment), `fleet-detect`, `fleet-reconcile`, `fleet-dispatch`, `merge-poll` (its `merge-observed` transition drains the outbox), `flow-run`, `flow-needs-info`, `needs-info-clear`, `tracker-read`, `tracker-comment`, `board-driver`, `directive-fetch` |
| `github` | GitHub tokens, host and settings folder names | `gh`, `pr-verify`, `router-step`, `merge-poll`, `pipeline-finalize`, `detect-resume`, `fleet-env-check`, `fleet-detect` (the epic pull request), `fleet-dispatch`, `prescan-run`, `gitnexus-refresh` |
| `slack` | bot token and channel | `fleet-notify`, `fleet-detect`, `fleet-reconcile`, `fleet-dispatch`, `fleet-env-check` |
| `slack-channel` | channel name only | `ticket-preamble` |
| `score-export` | Langfuse key pair | `run-score-export` |
| `ssh-agent` | the agent socket, for git over ssh | `fleet-dispatch`, `prescan-run`, `gitnexus-refresh` |
| `verify-login` | the UAT test password, so the scrubber can remove it | `playwright-scrub`, `router-step` |
| `worker-command` | `CLAUDE_BIN`, `CLAUDE_CMD`, to look for the program | `fleet-env-check` |

**A name a helper needs and does not get is visible.** In `narrow` fleetd prints one stderr line per helper id with the names it dropped and the rule, again only for a new name; once, the tools missing on the fixed `PATH` (`gitnexus` is looked for under `GITNEXUS_BIN` when that is set; give it an absolute path); and with `FLEET_CONTROL_STATE_DIR` set `helper-env-report.json` has `mode: narrow` and a `dropped` list per helper. In `inherit` the same file's `would_drop` says what `narrow` would remove. Names and rules, never a value. The self-check item `helper-env` fails in a two-user deployment unless the mode is `narrow`, the table is readable, every row names known groups and the file gives `control_path`.

Still open, with the narrowing on:

- The list of settings includes names that choose a program or script a helper runs (`FLOW_SH`, `GITNEXUS_BIN`, `OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE` and others). Only who sets fleetd's own environment decides them.
- `linear-api.sh` looks for `LINEAR_API_KEY` in a `.env` file in the working folder and the two above it when its environment has none, and `playwright-scrub.sh` reads the test password from `CLAUDE.md`: a narrowed environment does not stop a helper that reads a file (Phase 7, file ownership).
- A drain inside `pipeline-finalize`, `gate-check` or `flow-run` has no notifier token, so its own dead-letter notice is a log line only; fleetd's pusher still sends its notice.
- `git` in a helper has no `GIT_*` identity or ssh command from the environment: the control user's own git settings must hold them. The `github` and `ssh-agent` groups of `prescan-run`, `fleet-dispatch` and `gitnexus-refresh` go when slice P6 moves the remaining network git out of control.
- `fleet-env-check` runs with the narrowed environment too, so its worker rows describe that one; a worker command that is only in a home folder is "missing" and stops the start (give `CLAUDE_BIN` an absolute path).
- `narrow` has not run in a live deployment.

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
| `facts.read_pr_gh` (`pr-verify` row; `FLEET_CONTROL_FACTS` only, fleet 0.109.0) | `gh pr view --repo=<r>`, run in fleetd's own folder, not a worker repository; the repository name comes from the log |

### The read-only wrapper and the one legacy entry point (0.99.0, with ticket-auto-pipeline 0.202.0)

Two names in `ticket-auto-pipeline/lib/control-git.sh` now carry every git call of a control-run script. **With one Linux user neither is a protection.** They are a seam, and a list of what is left.

**`control_git <repo> <command> ...`** is for reading. It allows only these forms: `rev-parse` (with `--verify`, `-q`/`--quiet`, `--abbrev-ref`, `--git-dir`, `--git-common-dir`, `--show-toplevel`, `--is-bare-repository`, `--is-inside-work-tree`), `rev-list --count <range>`, `merge-base [--is-ancestor] <a> <b>`, `cat-file -e|-t <object>`, `check-ref-format --branch <name>`, `remote get-url <remote>`, `config --get <name>`, `ls-files [--others] [--ignored] [--exclude-standard] [-- <path>...]`, `diff --name-only|--quiet [--cached] [--no-renames] [<a> <b>|<a>..<b>|<a>...<b>] [-- <path>...]`, `status --porcelain [--ignored] [--untracked-files=no] [-- <path>...]`. Each command is held to these exact forms, found by a census of the callers: any other option is refused (one that writes a file, one that starts a program, one a later git adds), and so is a word from data that starts with `-`. An option word is compared whole with the list. A refusal is one stderr line and exit 126, and git is not started. It sets no mode and has no switch.

What it covers: a wrapped read runs no hook (`core.hooksPath`), no file-monitor program (`core.fsmonitor`), no pager, no external diff or textconv program, and ignores replace refs. `status` and a working-tree `diff` run against a private copy of the index and never write the repository's (below). It never prompts, does not fetch a missing object in a partial clone (git 2.45 and newer), and ignores an inherited `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_NAMESPACE`, `GIT_ATTR_SOURCE`, `GIT_CONFIG`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>`, `GIT_CONFIG_VALUE_<n>`, `GIT_EXTERNAL_DIFF`, `GIT_SSH`, `GIT_SSH_COMMAND` and `GIT_PROXY_COMMAND` (no control-run caller sets one; `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM` and the `GIT_TRACE` names are kept as the operator's own). Each call runs under `timeout` with a fixed 120 seconds where the host has that program: a call stopped there is exit 125, "not read" (an included settings file that never answers would otherwise hold a read for ever).

**Working-tree reads and the repository's own programs.** `status` and a `diff` that is not `--cached` and has no `--` after its two commits (or its `A..B` / `A...B`) compare working files with the index. The callers' dirty checks (`status --porcelain`, `diff --quiet -- <path>`) have no form that answers without reading the working tree, so they stay such reads. `ls-files -m` and every `ls-files` flag outside `--others --ignored --exclude-standard` are off the list (exit 126). For that git runs the clean or process filter a file's attributes name, and the repository's own settings name the program; no option switches filters off without changing the answer. Before such a call the wrapper reads `filter.*.clean` and `filter.*.process` with their scope (included files too). One defined in the repository's own settings (scope `local` or `worktree`) refuses the call: one stderr line that names the setting and never its value, **exit 125**, the working tree is not read. A settings read that fails in a repository refuses too (git older than 2.26). `status` and a working-tree `diff` also run with `--ignore-submodules=dirty`, because git starts a second git inside each submodule under the submodule's own settings: a submodule at another commit is still reported, changed or new files inside one are not.

**The index.** To answer exactly, git re-hashes a tracked file whose timestamp moved, and a plain call then stores the new timestamps in the repository's index file. A wrapped working-tree read copies the index (found with `rev-parse --git-path index`; mode 0600 in a new 0700 folder under `${TMPDIR:-/tmp}`), runs with `GIT_INDEX_FILE` on the copy and removes it, also on failure. The answer and stderr are plain git's for a touched file, one rewritten with the same bytes, a CRLF file under `core.autocrlf`, a mode change and a real change, in a repository, a linked worktree, an empty repository and a path with spaces (section G of the test); the repository's index keeps its bytes, and a read-only `.git` folder still gets the right answer. A split index is read through its shared file and not written (`core.splitIndex=false` for the call); git sets the shared file's timestamp on every read, plain or wrapped. A copy that cannot be made is exit 125. Cost: three git processes and one file copy per working-tree read. Measured on one laptop, 20 calls each: `status` on a repository with 50,000 files and a 6.4 MB index 41 ms plain and 47 ms wrapped; `diff --quiet -- .` there 14 ms and 22 ms; `status` on a one-file repository 0.9 ms and 8.5 ms; `rev-parse HEAD` 0.7 ms and 1.6 ms. With every one of the 50,000 timestamps moved a wrapped `status` took 152 ms on every call, where plain git pays that once and then 35 ms. Debt that follows: the repository's index is never refreshed by control, so a file whose timestamp moved is hashed on every wrapped read (and a clean filter of the operator's global settings runs each time) until a plain git command, a worker's for example, refreshes it.

Measured with every program planted in the repository's own settings (`lib/tests/test-control-git.sh`, section F), through the wrapper, for the forms the callers use:

| Program a setting names | Runs through `control_git`? |
|---|---|
| `filter.<n>.clean`, `filter.<n>.process` | No. Ran on `status`, working-tree `diff` and `ls-files -m` before this check; the first two are now refused with 125 for such a repository, the third is off the list. Planted as a marker-writing program of both kinds through the wrapper and through `prescan-check.sh`, `gitnexus-refresh.sh` and `openspec-tracking-check.sh`. |
| `filter.<n>.smudge`, `merge.<n>.driver`, `diff.<n>.command`, `diff.<n>.textconv` | No. No allowed form runs them (`--no-ext-diff --no-textconv`), so they do not refuse a read. Planted together and one at a time, with plain git shown to run the smudge and diff programs. |
| `core.fsmonitor`, hooks (`core.hooksPath`), `core.pager`, `diff.external` | No. Switched off by the wrapper's fixed settings. |
| `core.editor`, `core.sshCommand`, `core.askPass`, `credential.helper`, `gpg.program`, `core.alternateRefsCommand`, `uploadpack.packObjectsHook` | No. No allowed form edits, signs, or goes to the network. |
| A filter in a submodule's own settings | No. The second git is not started. |
| `include.path` | Not a program; a file it names is read as settings, and a filter it defines counts as the repository's own. |
| A filter the user's global or the system settings define | **Yes**, on purpose (the operator's own program). |

Callers on a refusal: `gitnexus-refresh.sh` leaves the index worktree alone and logs one `warn` line (as for local changes); `prescan-check.sh` reports `DIRTY=true`; `openspec-tracking-check.sh` reports `partial` (or `untracked` with no tracked file), which is a warning there, never a pass.

What it does not cover:

- **The repository's own configuration still applies**, and a worker writes it. The remote URL that `remote get-url` and `config --get remote.origin.url` print, `url.*.insteadOf`, `core.worktree`, `include.path`, `extensions.*` and every setting not named above are read as the worker left them. Owner: Phase 9 (control passes URLs from its own data) and Phase 13.
- **The user's global git configuration is kept**, on purpose: credentials helpers and `safe.directory` entries stay the operator's. The wrapper passes no `safe.directory`; a repository of another owner is refused by git as before, which is what the two-user phase needs.
- **The answer is still worker-written content.** A ref, a branch name, a file list or a clean status is whatever the worker's repository says (class R).
- **A host with no `timeout` program has no time limit**, and the limit is fixed: an honest read that takes over 120 seconds is "not read".
- **The check and the command are two processes.** A worker that writes the settings file between them is not stopped (same Linux user today). Owner: the two-user phase.
- **A filter the operator's own global settings name** (git-lfs, for example) still runs, on file content a worker wrote.
- **The static test reads lines, not bash.** git started through a variable, an array, `eval` or a `bash -c` string is not seen.

**`control_git_legacy <git arguments>`** is the one name for the write and network git that control still runs in worker repositories: branch create, fetch, checkout, merge, push, worktree add and remove, the plan commit, the index fetch. It is `git "$@"`: same arguments, same environment, same hooks and configuration as before. It protects nothing. Count today: **23 calls in 5 files** (`epic-branch.sh` 12, `worktree.sh` 6, `gitnexus-refresh.sh` 2, `openspec-tracking-check.sh` 2, `prescan-check.sh` 1), held in `ticket-auto-pipeline/lib/tests/fixtures/control-git/legacy-baseline.tsv`. The count may only go down: `lib/tests/test-control-git-static.sh` fails on a higher count, on a lower one until the baseline is lowered, and on any direct `git` in a control-run script. Scripts that never run as control are listed with a reason in `fixtures/control-git/not-control.tsv`.

So the plan's criterion "no control-side git outside the wrapper" is met only in this form: **no new control-side git outside the wrapper or the counted legacy entry point.** The 23 calls are open debt.

**Requirement, not built: epic branch operations leave worker repositories before the two-user phase.** Create, sync, push and the integration pull request of an epic branch are the larger part of the legacy count, and they run hooks and configuration a worker wrote, with the GitHub credential in the environment. Order of options:

1. The GitHub interface first (create a ref, merge a branch, open a pull request): no repository on disk is touched.
2. A conflict that needs a tree becomes a worker step, with the worker identity.
3. Control's own clone only if both fail, in the control zone, never a worker's.

In every option control passes URLs and repository names from control-owned data, never a remote name read from a worker repository. This needs the control GitHub identity (the second GitHub App) and the owner's answer; it is not decided here.

**`gh`.** Every `gh` call of a control-run script (`_gh` in `orchestration.py`; `facts.read_pr_gh`; `auto-merge.sh`, `merge-poll.sh`, `pr-feedback-check.sh`, `pr-evidence.sh`, `epic-branch.sh`) sets `GH_PROMPT_DISABLED=1` and `GH_PAGER=cat`. Not changed: `GH_CONFIG_DIR` and `GH_HOST` are the operator's, so `gh` reads the settings folder and the aliases of the user fleetd runs as (owner: Phase 13, with the control identity). **The repository name `gh --repo` gets is worker-written**: it comes from `remote get-url` in a worker repository or from the pipeline log (`META|pr-created`). A worker can point a merge, a pull request read or a feedback check at another repository the credential can reach. No code change here; owner: Phase 9 (the name from control-owned data) and Phase 13.

## 4. Scripts that source or evaluate worker-reachable content (S, R)

**State after ticket-auto-pipeline 0.197.0.** Every script on the control list reads worker-written text as text. "Not executed" is not "trusted": the values are still what a worker chose, and section 5 still lists every decision that rests on them. Nothing here is a protection while fleetd and its workers are one Linux user.

The trace started from the scripts `fleetd/helpers.tsv` names and followed every line that sources or runs a script by name; fleetd's start script, the sync hooks its shared-scripts check runs and the tracker config check the preamble runs were added by hand. The result is `scripts/no-eval-source-control.txt` (the control list) and `scripts/no-eval-source-baseline.tsv` (what is left, per file, with a reason). `scripts/tests/test-no-eval-source.sh` holds both: a control-list script may hold no `eval`, no source of the ticket env file, no text-built `bash -c` and no text-built `trap`, its `# trust-ok:` marks are counted, and every other count may only go down (a row that is new or higher than at `origin/main` needs an `# allow-growth: <reason>` line).

The scan reads one line of shell at a time. It does not follow a value (`c=eval; $c "$x"`), it does not count text inside a string or a heredoc body, and it does not look at other ways to run text (`xargs sh`, `find -exec`, `awk system()`, `python -c`). The test's header has the full list. The control list is kept by hand: the test checks that the helpers.tsv scripts and the hand-added ones are on it, not that it is the whole closure.

### 4a. `eval` of another script's output

| Script, function | What was evaluated | Who writes that content | Reached from control | Now |
|---|---|---|---|---|
| `router-step.sh`, post-spawn for IMPLEMENT | output of `return-completeness-check.sh` | paths and task text of the plan, which a worker writes | yes, on every implement reap | read with `kv_read`; the check has `--plain`, which leaves out a line whose value holds a line break and keeps the status and counts; a status that is not one of the check's four words is `unreadable` |
| `plan-review.sh`, `_prv_plan_paths` | output of `ticket-dir.sh plan` | plan path, from the pipeline log and the ticket folder | yes, at STEP_2_2 | read with `kv_read`; `resolve_plan_artifact --plain`. A plan whose path holds a line break is still reviewed (a fixed sentence in place of the path, one `PLAN_PATH_NOT_ONE_LINE` warning) |
| `plan-binding.sh`, `_pb_resolve_one` | output of `resolve_plan_artifact` | the same | yes, through `gate-check.sh` and `detect-resume.sh` | read with `kv_read` |
| `prescan-run.sh`, gate | the status line of `prescan-check.sh` | prescan marker files under the tickets root | yes, before the first dispatch | read with `kv_read`; a status that is not one plain word is "unknown" and nothing is spawned |
| `complexity-score.sh`, `blast` | output of `get_blast_radius_override` | `notes.md` | the file is loaded by control (`summary`); `blast` itself is run by the appraise agent | read with `kv_read`; `get_blast_radius_override --plain` |
| `corrections-parse.sh`, `get_corrections_by_source` and `collect_corrections_by_source` | their own `CORRECTION_<n>_*` lines | `notes.md` | the file is loaded by control (post-mortem, guidance store); the two functions are run by agents | arrays inside the file; `get_corrections_records` for a caller that reads; the printed lines are unchanged |
| `retro.sh` | output of `get_corrections_by_source` | `notes.md` | no: a person runs it | reads `get_corrections_records` |
| `seed-run.sh` (two), `fleet-dispatch.sh` (one) | the shell's own saved traps and saved options | the script itself | yes | left, marked `# trust-ok:` |
| `gate-reconcile-prep.sh`, `gate-reconcile-finish.sh`, `remediation-check.sh`, `prescan-run-repo.sh`, `ticket-audit-exec.sh` (two), `ai-context-prep.sh`, `verify-env-up.sh` | output of the resolver, the prescan check, their own parser, the corrections, the worktree exports | a worker | no: an agent runs each inside its own worker | left, in the baseline as `worker-only` |

### 4b. `source` of the ticket env file

The preamble writes the env file into the scratch folder; a worker can write it.

| Script | Reached from control | Now |
|---|---|---|
| `gate-check.sh`, implement mode (the log's name) | yes | `ticket_env_read`, names `TAP_LOG` and `LOG_FILE` |
| `verify-carry.sh` | yes, inside `router-step.sh` post-spawn for VERIFY | `ticket_env_read`, names `REPOS_ROOT`, `WIKI_ROOT`, `TICKET_ID`, `TAP_LOG` |
| `auto-merge.sh` | by the manual router; fleetd has its own reader (`orchestration.gather_merge_inputs`) | `ticket_env_read`, the nine names in `_AM_ENV_NAMES` |
| `ticket-env.sh` | no: it is what a worker sources to read its own file | left |
| `operator-root.sh` | no: a person at a terminal (`approve.sh`, `reject.sh`, `regression-ack.sh`) | left |
| `regression-risk.sh` (the `check` command), `gate-reconcile-prep.sh`, `gate-reconcile-finish.sh`, `verify-ac-tags.sh` (two), `ai-context-prep.sh`, `pre-fix-fails.sh` | no: an agent runs each | left, `worker-only` |

`ticket_env_read` and fleetd's `phase_dispatch._parse_env_file` are one grammar in two languages: a line counts only in the shape `export NAME="value"`, and nothing in the file runs. `ticket-auto-pipeline/lib/tests/fixtures/env-file-cases.tsv` is run against both. One difference is left: the bash reader matches bytes, so it reads a value that is not valid UTF-8 as `source` did, in every locale; `_parse_env_file` reads the file as UTF-8 text and raises on such a file.

### 4c. `bash -c` with text built from values

| Script | Now |
|---|---|
| `pipeline-finalize.sh` (three), `ticket-preamble.sh` (two), `run-identity.sh` (one) | the library path and the ticket id are arguments, not text; `$0` is `bash`, as it was. Run old against new with a recording library over 13 folder names and 15 ticket ids: the same call, arguments, output and exit code for every value without a single quote; with one, the old text failed or ran the rest of the value |
| `pre-fix-fails.sh`, `verify-ac-tags.sh` | left: they run the project's configured test command inside a worker |
| `scripts/run-tests.sh` | left: a maintainer tool that runs the Makefile's test commands |

### 4d. Still open

| Site | What is read as code |
|---|---|
| every `source "$path"` and `bash "$path"` of a named script (the `lib-lookup` rows of the baseline, also in control-list scripts) | a script found in one of several folders: the synced folder in the user's home, the plugin cache, a checkout. Whoever can write the folder chooses the code. Class S; closed only when workers are a second user |
| `outcome-label-check.sh`, `planned-feedback-write.sh` | `manifest-write.sh`, `confidence.sh` from the shared script folder |
| `phase_dispatch.resolve_ticket_complexity` | `notes-parse.sh`, sourced, over `notes.md` (the file's text is parsed, not run) |
| `preamble.run_preamble` | values of fields in project settings files |
| a worker-written value that is read as text | it is not run, and it still decides: see section 5 |

## 5. Worker-written inputs that decide (R)

| Decision | Input | Reader | Owning phase |
|---|---|---|---|
| Phase done or failed | `META\|phase-result`, terminal lines, gate-stop lines in the pipeline log | `phase_dispatch.classify_phase` | 10. Not moved by Phase 9: workers write correct gate-stop lines too, so a rule on fleetd's notes alone would miss them (`control-recorded-facts.md`, slice 7). Since fleet 0.115.3, with the flag on or off, STEP_4_6 is classified only on the record `router-step.sh post-spawn` wrote at this reap |
| Next step | the same log, loop counters counted from it | `phase_dispatch.next_step`, `evaluate_loop` | 9 for two counters; 10 for the rest. With `FLEET_CONTROL_FACTS` on (fleet 0.107.0) `ITERATION` and `PR_FEEDBACK_CYCLE` are the larger of the log's count and the count of fleetd's `fleetd-line` notes, so a deleted line cannot reopen a loop. The verify and reconcile counters are read from the log as before |
| Resume position when the store has none | the log | `adopt_position_via_detect_resume` | 9, moved with the flag on (fleet 0.108.0, pipeline 0.206.0): an adopted position past the gate is lowered to the step of the epoch's last `phase-spawn` record, or `STEP_3` (`facts.lower_adopted`); `detect-resume.sh` routes past the gate only when `CONTROL_POSITION` is past it. Off: as before |
| Merge or not | mode, Merge Policy and integration branch from the env file; class from `notes.md`; outcome, pull request number and ticket branch from the log; repository from `META\|pr-created` | `orchestration.gather_merge_inputs`, `decide_merge` | 9; 13 for the repository. **A worker chooses the repository and the pull request number**. With the flag on (fleet 0.107.0) the review route is the last `pr-review` terminal fleetd recorded as a note, and a forged `done\|OK` line in the log is never enough. With `FLEET_CONTROL_FACTS` on (fleet 0.111.0, pipeline 0.208.0) each input is also the stricter of fleetd's record, the ticket branch is the control `branch` record, and a pull request is merged only when fleetd verified it itself against that record (`control-recorded-facts.md`, "The merge rule and the merge observation"); the number and repository are still found in the log. A worker that names another pull request makes the merge wait; since 0.111.1 the merge also checks the base branch, the repository (no fork) and that a merged pull request merged in this epoch. A worker still chooses the repository the log names, which fleetd then reads against its own branch record (`control-recorded-facts.md`, "Known limits of slice 5"). Off: as before |
| Which pull request is asked for feedback | the pull request number in the log | `router-step.sh pr-feedback-check` | 9; 13. **A worker chooses the pull request number**. With `FLEET_CONTROL_FACTS` on a pull request outside fleetd's verified set is not read (`NEXT=UNAVAILABLE`; fleetd falls back to `STEP_5`) |
| Plan review verdict | the reviewer's return text (from the worker output capture) and its result file | `plan-review.sh done` | not moved by Phase 9. The verdict is the reviewer's judgement, a worker claim that control cannot record for it; the control-side review verdict (a follow-up after programme acceptance, plan section 7, R-AUTO) |
| Whether a plan review runs | class in `notes.md`, the write-once mark in the log | `plan-review.sh prepare`, `state` | 10. Not moved by Phase 9: `plan-review.sh` does not read the facts file |
| Policy approval at the gate | mode from the log, class and open questions from `notes.md` | `gate-check.sh` | 9; enforced in 10. With the flag on (pipeline 0.206.0 to 0.210.0) the mode is the stricter of the log and `CONTROL_MODE`, the class is `complex` when `CONTROL_CLASS` says so, an open question no person released holds (`CONTROL_OPEN_UNRELEASED`), and fleetd takes its own rule over its facts (`Recorder.gate`): a pass where its rule needs a person and the manifest shows none is a hold (`mismatch`). A looser line or class in a watched bracket is a bounded pause (row below). A worker that never writes its question is never held (R-AUTO). Off: as before |
| Text given to the EXEC worker on a revise | a file under `logs/` that `plan-review.sh` wrote from the reviewer's findings | `spawn_phase(…, instructions=)` | 10. Not moved by Phase 9 |
| Where all per-ticket state is | the anchor `$REPOS_ROOT/.ticket-auto/log-dir` | `fleetd/log_dir.py` | 7 (the control directory set in every managed deployment) |
| Approval itself | the ticket manifest under `$REPOS_ROOT`, a file a worker can write | `gate-check.sh`, `gate_hold._manifest_confirms_gate_pass` | 9 (first ledger writer); enforced in 10. With the flag on: `approve.sh` records a person's approval as a ledger decision (`terminal_decision.py plan-approval`) when `control-facts.on` is live, else fleetd writes an `approval-observed` note, which counts as today's manifest check; fleetd writes a policy record for each policy approval; the implement gate needs `CONTROL_APPROVAL` and refuses a policy approval for another plan version (`CONTROL_APPROVAL_CONTENT_ID`, pipeline 0.209.0); the gate-hold shortcut `_manifest_confirms_gate_pass` is not used. The manifest is still read, so a worker that writes it is as strong as today, never stronger. Off: as before |
| Supersede check | manifest stage `Canceled`, stop pins in the state dir | `Supervisor._record_stale_reason` | 10. Not moved by Phase 9 |
| What a ledger decision is bound to (`FLEET_CONTROL_FACTS` on only, fleet 0.105.0) | the plan files and `notes.md`, read once each through `worker_file`; the worker can change them after the read | `content_id.compute`, called by fleetd's policy and `phase-spawn` records (`facts.py`), `terminal_decision.py` (`plan-approval`, `plan-rejection`, `directive-change`) and `decisions.create_request` and `record_decision` | 9 built; enforced in 10. A plan rewritten after a policy record gets a fresh policy record at the next boundary, not a hold |
| Which open question a decision answers (`FLEET_CONTROL_FACTS` on only, fleet 0.112.0) | the `- [needs-human]` bullets the worker wrote in `notes.md`; a question the worker never writes is never asked | `facts.read_questions`, `content_id.open_questions`, `terminal_decision.py questions` | 9 built. A question fleetd has seen stays open until a person's decision releases it, so deleting or rewording the bullet releases nothing. A question that was never written is the residual R-AUTO (plan section 7) |
| Control-hold pause (`FLEET_CONTROL_FACTS` on only, fleet 0.113.0) | gate and mode lines in a watched bracket of the pipeline log, the `## Complexity` value in `notes.md`, the head and base GitHub reports for a pull request the log names | `brackets.candidates`, `Supervisor._facts_bracket_check`, `control_hold.ControlHolds.record` | 9. A worker can only cause a bounded pause (at most 5 per ticket and code an hour, each at most twice `FLEET_CONTROL_HOLD_PAUSE_SECS`); it cannot loosen a fact or end a pause early except by editing the hold file before a restart (`control-recorded-facts.md`, "The control hold and contradictions") |
| Directive hold (`FLEET_CONTROL_FACTS` on only, fleet 0.115.0) | the epic's `## Branch Directive` in the tracker (workers hold the tracker key), fetched by `directive-fetch.sh` from the synced lib; at an epic's first sight, the epic manifest under `$REPOS_ROOT` | `facts.Recorder._record_directive`, `Supervisor._control_hold_directive_step` | 9. A looser change holds the epic's children until a person confirms it; a tightening or a put-back takes effect at once, so a worker can end a hold by putting the old text back. A worker that edits the manifest before fleetd's first fetch, or replaces `directive-fetch.sh`, gets a looser directive accepted, never one looser than the flag-off path (`control-recorded-facts.md`, "The directive hold and the confirm (slice 6b)") |
| Confirm command (not agent-callable; guards against accidents only) | the person's typed token at `bin/fleet-directive-confirm.sh` (`terminal_decision.py directive-change`); the epic's notes in the ledger and the held children in `control-holds.json`, both files a worker can write | `terminal_decision._directive_change`, `Recorder.directive_decisions` | 10 (operator list), 11 and 12 (the interface). The check is `terminal_check`: the three agent names unset and `/dev/tty` a terminal. A process with its own pseudo-terminal and the names unset passes, as with `approve.sh`. fleetd counts only a terminal-channel decision of the episode shown |
| A `directive-effective` note with `how: confirmed` | the ledger, a file a worker can write | `facts.directive_apply` at the rebuild | 10. The note is believed at the next start without a check that its `decision_seq` names a decision that exists and counts. The same trust class as every other note (`assurance: cooperative`) |
| UAT policy, Merge Policy and integration branch in bash (`FLEET_CONTROL_FACTS` on only, pipeline 0.212.0) | `CONTROL_DIRECTIVE_STATE`, `CONTROL_MERGE_POLICY`, `CONTROL_UAT_POLICY`, `CONTROL_INTEGRATION_BRANCH`, `CONTROL_DIRECTIVE_CONFIRMED`, `CONTROL_DIRECTIVE_EPIC` in the ticket's facts file, which a worker can write | `branch-resolve.sh` (`_branch_cf_uat`, `_branch_cf_merge`, `_branch_cf_branch_ok`: `branch_cf_uat_policy`, `resolve_uat_policy`, `uat_decide_trigger --ticket`, `resolve_branch_context`, `resolve_merge_policy`, `merge_blocked_reason`, and through it `auto-merge.sh`), `pr-review-transition.sh`, `uat-policy-guard.sh` | 9; enforced in 10. A worker that writes `CONTROL_DIRECTIVE_CONFIRMED=1` (with matching values) loosens all of them. The same trust class as `CONTROL_PRS`. fleetd's own merge reads its index, not the file |
| Phase verdict, plan review verdict, inspector input, cost event, exit record text | the worker output capture `<state dir>/<tid>[-<phase>]-gen<N>.json` (or `.ndjson`): the worker's own standard output, through a file descriptor fleetd opened. In the split layout the file is in the control directory, but its content is still the worker's. Read through the hardened reader (`worker_file.read_capture_text_path`: no link at the name, a regular file, the last 8 MiB, or one JSON line up to 64 MiB) | `phase_dispatch.worker_return_text` (handed to `router-step.sh post-spawn`, which writes `META\|phase-result`; to `plan-review.sh done`; to `inspector-done`), `worker_cost_usd` (the `cost` event in `runs.jsonl`), `supervisor._worker_exit_diagnostic_tail` (the exit line's text) | 7 for the file (the spawner holds the worker's output, and no other ticket's worker can write it). The verdict text stays a worker claim after Phase 7: the control-side review verdict (follow-up, plan section 7, R-AUTO). Not moved by Phase 9 |
| What is dispatched, in which order, and when an epic is complete | the epic manifest `$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json` (`dispatch`, `children`, `stage`, the directive fields) and the initiative's ticket manifests and index (`initiatives/<init>/tickets/<tid>/planner/manifest.json`, `initiatives/_index/<tid>.initiative`; `blocked_by`), written by the planner and by `flow.sh`, both worker-side | `fleet-dispatch.sh` (`fleet_local_epics`, the `blocked_by` resolution), `detect_initiative_dispatch`, `detect_epic_branch_ready`, `detect_stalled_approved_children`, the epic cleanup sweep, through `manifest-read.sh`; `facts.read_epic_manifest` (hardened, 64 KiB, flag on only) | 7 for the files (planner and workers run as the worker user); 10 for the epic and its blockers, read from control's tracker snapshot (AC 10.10). Phase 9 moved only the directive fields, and only after the first good tracker fetch (row above). A worker that edits `dispatch`, `children` or `blocked_by` changes what fleetd dispatches |

The owning phase is the phase of the programme that replaces the input with a fact control records itself, or that enforces the decision. A row marked in bold is one where a worker chooses which repository or pull request control acts on with its own credential: reading the value as text does not close it, only a name taken from control-owned data does (Phase 9, and the control identity of Phase 13).

Every row that names `FLEET_CONTROL_FACTS` holds only with the setting on; it is `false` by default, and with it off every decision of this table rests on the worker-written input as before. Phase 9 (control-recorded-facts, fleet-controller 0.104.0 to 0.115.3, ticket-auto-pipeline 0.205.0 to 0.212.0) made fleetd's own record the stricter input for the mode, the class, the open questions, the approval, the position past the gate, the pull request set, the merge rule's inputs, the merge observation, the directive and three of fleetd's own deciding lines. It does not stop a worker that writes the ledger, the facts file or the hold file: fleetd and its workers are one Linux user, and every record is `cooperative`. Phase 10 makes the setting mandatory in a managed deployment and fails closed on a missing record.

## 6. Files both sides write (W)

- The pipeline log. fleetd writes the review terminals, the plan-review bracket, the EXEC terminal of a router-marked ticket, `META|post-dispatch`, `META|sequence`, `META|worker-exit`, gate-stop lines and trace context into the file the worker appends to.
- The pending record `<state dir>/<tid>-post-dispatch.json`. It is written by fleetd only, but the state dir is not closed to a worker. The later separation has to move it to a place only control can write.
- The fence file `<tid>-fence`, read by `flow.sh` inside a worker.
- The ticket manifest and the outbox, written by `flow.sh` whoever runs it.
- The per-ticket scratch folder (env file, spawn-meta).

## 7. Other open items

- **No head match at merge.** `gh pr merge` is called without `--match-head-commit` (before slice 5 too): a commit pushed between fleetd's live read and GitHub's merge is merged with it.
  A merge that fleetd retries after a deferral (slice 5 review fixes) can run at STEP_5_5 or later, so it can merge commits that a comment reconcile pushed after the review and that no reviewer saw.
- **Armed merge.** `gh pr merge --squash --auto` leaves GitHub's auto-merge armed. A later supersede, stop, cancel or `PR_FEEDBACK_EXHAUSTED` does not disarm it.
- **Merge before the feedback check.** `run_auto_merge` runs before `pr-feedback-check`, so a person's comment that arrives late is read after the merge call.
- **Association is not permission.** The feedback check routes on `authorAssociation` (`OWNER`, `MEMBER`, `COLLABORATOR`). A `MEMBER` may have read access only.
- **Worker merge.** The PR-review worker still holds a merge tool (`mcp__plugin_github_github__merge_pull_request` in `ticket-pr-review-agent`, and `gh` in its Bash). fleetd records `observed: merged by worker` and cannot refuse it. The control-facts merge rule (slice 5, fleet 0.111.0) governs the scripted merge paths only (`pr-merge-gate.sh`, `auto-merge.sh`, `run_auto_merge`): an agent that calls the tool directly is not stopped. Open until Phase 13, when the worker loses the merge credential.
- **Reviewer tools.** The plan reviewer is forked with `claude -p`. Whether its agent's tool restriction applies to that process, so that it cannot write outside its result file, is not yet confirmed on a live run.
- **Position format.** `transition_hook` receives the position as stored (`STEP_5#1`). A consumer has to use `phase_dispatch.parse_position`.
- **Triggers inside workers.** Most `workflow.json` triggers fire inside a worker (see `phase-transitions.md`, section 3). `transition_hook` sees them only at the next boundary.
- **Serial off-lock jobs.** Network items run one after another on the main loop; the worst case for one STEP_4_6 record is about 9 minutes, and reaping waits that long.
- **Child entries in memory.** An `INSPECTOR` or `PRESCAN` child and its parked decision live in memory only.
- **Brackets.** fleetd opens and closes only the brackets named in section 6. Every other phase bracket is the worker's.
- **Foreign run.** A person can start `/ticket-auto` for a ticket fleetd already dispatched; fleetd defers only when it sees the run at dispatch time.
- **Decision ledger, as a library (0.90.0).** No production caller, so nothing below is live yet; each item is open before the ledger is enforced. (1) The ledger, its head and the stored copies under `blobs/` are files of fleetd's user: a worker can rewrite a copy together with the record that names it. (2) `content_id.py` reads each file once, but not all files at one instant, and the worker reads its own files after the id was checked. (3) `content_id._read_once` uses `worker_file._open_regular`, `_read_upto` and `_name_ok`, so it guards the last path component only (section 10 (a)). (4) The operator check is a function the caller passes; there is no operator list and no interface. (5) The facts of `merge-v1`, `epic-v1` and `position-v1` have no fetch function; those types are refused until one exists. Since fleet 0.115.0 (control-recorded-facts slice 6b) `directive-v1` has two control-side fetches, fleetd's request and the confirm command, and both return the pending record from the ledger: a ledger a worker rewrote gives them another record. (6) The text of the `Session Log` and `Review Notes` sections of `notes.md`, and every tick mark, is in no content id; a reader of `notes.md` that finds a section or a key line by another rule than `content_id.split_sections` can take worker-written text there for approved content. (7) A change during the one read is found by size and modification time only, and a file with a second hard link is read with a warning. (8) Expiry trusts the host's clock within a 24-hour bound: a record ahead in time plus a clock set back can reopen an expired request.

## 8. Control reads of the scratch directory (S, R)

The rule (control-state-split): **control never reads, parses or sources a file in the scratch directory.** The scratch directory (`$TICKET_TMP_DIR`, else `/tmp/ticket-auto-<uid>`; `ticket-tmp.sh`, `phase_dispatch.ticket_tmp_dir`) is the workers' directory. fleetd may write a file there for a worker to read. What a worker can write there must not decide anything for control.

The rule is recorded here and not enforced yet. Every read below breaks it today. Each is an exception that the later work on worker-written inputs has to remove (by giving control its own copy of the value, or by reading it from a control file); a new read of the scratch directory by fleetd or by a script fleetd runs must not be added.

| Reader (run by control) | File | How it is read | What rests on it |
|---|---|---|---|
| `gate-check.sh` through `ticket-env.sh` | `ticket-auto-<tid>-env.sh` | sourced, when no log file is given (after `ticket_tmp_trusted`) | the log file name, `REPOS_ROOT` and every other value the gate uses |
| `auto-merge.sh` | `ticket-auto-<tid>-env.sh` | sourced (after `ticket_tmp_trusted`; an explicit `--env-file` is not checked) | mode, Merge Policy, integration branch |
| `orchestration.gather_merge_inputs` through `phase_dispatch._parse_env_file` | the env file the preamble named (`ENV_FILE`) | parsed as text, `export NAME="value"` lines only, never sourced | mode, Merge Policy and integration branch for fleetd's own merge decision |
| `phase_dispatch.build_phase_contract` through `_parse_env_file` | the same env file | parsed as text | fields of the phase contract file |
| `preamble.run_preamble` | the path of the env file, printed by `ticket-preamble.sh` | the path is taken as given and passed on as `FLEET_TICKET_ENV_FILE` | which file the two rows above read, and which file a worker sources |
| `repos-root-resolve.sh` (in `flow.sh` and `detect-resume.sh` when fleetd runs them) | `ticket-auto-<tid>-env.sh` | one line read with `sed`, never sourced (after `ticket_tmp_trusted`) | `REPOS_ROOT` when the caller has none, so which manifest is read and written |
| `verify-worktree.sh` | `ticket-auto-<tid>-env.sh` | one line read with `sed` (after `ticket_tmp_trusted`) | `REPOS_ROOT` for the verify worktree |
| `plan-review.sh` (`_prv_close`) | `ticket-auto-<tid>-spawn-meta.txt` | one field read (`STEP`) | which bracket the close step ends |
| `plog.sh`, `spawn_agent_post` (in a script fleetd runs with no log file) | `ticket-auto-<tid>-spawn-meta.txt` | fields read (`LOG_FILE`, `PHASE`, `STEP`, pids) after `ticket_tmp_trusted` | which log a line is written to; which pinger and watchdog are stopped |
| `session-single-flight.sh` | `ticket-auto-session-<id>-ctx.txt` | read | manual router only; fleetd does not run it. Listed so the file is not taken for a control input later |

What fleetd writes there and does not read back: the spawn-meta file, the context file and the phase start stamp of a phase it dispatches (`phase_dispatch.write_spawn_meta`, `write_phase_start_marker`). These are hand-offs to the worker's hooks.

Notes for the work that removes the list:

- `ticket_tmp_trusted` checks the file (regular, not a link, the caller's own or the named owner's, no group or other write). It does not make the content control's: with one Linux user a worker passes every one of these checks.
- With `TICKET_TMP_OWNER_UID` and `TICKET_TMP_GROUP_GID` set, a file of the named owner is accepted as well as the caller's own. That widens who may write a file control then reads, so the reads above have to go before the two-user layout is switched on.
- The default pidfile was in the scratch directory. With `FLEET_CONTROL_STATE_DIR` set it is in the control directory; without the setting it is still in the scratch directory, which is the last control file there.
- The store is read by the Stop hooks inside a worker (`fleet_store_worker_by_session`). A reader without write access to the store's directory can read it only while fleetd has it open or left its side files (`fleetd/tests/test_store_readonly_spike.py`). This is the other direction (a worker reads a control file) and is listed here because the same later work has to settle it.

## 9. Reads of worker-zone files (R) — Phase 4

`fleetd/worker_file.py` carries fleetd's **writes** to worker-zone files and these **reads**: the ticket manifest (`gate_hold._read_ticket_manifest`), the Stop hook's record, the worker output capture, the trace-context tail check and, since 0.94.0, the log reads of the five modules that carry a decision.

**Hardened since 0.94.0** (`worker_file.LogLines`, `log_lines`, `log_tail_lines`; no link followed at the file's name, a regular file only, a size limit, bytes that are not UTF-8 replaced):

| Reader | File |
|---|---|
| `supervisor.py`: `_sum_tokens`, `_read_confidence_actual`, `_count_log_lines`, `_last_run_id_for_generation`, `_open_run_id`, `_find_unreleased_human_hold`, `_find_unreleased_gate_hold`, `_foreign_run_for_tid`, `_log_reached_terminal`, and the reap, queue and adoption reads | the pipeline log, the outbox, the activity log |
| `gate_hold.py`: `_run_gate_probe`, `_gate_stop_recorded_for_hold`, `_gate_passed_since_hold`, `_count_gate_fetch_probe_attempts` | the pipeline log |
| `orchestration.py`: `_last_log_msg`, `_log_text` (behind `gather_merge_inputs`) | the pipeline log |
| `phase_dispatch.py`: `last_activity_epoch`, `read_verify_ctl`, `needs_retro`, `_parse_env_file` | the pipeline log, the heartbeat log, the verify control file, the worker's env file (section 8) |
| `pusher.py`: `_read_outbox_entries`, `_outbox_tail_seq` | the outbox |
| `brackets.py`: `prefix`, `reap` (`FLEET_CONTROL_FACTS` on only, fleet 0.113.0: the line count and sha256 of the log's first lines at a spawn, the same hash and the lines after it at the reap) | the pipeline log |
| `facts.py`: `read_epic_manifest` (`FLEET_CONTROL_FACTS` on only, fleet 0.115.0: an epic's first good directive fetch is compared with it; at most 64 KiB) | the epic manifest `$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json`, worker-writable content read by fleetd |
| `phase_dispatch.py`: `_read_capture`, behind `worker_return_text` and `worker_cost_usd` (the last 8 MiB, or one JSON line up to 64 MiB) | the worker output capture (section 5) |
| `facts.py`: `read_notes`, and the plan files through `content_id.compute` for `plan-v1` (`FLEET_CONTROL_FACTS` on only, fleet 0.105.0 to 0.112.0; one read per file). The ticket manifest it reads goes through `gate_hold._read_ticket_manifest` (first row) | `notes.md`, the plan |
| `terminal_decision.py` (a person's command, `FLEET_CONTROL_FACTS` on only) | the plan, `notes.md`, the ticket manifest |

What a hardened read does **not** give:

- The content is still a worker's. A worker can write any line fleetd would write. With `FLEET_CONTROL_FACTS` off the decisions of section 5 rest on these lines as before. With it on, the decisions that Phase 9 moved take the stricter of the line and fleetd's own record (section 5); the rest still rest on the lines.
- Only the last path component is checked, except in a two-user deployment (section 10 a). A file swapped between two reads of one cycle gives two answers.
- A reader that needs the lines several times holds the whole file in memory, up to `FLEET_LOG_READ_LIMIT_MB` (default 64). Only the readers that count or sum read in a stream.
- The hold that follows a refusal (`LOG_UNREADABLE`, below) is kept in fleetd's memory and found again by the first pass after a restart. What it put off (a reap, a reconcile) is in the control file `fleetd-log-hold-deferred.json` and is done once after the fix. That file is untrusted input (in the layout that is not split a worker can write it): hardened read, ticket ids fleetd knows only, a fixed key list with checked types, a reap only against fleetd's own exit record of the latest generation, no path taken from it, and a job read back from it runs the notice and the scoped reconcile only, never a phase advance. Still open: the exit records, the queue and the store that the load checks against are in the same directory in that layout, so a worker that forges them as well gets one notice and one scoped reconcile for a ticket (the reconcile's own restart cap, stop pin and terminal check still apply). The start-up reconcile, a bash reader, leaves a refused log alone (`unreadable`).

**`LOG_UNREADABLE`.** A file of this table that is a link, not a regular file, over the limit or not openable holds its ticket for the cycle (`fleetd/log_hold.py`, `Supervisor._log_hold_pass`): no dispatch, no reap decision, no reconcile, no hold release. Other tickets go on. It clears by itself when the file is a readable regular file again. A missing file keeps its old meaning. The env file is the exception: its refusal is one stderr line and the old "no env file" answer, because it is in the scratch directory and belongs to no ticket's log set.

**Still plain reads** (a link at the name is followed, a FIFO blocks, no size limit):

| Reader | File |
|---|---|
| `store.py` ingest, `otel.py`, `observer.py` | the pipeline log, the heartbeat and activity logs (projections and sidecars; no dispatch decision) |
| `orchestration.py` (`effective_autonomy` through `autonomy.sh`, class from `notes.md`) | the pipeline log, `notes.md` |
| `pusher.py` | the board cursor beside the outbox (read through `board-cursor.sh`) |
| `log_dir.resolve_log_dir` | the anchor `$REPOS_ROOT/.ticket-auto/log-dir` (not read with the control setting set) |
| every bash script fleetd runs (`fleet-reconcile.sh`, `fleet-detect.sh` but for the seam of section 11, `detect-resume.sh`, `gate-check.sh`, the router steps) | all of the above, and the manifest |

`fleetd/tests/test_log_reads.py` holds a count of the plain `open` and `read_text` calls left in the five modules (`PLAIN_READS`); it may only go down. What is left there reads control files: `/proc`, the queue, run, fence, exit and stop records, the token, `plugin.json`, the dispatch table.

The check on a second hard link is a warning only. It is a best-effort check against accidents (a snapshot made with hard links), never a protection: the count can change between the check and the write, and the kernel setting `fs.protected_hardlinks` is what stops a user from linking a file they do not own.

## 10. Must be closed before workers are a second Linux user — Phase 6

Named items. None is closed by the control and exchange directories as they are; each has to be decided or built before the two-user layout is switched on.

- **(a) Only the last path component is guarded: closed for fleetd's own Python in a two-user deployment (two-user-split P3, fleet 0.118.0), and for the writes of control-run bash since P3b; open in bash reads and without a deployment file.** With a deployment file that says two users, `control_state.open_worker_zones` turns the worker-zone rules of `worker_file` on at start. Each zone root (the log directory, the exchange root, `REPOS_ROOT`, the tickets root, the scratch directory) is opened once, at the deepest folder only root or control can replace, and every folder below it is walked by descriptor: `openat2` with `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS`, or component by component with `O_NOFOLLOW` where the kernel or a seccomp filter has no `openat2`. A link at any component is refused (`link`), and so is a root whose name leads to another folder (`root-replaced`, until fleetd restarts). Every path outside the control directory is walked, in a named zone or not. The `*_path` forms stay, with their old rule, for a deployment with no deployment file.
  Control's writes into a worker zone have two operations. A file control owns is created or replaced: a new temporary name (`O_EXCL | O_NOFOLLOW`), an explicit mode with no group or world write whatever the umask, the owner checked, `renameat` in the same descriptor. A file the worker owns (a log) is appended to: `O_APPEND | O_NOFOLLOW`, never created, never replaced, refused unless it is a regular file of the worker's user. `append_line` alone also takes the log that control created for the ticket (control's own file with exactly one link, its group equal to `workspace_gid` of the deployment file and group-writable, with no world-write, setuid, setgid or execute bit, below a configured zone root and never in the control directory); `ticket-preamble.sh`, run by fleetd, creates it. The folder must belong to root, control or the worker and must not be world-writable without the sticky bit.
  **Still open:**
  - **The reads of control-run bash** but for the ticket and epic manifests open by path: `scripts/bash-worker-reads-baseline.tsv` and section 11 (slice P3c). A worker can put a link or a FIFO at the name or above it, so a script reads another file of control's as a log or as notes, or waits until its time limit.
  - **The writes of control-run bash: closed in a two-user deployment (P3b, fleet 0.125.0, pipeline 0.216.0)** through `lib/worker-zone.sh` and `fleetd/zone_io.py`, but for the rows of `fleetd/tests/fixtures/worker-zone/plain-writes.tsv` that say slice P3c or P4: the spawn-meta file of the manual router, the removal of a ticket's worktree folder, the exchange and scratch folders. Work that `git` and `gitnexus` do inside a worker's repository is not a file write of the script and is not covered.
  - **The plain Python reads of section 9** (`store.py`, `otel.py`, `observer.py`, `orchestration.py`) follow a link at any component.
  - **That control owns a log is never proof of who wrote a line in it.** The workspace group writes the same file, and the worker owns its folder or can replace the name. No decision may rest on the owner of a log; what must be trusted comes from the control facts.
  - **A second hard link to control's log** stops fleetd's own lines. The ticket is then held (`LOG_UNREADABLE`, reason `hard-link`) with one notice, also when the link is gone again before the next cycle. A worker can so hold its own ticket, as it can with a planted link; a `cp -al` snapshot of the log folder does it too.
  - **The group and mode of a log control created.** They must be the workspace group and group-writable, else every line of fleetd is refused (`bad-owner`, `bad-mode`, one stderr line). They come from control's umask 007 and the set-group-id log folder of the image; no script changes the group or mode of a log by its path (a worker could swap the name, or the log folder, for a link into the control directory). `ticket-auto-pipeline/lib/appraise-exec-planned.sh` (slice P4, pipeline 0.217.0) takes that log when a worker runs it (`ticket_tmp_control_log`: a regular file, not a link, of the named owner and group, one link, group-writable, no other-write, set-id or execute bit), and the worker's own log as the worker umask 002 makes it (`ticket_tmp_own_shared_log`); with neither name set it refuses both as before.
  - **`.ticket-auto` is not made by fleetd** in a worker's folder in a two-user deployment; whoever prepares the workspace makes it.
  - The folders and modes of the exchange and the scratch directory are item (b).
  `fleetd/tests/test_worker_zone_writes.py` counts the plain writes left, in fleetd and in the control-run scripts; the counts only go down, against `origin/main` too.
- **(b) The exchange and scratch permission model: closed in fleetd for a two-user deployment (two-user-split P4, fleet 0.128.0, pipeline 0.217.0), run by hand with two users in a throwaway container, not by the suite.** With a deployment file that says two users and gives `workspace_gid`:
  - **Exchange root:** owner control, group `workspace_gid`, mode exactly 0711. fleetd never makes or changes it; the image does. `worker_file.open_root(shape=...)` refuses another owner (`bad-owner`), group (`bad-group`) or mode (`bad-mode`).
  - **A ticket's exchange folder:** owner control, group `workspace_gid`, mode exactly 3770 (set-group-id and sticky). One function makes it, `worker_file.open_ticket_folder`, for fleetd and for a control-run script's `wz_mkdir` alike. It is made before the worker starts (`mkdir` 0700, then the group, then the mode, then a read-back; the umask plays no part) and, at that step only, sets the group and mode again on a folder control itself owns. Any other folder at the name is refused and left as it is, and the ticket is held (`EXCHANGE_NOT_READY`, below). The ingest checks the same shape and changes nothing. `write_stop_files` makes the folder when it is absent and gives control's own folder its shape again.
  - **Scratch directory:** one folder for all tickets, the absolute `TICKET_TMP_DIR` of fleetd's environment, owner control, group `workspace_gid`, mode exactly 3770. fleetd makes it at start (`worker_dirs.ensure_scratch`), by descriptor from `/`, and only below folders that root or control owns and that no group or other user can write. `ticket-tmp.sh` and `phase_dispatch.ticket_tmp_dir` accept exactly that shape under the named-owner rule; the two names of the rule (`TICKET_TMP_OWNER_UID`, `TICKET_TMP_GROUP_GID`) are set by fleetd from the deployment file, for itself, every helper and every worker, over whatever its environment held. Bash never reads the deployment file.
  - **Self-check item `worker-dirs`:** fails, and nothing is dispatched, when the file gives no `workspace_gid`, the exchange root does not have its shape, `TICKET_TMP_DIR` is not a plain absolute path, or the scratch directory cannot be made or does not have its shape.
  - **Stop files** are control's files in a sticky folder, so a worker cannot remove them; fleetd removes `pinger-stop` and `watchdog-stop` before the next worker of the ticket starts (before P4 the pinger removed its own).
  - **A name a worker took first.** A worker can make any name in the two 3770 folders that control has not used yet. A link, a FIFO or a file there is replaced by control's file (a new temporary name, then `renameat`; nothing is opened or followed). A folder cannot be renamed over, so control moves it to `.aside.<random>.<name>` in the same folder (`worker_file.set_aside`: `renameat` by descriptor, only in a two-user deployment, only in a folder control owns), at most 3 times for one write. `sweep_aside` removes these entries by descriptor, no link followed, a bounded number per pass, when the ticket's folder is next prepared and when fleetd checks the scratch directory at start; an entry control cannot empty (a folder the worker made with no group access) stays under its generated name. Nothing is ever removed recursively by path. `exchange.prepare` does not count a name it could not free as removed, and for a stop file only control's own regular file is "there already". When a name stays taken, or the ticket's folder cannot be made with its shape, no worker starts and the ticket is held like a start the spawner refused (`fleetd/spawn_hold.py`: `EXCHANGE_NAME_TAKEN`, `SCRATCH_NAME_TAKEN`, `EXCHANGE_NOT_READY`; one notice per ticket and code that names the file; a new try after 1, 5, then every 15 minutes).
  - **Worker umask 002, control umask 007.** Every worker process runs with umask 002, so the worker's logs and its hook record are group-writable (0664) and control can append to and remove them. `appraise-exec-planned.sh` takes the worker's own 0664 log only with the two names set.
  - **Worker-side scripts that met control's files** (pipeline 0.217.0): `verify-lock.sh` takes the named scratch folder as its default lock place; `token-tracker.sh` leaves `<start file>.used` when it cannot remove fleetd's start file, and never ends before the token lines; `tool-error-capture.sh` takes the spawn-meta file of the named control owner. The Stop hooks' identity (`FLEET_WORKER_SESSION_ID`, `FLEET_TICKET_ID`) is never inherited from fleetd's own environment.
  **Still open:**
  - **The suite runs as one user.** A shape check passed with the same uid on both sides is the rule, not the measurement. The two-user rows were run by hand in a throwaway container; the built image's suite must measure them (the Dexter change's C tests).
  - **The bash writer of the env file** (`spawn_write_env`) goes through the shared writer in a two-user deployment (slice P3b), so a folder planted at the name is moved aside and a link is replaced; run by hand with two users. A worker's own process still writes with `mktemp` and `mv` (its own files).
  - **The scratch directory is flat.** All tickets share it, as they share one worker user. The sticky bit stops a worker from removing or replacing control's files (the env file, the spawn-meta file, the start stamp), not from reading them (they are 0640, group-readable, in the named layout). That is accepted because the env file holds no credential; `test-ticket-tmp.sh` fails when `spawn_write_env` writes a name that looks like one or copies one from its environment.
  - **A worker-side script that rewrites a file control made** in the scratch directory fails (sticky bit, 0640). The env file and the spawn-meta file are written by `spawn-helper.sh`, which under phase dispatch control runs; a router worker in a two-user deployment was not tried.
  - **`hooks/tmp-sweep.sh` as the worker** cannot remove control's scratch files; they stay until control or the image removes them.
  - **A ticket whose id is the name of the scratch folder** would share a path with it when the scratch directory is placed inside the exchange root. Place it elsewhere, or under a name no ticket id can have.
  - **`fleet-intervene.sh`'s stop files** are written by bash as whoever runs it, by path (item (a), the bash rows).
- **(c) `notify-state`: closed for the split layout (0.85.0), open without it.** The outbox drain was the one worker-side caller of the notifier (its dead-letter notice, which writes `<tid>-slack-thread.json`). With `FLEET_CONTROL_STATE_DIR` set the drain does nothing inside a fleetd worker, so no script a worker runs writes a notifier mark, and the board cursors (also written by that drain) are in the control directory. With the setting unset a worker's drain still writes both, beside everything else in the one state directory. Left for the two-user step: a worker can still write the marks as files while it is the same user, and a person's command run in a worker's shell without the settings still drains.
- **(d) The hooks' store lookup: closed for a two-user deployment (two-user-split P4, fleet 0.128.0, pipeline 0.217.0), unchanged without one.** In a two-user deployment fleetd sets `FLEET_WORKER_SESSION_ID` (the session id it gave the worker), `FLEET_TICKET_ID` and `FLEET_GENERATION` in the worker's environment. With the first set, `stop-capture.sh` and `stop-failure.sh` act only when the hook's own `session_id` equals it, take the ticket and the generation from the other two, and neither load `fleet-store.sh` nor read a run file or `FLEET_STATE_DIR`. A session started inside the worker (another `session_id`) is ignored. With `FLEET_WORKER_SESSION_ID` unset the lookup is as it was: through fleetd's store, which a reader with no write access to the control directory can do only while fleetd has the store open (`fleetd/tests/test_store_readonly_spike.py`). The three names are the worker's own environment: a worker that changes them misleads only its own hooks, and writes only where its user can write.
- **(e) Cross-ticket writes in the exchange.** One worker can write another ticket's exchange directory (stop files, hook record, ledger). The ingest is first-wins per ticket and generation, which does not stop a worker from stopping another ticket's helpers or planting a record before the other worker's own.

## 11. The bash guard `wz_guard` and its limits (R)

`wz_guard <path>` (ticket-auto-pipeline `lib/log-dir.sh`, 0.199.0) answers one question: is the last component of this path a symbolic link, or something other than a regular file? It is used at these places, and each takes the branch it already had for a file it cannot read:

| Place | On a refusal |
|---|---|
| `_manifest_read_field` (`manifest-read.sh`), behind `get_ticket_manifest_field` and `get_epic_manifest_field` | "no manifest", exit 1 |
| `plog.sh`, directly before the line is written | "could not append", exit 1 |
| `ticket_manifest_exists` (`manifest-read.sh`) | "no manifest", exit 1, so it agrees with the read |
| fleet-controller's bash readers of a pipeline log, through `fleet_log_refused` (`fleet-log-dir.sh`): every per-ticket engine of `fleet-detect.sh`, `fleet_detect_all`, the monitor, `fleet_restart_pipeline`, `fleet_ticket_terminal_state`, the orphan reconcile, dispatch's active count and stop pin, the feedback scan, the score export, the dashboard's hold reason and the worker-event notice | "no decision": severity 0, no kill, no restart, one `log_unreadable` row |

It stops an accident and a read that would block on a FIFO. It is **not** a protection, and no control decision may count on it:

- Only the last path component is checked. A parent directory that is a link is followed.
- The owner of the file is not checked.
- The `grep`, `jq` or `awk` that reads the file after the check opens it again by name and follows a link. A file swapped between the check and the read passes. That gap is one check-to-read call wide, as before, and not a whole scan: inside `fleet_log_scan begin|end` only a refusal is kept per path (the answer that reads nothing). A "readable" answer is never kept: every reader of the scan asks again whether the path is a link, a regular file and readable (and asks `wz_guard` when it is loaded), so a log replaced by a link after the scan's first engine is refused by the next one. One part of a readable answer is kept for the scan: that the size was within the limit. So a log that grows past `FLEET_LOG_READ_LIMIT_MB` inside one scan is read by that scan and refused by the next.
- A hard link passes.
- Every other read and write a bash script makes has no check at all.
- The store's ingest is a plain read (section 9); the detectors ask the guard before the store, so a refused log gives no rows from either.
- With no `wz_guard` loaded (an older synced pipeline lib) `fleet_log_refused` makes the check itself (a link, a non-regular file, a regular file that may not be read or is over `FLEET_LOG_READ_LIMIT_MB`), with one stderr line per command, so the fleet readers refuse the same files. The older lib's own `manifest-read.sh` and `plog.sh` have no check.
- `ticket_pipeline_merge_state` answers "not complete" for a log that is a symbolic link; `ticket_pipeline_terminal_done` has no check for a FIFO or an oversized log, and a person's own `fleet_kill_pipeline` has none.
- Dispatch's capacity count does not read a refused log: it counts one only while the process table or the run registry shows a live worker. Both of those are worker-writable in the layout that is not split.
- The dashboard and the overseer show fleetd's state file only for the pid in fleetd's pidfile. The pidfile's directory is fleetd's own only in the split layout.
- A manifest that is a regular file the reader may not read (mode 000) is reported by `manifest-read.sh` as `malformed JSON` (exit 2). The branch every caller takes is the one for a manifest it cannot use, so no decision is wrong; the message names the wrong cause. It was so before the guard and is left as it is: the file is ticket-auto-pipeline's, and the fix (say "cannot be read" before the parse) belongs with the next change to that reader.
- When `stat` gives no size for a log that is there, `fleet_log_refused` reads the log (an honest log must not be lost on a host whose `stat` cannot be used) and the scan prints one stderr line; the bash size limit is then off for that host. fleetd's reader counts bytes itself and keeps its limit (0.96.0).
- The scan's fast answer for a log already found within the size limit is three shell tests (not a link, a regular file, may be read). It is a copy of the guard's read rule, held to it by `lib/tests/test-fleet-log-refused-rule.sh`; a change to `wz_guard` that the test's kinds of file do not show would not be seen (0.96.0).

A `log-dir.sh` older than the guard, loaded where these scripts expect the function, makes `plog.sh` refuse with one line that names the function and the fix, and the fleet readers and `manifest-read.sh` make the same check themselves (a manifest reader that read everything as "no manifest" would let the backfill replace a person's approval). fleet-controller's `requires.tsv` names ticket-auto-pipeline 0.199.0 for that reason.

Phase 9 did not retire the guard, and added no guard call (design amendment for AC 4.5). With `FLEET_CONTROL_FACTS` on, the decisions it moved (mode, class, open questions, the gate skip on resume, the approval at implement, the pull request set, the merge rule's inputs, the merge observation, the directive) take the stricter of the bash read and fleetd's facts file; the read itself stays, and with the setting off it decides as before. Every other control-run bash read of a worker-written file (pipeline and other per-ticket logs, `notes.md`, the outbox, the heartbeat and activity logs, `runs.jsonl`, the worker output capture, ticket and epic manifests) is counted in `scripts/bash-worker-reads-baseline.tsv` by `scripts/tests/test-bash-worker-reads.sh`: one row per file and kind, class `decides` or `display`, and for `decides` the owner phase (`phase-9` for a read whose decision moved but whose read stays, `phase-7` for the rest). The counts only go down. The scan is a drift guard, not a parser: it does not see a path in a variable with an unrelated name or a read in Python. Phase 7 (ownership) closes the `phase-7` rows; the guard and this section go when control no longer reads a worker file to decide.

## 12. `CLAUDE.md` fields control reads

The project `CLAUDE.md` is a file in the workspace, which a worker can write. "Control setting" means the value steers fleetd itself. "Worker input, forwarded" means fleetd, or a script it runs, hands the value to a worker's run and decides nothing of its own on it.

| Field | Who writes it | Read by | Which control decision uses it | Class |
|---|---|---|---|---|
| `REPOS_ROOT` | the operator, at set-up | `control_state.repos_root` (the nesting check of the start-up gate, the projection marker's place); `fleet-env-check.sh` (its `REPOS_ROOT` and `LOG_DIR_ANCHOR` rows, which fleetd's boot gate reads) | whether fleetd starts; where the projection marker is written | control setting |
| `REPOS_ROOT` | the operator | `ticket-preamble.sh`, run by `preamble.run_preamble`, writes it into the ticket's env file; `Supervisor._record_repos_root` and `phase_dispatch._resolve_ticket_dir` read it back from there | where a ticket's workspace and manifest are looked up (the supersede check, the plan review's ticket directory) | worker input, forwarded, and read back for a decision (section 5) |
| `SLACK_CHANNEL` | the operator | `ticket-preamble.sh` (the ticket's env file). fleetd's own notifier (`fleet-notify.sh`) reads the environment only | none in fleetd | worker input, forwarded |
| `ISSUE_PREFIX`, `BE_SERVICES`, `BE_TEST_CMD`, `BE_TEST_RUNNER`, `FE_TEST_CMD`, `LOCAL_URL`, `UAT_URL`, `WIKI_ROOT`, `DESIGN_ROOT`, `FAST_PATH_CONFIDENCE_THRESHOLD`, `RECORD_ALLOWED`, `RECORD_UAT_SYNTHETIC`, `RECORD_BOARD_URL`, `UAT_TEST_PASSWORD`, `PR_REVIEW_FIX_SEVERITY` and the other project fields | the operator | the pipeline's own scripts (`ticket-preamble.sh`, `linear-api.sh`, `record.sh`, `playwright-scrub.sh`, `env-check.sh`), inside a worker or in a step fleetd runs for a ticket | none in fleetd | worker input, forwarded |
| the log directory | nobody: it is not a `CLAUDE.md` field. It is `FLEET_PIPELINE_LOG_DIR`, else the anchor file `$REPOS_ROOT/.ticket-auto/log-dir` | `log_dir.resolve_log_dir` | where every log is read and written | control setting (the anchor file is a worker-zone file) |

**With `FLEET_CONTROL_STATE_DIR` set (0.94.0)** fleetd takes its control settings from its own environment only:

- `control_state.repos_root` does not open `CLAUDE.md`. `REPOS_ROOT` not set to an absolute path in the environment is the start-up refusal `REPOS_ROOT_NOT_IN_ENV`.
- A notifier token (`SLACK_BOT_TOKEN`) with no `SLACK_CHANNEL` in the environment is the refusal `NOTIFY_CHANNEL_NOT_IN_ENV`. The notifier never read `CLAUDE.md`; the refusal makes a half-set notifier visible at start instead of silent at the first notice.
- The log directory is the setting `FLEET_PIPELINE_LOG_DIR` and the anchor file is not read (0.84.0).

Both refusals are `CONTROL_STATE` fail rows of `fleet-env-check.sh`. With the setting unset nothing changes: `repos_root` falls back to `CLAUDE.md` as before.

**Still open:** `fleet-env-check.sh` reads `REPOS_ROOT` from `CLAUDE.md` for its own rows in both layouts, and the boot gate reads those rows. The forwarded `REPOS_ROOT` of the second row comes back to control through the ticket's env file (section 8).

## 13. Not satisfied until Phase 7

These states hold after the control-trust audit (Phase 4 of the programme; fleet-controller 0.87.0 to 0.101.0, ticket-auto-pipeline 0.197.0 to 0.203.0). A line elsewhere that says Phase 4 closed one of them is wrong.

| State | Why it is open | Closes |
|---|---|---|
| Helpers get fleetd's whole environment with `FLEET_HELPER_ENV_MODE=inherit`, the default | The narrowing is built (fleet-controller 0.119.0, section 1) and forced by a two-user deployment file; a one-user host keeps the old environment unless the setting says `narrow`. Not yet run in a live deployment | Phase 7 (the two-user deployment) |
| Control-side write and network git in worker repositories (`control_git_legacy`: 23 calls in 5 files) | Epic branch operations have not left worker repositories (section 3) | before Phase 7; the control identity of Phase 13 |
| `FLEET_CONTROL_STATE_DIR` unset: `control_state.repos_root` reads the workspace `CLAUDE.md`, and the anchor file names the log directory | The default is the layout as it was | Phase 7 |
| `FLEET_SCRIPT_ROOT` unset; the plugin cache; the home folder | A worker that can write the shared script folder, the plugin cache or the home folder runs code as control. With the setting set the root itself is still writable by a worker (section 1) | Phases 6 and 7 |
| `gh` reads its settings under the home folder (`GH_CONFIG_DIR`, `GH_HOST`) | Listed only (section 3) | Phase 7; Phase 13 |
| Control parses worker-written values and decides on them (section 5) | Reading a value as text removes execution, not steering. Phase 9 is built (fleet-controller 0.104.0 to 0.115.3, ticket-auto-pipeline 0.205.0 to 0.212.0) behind `FLEET_CONTROL_FACTS`, default `false`: with it on, fleetd's own record is the stricter input for the decisions section 5 marks as moved; with it off nothing changed. Still open: the rows of section 5 marked 7, 10 or 13, the worker output capture and the epic and initiative manifests (section 5), the ledger, facts file and hold file a worker can write (one Linux user, `cooperative`), and R-AUTO | Phase 10 (the setting mandatory in a managed deployment, fail closed on a missing record, fleetd's lines removed from the log); Phase 7 for the files; R-AUTO after programme acceptance |
| The bash readers and the guard `wz_guard` (section 11); the plain reads of section 9 | An accident guard on the last path component only. Phase 9 moved decisions, not reads, and added no guard; the rest is the static baseline `scripts/bash-worker-reads-baseline.tsv` (section 11) | Phase 7 (ownership) |

### 13a. The deployment file and the self-check (two-user-split P1, fleet-controller 0.116.0)

A two-user image carries the root-owned file `/etc/fleet-controller/deployment.json` (`fleetd/assurance.py`). With no file nothing on this page changes. With the file present:

- fleetd reads it once at start. No such file, or a folder above it that fleetd cannot search, means no file; the folders are judged only when the file exists.
- fleetd trusts it only when it and every folder above it are root-owned and not group- or other-writable, it is a regular file and not a link, and it parses as version 1 with strict keys. A bad file counts as two-user and failed.
- fleetd runs a self-check at start and every `FLEET_SELF_CHECK_SECONDS` seconds (default 300). The items it measures in this version: the file itself; workers run under another user id than fleetd (plan item 1); phase dispatch is on (item 6); the worker environment is `allowlist` (item 7); the file says `dashboard_auth: "required"` (the image build declares it, because the dashboard is another process fleetd cannot see), fleetd's control token is in place and `DASHBOARD_AUTH_DISABLED` is not set to a true value in fleetd's environment (item 8, fail closed); `FLEET_CONTROL_STATE_DIR` is set; `FLEET_SCRIPT_ROOT` is set and complete; the spawner is in use, answers and reads the file as fleetd does; the probe, which the spawner runs as the worker, passed (items 2 to 5, 7 and 9 to 13); every helper's environment is narrowed (`helper-env`, 0.119.0; fails when the file has no `control_path`); the exchange root and the scratch directory have the owner, group and mode of section 10 (b) (`worker-dirs`, 0.128.0; fails when the file has no `workspace_gid`).
- While any item fails, fleetd dispatches nothing and starts no phase or router worker. Each failed item gets one notice; `GET /health` (`self_check`), the dashboard and the monitor name the failed items. A failure is never a fallback to the single-user path.
- Workers start through the root-owned spawner (slice P2, `docs/spawner-protocol.md`), with the socket and the capture folder of the file and no setting. With a bad file `LocalBackend` refuses every worker start, because it would start the worker as control. Sidecars (the exporter, the observer) start on it, as control.
- fleetd names a worker by the spawner's handle and never signals one by pid. fleet-controller's bash asks the spawner too in a two-user deployment (slice P2b, `bin/spawner-run`). Two scripts of ticket-auto-pipeline still look at a worker with `kill -0` on its pid, which fails for another user's process: `detect-resume.sh` (`_ticket_worker_alive`) and `cancel.sh` (`_tc_worker_alive`). Both then look in the process list (`pgrep`), which a worker's own command line decides.

What it does not do yet: the spawner and the probe themselves (they are in the image, not in this plugin), and the legacy git check are later slices (up to P7 of the Dexter change `two-user-split`); the Unix socket is built (13b, item `fleetd-socket`). The four requirements below are partly covered by the items above (`control-dir`, `script-root`, `helper-env`); the legacy git baseline is not checked yet. It is structure, not a security boundary, until the split is on and the self-check passes on the built image.

### 13b. fleetd's HTTP API on a Unix socket (two-user-split P8, fleet-controller 0.127.0)

The risk: fleetd's API is a TCP port on the loopback address. A worker under a second Linux user can still connect to it (the GET routes need no token), and can bind the port while fleetd is down and answer callers in fleetd's place.

Built, off by default: `FLEETD_LISTEN=unix:<absolute path>` (`fleetd/listen.py`). Unset, the TCP listener is the one of before.

- fleetd then opens no TCP port. The socket is bound in a new 0700 folder, set to 0600 and listening before it gets its name, so no other user can connect at any moment and the process umask is not touched.
- Every connection's peer is read from the kernel (`SO_PEERCRED`). Only fleetd's own user id is answered; every other one, root included, gets 403 before the request is parsed. The POST token check is unchanged.
- A socket file from a fleetd that died is replaced only when a connection attempt to it is refused. A live listener, another kind of file, another owner, or an attempt that ends any other way stops the start.
- A path over 107 bytes is refused (`LISTEN_PATH_TOO_LONG`), never cut.
- Self-check item `fleetd-socket`: in a two-user deployment nothing is dispatched unless fleetd listens on a socket whose folder is really inside the control directory, that is still the file it bound, owned by its user, with no group or other permission.
- Two starts on one stale socket: the check and the naming step run under a lock on the folder, and the naming step is a hard link, which never replaces a file.
- Callers use one helper, `lib/fleetd-http.sh`. With the deployment file present it refuses TCP, also when `FLEETD_LISTEN` is only missing from the caller's shell (exit 103), so the control token never goes to whoever holds the port. It never uses TCP in place of a socket, and it hands the token and the body to curl on descriptors, not on the command line, which another user could read from the process list.

What stays open:

- The image must give the control directory to control alone; the item checks the socket and where it is, not the modes of the folders above it (the probe does that).
- The spawner holds the TCP port fleetd used, so a worker cannot bind it (the Dexter change, K5). fleetd does not check that.
- A caller that still builds its own TCP request talks to whoever holds the port. In this repository no script does; other repositories must move to the helper.
- `FLEETD_LISTEN`, `FLEETD_BIND` and `FLEETD_PORT` are on the generated list of names a worker's environment gets. The socket path is not a secret.
- A crash between making the temporary folder and removing it leaves the folder `.<name>.<pid>.<random>` beside the socket, mode 0700; it can still hold the socket under the name `s`, or a file fleetd moved aside as `old`. Nothing reads it and nobody else can enter it; remove it by hand.

**Requirement for Phase 7, not built.** A managed deployment refuses to start when any of these holds:

- a helper would get fleetd's whole environment (since 0.119.0 the item `helper-env`: fleetd starts and dispatches nothing);
- the legacy git baseline (`ticket-auto-pipeline/lib/tests/fixtures/control-git/legacy-baseline.tsv`) is not empty;
- `FLEET_CONTROL_STATE_DIR` is unset;
- `FLEET_SCRIPT_ROOT` is unset.

Until that start-up check exists, nothing on this page is a protection: fleetd and its workers are one Linux user.
