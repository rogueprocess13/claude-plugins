# VERIFY attempt counting, operator stop and reset

Issues #572 and #573. `VERIFY_ATTEMPTS` (detect-resume.sh), `verify-retry-decide.sh` and
fleetd's `resolve_loop_counters` all count failed VERIFY **attempts**, not fail lines. The
one implementation is `verify_attempt_count` in `lib/verify-checkpoint.sh`. fleetd ports it
as `_verify_attempt_count`, and a parity test runs both on the same fixtures.

## Rules

- Every `VERIFY|verify|fail|` line between two attempt boundaries counts once. A boundary is
  `VERIFY|verify|waiting|` (the bracket open) or `IMPLEMENT|implement|waiting|`/`done|` (the
  re-implement between attempts). So the agent's own terminal line plus the router's
  `spawn_agent_post` line are one attempt.
- A synthetic close is not a verdict. detect-resume.sh writes one when it finds an open
  bracket with no live worker: `|fail|zombie-detected: <PHASE> <step>` (crash), or
  `|fail|operator-stopped: <PHASE> <step>` when a `META|operator-stop` line follows the
  bracket. It is discounted, and `VERIFY_LAST`/`VERIFY_LATEST` skip it, **only when
  detect-resume.sh recorded that line number in the control file** (below).
- An operator reset zeroes the count. Only attempts after the reset point count.
- An environment block is not an attempt (#865). If an attempt's own lines hold a
  `META|gate-stop|fail|` whose code is in `VERIFY_ENV_BLOCK_RE` (`VERIFY_ENV_NOT_STARTED`,
  `VERIFY_ENV_START_FAILED`, `VERIFY_LOCK_TIMEOUT`, `VERIFY_WORKTREE_FAILED`,
  `VERIFY_WORKTREE_NONE`, `VERIFY_SERVED_WRONG_WORKTREE`, `VERIFY_SERVED_UNVERIFIED`, `VERIFY_SEED_FAILED`), its fail
  is not counted. No code was judged, so nothing needs a re-implement: `VERIFY_LAST` stays
  empty, and `verify-retry-decide.sh` returns `env-blocked`. The router then stops for a
  person, and a resume goes straight back to verify. This discount is read from the log, not
  the control file. An agent that forges such a line gains nothing: the router and fleetd
  both stop the run on it, and only a person resumes it.
- `VERIFY_WORKTREE_NONE` (#989) is a gate-stop only when no verify worktree was made and some
  repository under `REPOS_ROOT` has the ticket branch, on origin or local, with commits that
  its base does not have (the router's resolved base, the log's last `META|branch-context`
  `base=`, so an epic directive's branch counts; else `BASE_BRANCH`, else `origin/HEAD`, else `develop`, `main` or
  `master`; a repository with no base found is not counted). The stack would serve other
  code. When the ticket touched no repository, it stays a `META|gate-warn|warn|` line.
- A held attempt is not an attempt (#1006). A VERIFY `BLOCK` (the agent found no code defect,
  a person must decide) routes `fail BLOCK`, and `router-step.sh post-spawn` writes a hold
  for it through `human-hold-parse.sh`: `META|human-hold|waiting|` with `"phase":"VERIFY"`
  and `"parse_status":"ok"`. Its question quotes the agent's `UNADDRESSED` text as data
  (control characters, `|`, `< > @ [ ] !` and backticks removed, at most 300 characters). An
  attempt is held only when, after its last `META|phase-route-anchor|info|VERIFY` line, the
  first VERIFY phase-result record is a parsed BLOCK and such a hold record follows the
  anchor, before or after its fail line. A FAIL with a hold record still counts, in bash and
  fleetd, so a forged record cannot loop. A held attempt is not counted, `VERIFY_LAST` stays empty, and
  `verify-retry-decide.sh` returns `held`. The router finalizes (`held: human`); under phase
  dispatch fleetd's `next_step` holds the ticket at `STEP_4_5` and the human-hold intake
  makes the hold row (only with `FLEET_ROUTER_STEP_SHELL=true`, since only then does
  post-spawn run; with it off a BLOCK has no hold and counts as a FAIL). In unmanaged mode
  nothing restarts the ticket after the release: a person runs `fleet-dispatch.sh <EPIC>
  --resume`, as for every unmanaged hold. Once a person releases it, VERIFY runs again, never IMPLEMENT. A BLOCK
  with no valid record (it could not be written) fails like a FAIL. An agent that forges the
  record parks its ticket for a person and gains nothing else.
- Checkpoint scope (#607). `verify_attempt_lines` (`VERIFY_CHECKPOINT`, `VERIFY_FROM`, and the
  criteria ticket-verify skips on a resume) keeps only lines after the latest of: a
  `VERIFY|verify|done|`/`fail|` line, an `IMPLEMENT|implement|waiting|`/`done|` line, or an
  honoured `reset` point. One close does not end the scope: a recorded `zombie-detected:` close.
  That close marks an unattended crash, which leaves code and environment unchanged, so the
  criteria the crashed run passed stay passed. A recorded `operator-stopped:` close and an
  operator reset do end the scope. A person intervened and may have fixed the build or the seed
  data by hand, so earlier passes are checked again. fleetd's `last_verify_checkpoint` and
  `last_verify_criterion` take the control-file lines as a second argument and apply the same
  rule.

## Trust boundary: the control file

Phase agents append to the pipeline log directly. So nothing written in the log can reset
the count or discount an attempt. Otherwise an agent could append a reset line, or a fake
`zombie-detected:` close, and escape the attempt cap.

Both facts live in `<pipeline log>.verify-ctl`, one entry per line:

```
reset|<log line count at reset>|<iso>|<reason>   # written by lib/verify-attempts-reset.sh
synthetic|<log line number>                      # written by detect-resume.sh
```

- A `META|verify-attempts-reset` line in the log is only an audit record. The counters
  ignore it.
- A `zombie-detected:`/`operator-stopped:` line with no `synthetic` entry for its line
  number counts as an ordinary failed attempt.
- At most `VERIFY_RESET_MAX` (default 2) `reset` entries are honoured, in file order. Any
  later entries are ignored.

This raises the bar. It is not a sandbox. An agent that writes the control file itself is
deliberately forging operator state, the same threat model as `ticket-create-guard.sh`.

## Operator actions

```
# Reset the count after fixing what failed earlier attempts. Run it from a plain terminal:
# it refuses an agent context (CLAUDE_CODE_SESSION_ID or FLEET_WORKER_PID set, exit 4)
# and refuses past VERIFY_RESET_MAX resets (exit 5).
bash ~/.claude/skills/lib/verify-attempts-reset.sh [--log-file F] <TICKET_ID> <reason>

# Stop a worker mid-phase on purpose. detect-resume.sh closes the open bracket on the
# next run without the 5-minute zombie wait (a live worker still blocks it).
<iso>|META|operator-stop|info|<reason>
```

## Not changed

`run-summary.sh`'s `verify_attempts` evidence counter still counts fail lines in the run
window.
