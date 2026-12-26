#!/usr/bin/env bash
# verify-checkpoint.sh — attempt-scoped VERIFY checkpoint reader (review
# finding DET-RV-16). One implementation, two callers: detect-resume.sh (its
# VERIFY_FROM / VERIFY_CHECKPOINT fields) and ticket-verify itself (which
# criteria it may skip on a resume). fleetd mirrors it in
# phase_dispatch.last_verify_checkpoint / last_verify_criterion, with a
# parity test against detect-resume.sh.
#
# The current attempt is everything after the last `VERIFY|verify|done|`/
# `fail|` line, the last `IMPLEMENT|implement|waiting|`/`done|` line, or an
# honoured operator reset, whichever is latest. An attempt that reached a
# verdict is over, and code that was (re-)implemented must be re-checked in
# full. The one exception is an unattended crash (#607): a
# `zombie-detected:` close detect-resume.sh wrote and recorded in the
# control file (see below) does not end the attempt, so the resumed VERIFY
# skips the criteria the crashed run already passed. An `operator-stopped:`
# close does end it: a person intervened and may have changed the
# environment, so earlier passes are not trusted.
#
# Functions (sourceable; no set -e leak):
#   verify_attempt_lines <LOG>      — lines of the current attempt
#   verify_checkpoint_criterion <LOG> — the last N of the unbroken
#       run 1..N of `VERIFY|checkpoint|done|criterion-N-pass` in the current
#       attempt, or nothing: ticket-verify skips criteria 1..N, so a gap (one
#       with no pass line) ends the run. Always returns 0.
#   verify_attempt_count <LOG>      — failed VERIFY attempts (#573, #572), the
#       one count behind detect-resume.sh's VERIFY_ATTEMPTS and
#       verify-retry-decide.sh. Rules:
#         * attempts, not lines: several `VERIFY|verify|fail|` lines inside one
#           attempt (the agent's own terminal line plus the router's
#           spawn_agent_post line) count once. An attempt boundary is a
#           `VERIFY|verify|waiting|` bracket open or an
#           `IMPLEMENT|implement|waiting|`/`done|` line (the re-implement that
#           sits between two verify attempts);
#         * synthetic terminals are not verdicts: a fail line whose message
#           starts `zombie-detected:` or `operator-stopped:` is discounted —
#           but only when detect-resume.sh recorded that exact line number in
#           the control file (below);
#         * an operator reset (verify-attempts-reset.sh) zeroes the count;
#           only attempts after the reset point count.
#         * so does a person's start that fleetd passed in FLEET_START_POINT
#           (start-point.sh); the start points and the resets then share one
#           budget of VERIFY_RESET_MAX, in order of log position. With the
#           name unset nothing here changes.
#         * an environment block is not an attempt (#865): a failed attempt
#           whose own lines (after its boundary, before its fail line) hold a
#           `META|gate-stop|fail|` whose message starts with one of the
#           VERIFY_ENV_BLOCK_RE codes — the stack could not be brought up,
#           locked, seeded or matched to this ticket's code — is not counted.
#           No code was judged, so no re-implement is owed for it.
#         * a held attempt is not an attempt (#1006): an attempt is not
#           counted when, after its last `META|phase-route-anchor|info|VERIFY`
#           line, every VERIFY phase-result record (phase-route.sh routes
#           the first, fleetd the last) is a parsed BLOCK and a valid VERIFY hold
#           record (`META|human-hold|waiting|`, "phase":"VERIFY",
#           "parse_status":"ok", written by router-step.sh post-spawn) follows
#           the anchor. A person decides; no re-implement. A FAIL with a hold
#           record counts, as in fleetd, so a forged record cannot loop.
#       Prints an integer. Always returns 0.
#   verify_latest_env_block <LOG>   — the env gate-stop code of the attempt
#       that wrote the last real verdict line, when that line is a `fail` and
#       its attempt was an environment block; else nothing. detect-resume.sh
#       (VERIFY_LAST) and verify-retry-decide.sh (`env-blocked`) read it.
#       Always returns 0.
#   verify_latest_hold <LOG>        — `held` when the attempt of the last
#       real verdict line is a `fail` held as above (BLOCK record and hold
#       record after the anchor); else nothing. detect-resume.sh (VERIFY_LAST) and
#       verify-retry-decide.sh (`held`) read it. Always returns 0.
#   verify_latest_verdict <LOG>     — `done`, `fail` or `none`: the status of
#       the last real `VERIFY|verify|done|`/`fail|` line, recorded synthetic
#       terminals skipped. Always returns 0.
#   verify_last_verdict_line <LOG>  — line number of that line, or nothing.
#   verify_ctl_record_synthetic <LOG> <LINE> — orchestrator-only: records that
#       <LINE> is a synthetic close this process wrote.
#
# Trust boundary. Phase agents append to the pipeline log directly, so no log
# line can authorise a reset or a discount: an agent could otherwise append a
# `META|verify-attempts-reset` or a fake `fail|zombie-detected:` close and
# escape the attempt cap. Both live in a control file beside the log,
# `<LOG>.verify-ctl` (`reset|<log line count>|<iso>|<reason>` and
# `synthetic|<line>`), written only by verify-attempts-reset.sh (which refuses
# agent context) and by detect-resume.sh. A `META|verify-attempts-reset` line
# in the log is an audit record only and is ignored here. At most
# VERIFY_RESET_MAX (default 2) resets are ever honoured, in file order.
# The env-block discount is read from the log itself, because the gate-stop
# it keys on is written by verify-env-up.sh inside the agent's run. An agent
# that forges one gains no attempt: the router and fleetd both stop the run on
# it (`env-blocked`, and fleetd's gate-stop rule), and only a person resumes
# it — a stop for a human, never another unattended retry. The same holds
# for a VERIFY hold record: one an agent forges parks the ticket for a person.
# CLI: verify-checkpoint.sh <LOG> — prints the criterion (or an empty line).
#      verify-checkpoint.sh attempts <LOG> | latest <LOG> | env-block <LOG>
#        | hold <LOG>

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# start-point.sh, beside this file (dispatch-faults-everywhere, slice R3):
# where a person last started the ticket. When it is not there, no start
# point counts: the count from before.
if ! declare -f start_point_line >/dev/null 2>&1; then
  _vc_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_vc_dir" in */*) _vc_dir="${_vc_dir%/*}/" ;; *) _vc_dir=./ ;; esac
  if [ -f "${_vc_dir}start-point.sh" ]; then
    # shellcheck source=start-point.sh
    source "${_vc_dir}start-point.sh"
  fi
  unset _vc_dir
fi

# Message prefixes of the synthetic `VERIFY|verify|fail|` lines detect-resume.sh
# writes when it closes an abandoned bracket. Kept in one place: the zombie
# writer and both readers below use these exact strings.
VERIFY_SYNTHETIC_FAIL_RE='^(zombie-detected|operator-stopped):'

# Gate-stop codes verify-env-up.sh writes when the app stack, not the code,
# kept VERIFY from judging anything (#865). One list: the counter, the
# latest-attempt reader below and fleetd's port (phase_dispatch
# _VERIFY_ENV_BLOCK_RE) use it.
VERIFY_ENV_BLOCK_RE='^(VERIFY_ENV_NOT_STARTED|VERIFY_ENV_START_FAILED|VERIFY_LOCK_TIMEOUT|VERIFY_WORKTREE_FAILED|VERIFY_WORKTREE_NONE|VERIFY_SERVED_WRONG_WORKTREE|VERIFY_SERVED_UNVERIFIED|VERIFY_SEED_FAILED)([^A-Z_]|$)'

# _verify_files <LOG> — _vf_log and _vf_ctl: the names to read the log and
# its control file by. The control file is /dev/null when it is absent (so the
# two-file awk below always has a first input) or refused (two-user
# deployment: no reset and no discount counts then). rc 1: the log is refused.
_verify_files() {
  _vf_ctl=/dev/null
  if wz_view "$1.verify-ctl" && [ -f "$1.verify-ctl" ]; then
    _vf_ctl="$_WZ_PATH"
  fi
  wz_view "$1" || return 1
  _vf_log="$_WZ_PATH"
}

_verify_reset_max() {
  local m="${VERIFY_RESET_MAX:-2}"
  case "$m" in '' | *[!0-9]*) m=2 ;; esac
  printf '%s' "$m"
}

# _verify_start_reset <LOG> — the `sp` the awk below takes (needs _vf_ctl).
# 0: no start point is honoured (FLEET_START_POINT unset or refused, or
# start-point.sh absent): the `reset|` lines count as before. Otherwise the
# reset line under the shared budget of start-point.sh, or -1 when no reset
# point counts. The ticket is the log's own name, <TID>-pipeline.log.
_verify_start_reset() {
  local log="$1" base sp
  if [ -z "${FLEET_START_POINT:-}" ] || ! declare -f start_point_line >/dev/null 2>&1; then
    echo 0
    return 0
  fi
  base="${log##*/}"
  case "$base" in ?*-pipeline.log) ;; *)
    echo 0
    return 0
    ;;
  esac
  sp=$(start_point_line "${base%-pipeline.log}" "$log") || sp=0
  if [ "${sp:-0}" = 0 ]; then
    echo 0
    return 0
  fi
  sp=$(start_point_verify_reset "$log" "$_vf_ctl" "$sp") || sp=-1
  [[ "$sp" =~ ^(-1|[0-9]+)$ ]] && [ "$sp" != 0 ] || sp=-1
  echo "$sp"
  return 0
}

# Shared awk preamble: reads the control file (first input) into
# reset_ln (the effective reset point, from at most rmax resets) and synth[].
# `sp` (start-point.sh): 0 or unset keeps that rule; any other value
# replaces it, as the reset line (above 0) or as no reset at all (-1).
# shellcheck disable=SC2016
_VERIFY_CTL_AWK='
  BEGIN { if (sp + 0 > 0) reset_ln = sp + 0 }
  FILENAME == ctlf {
    if ($1 == "reset" && $2 ~ /^[0-9]+$/ && nres < rmax && sp + 0 == 0) { nres++; if ($2 + 0 > reset_ln) reset_ln = $2 + 0 }
    else if ($1 == "synthetic" && $2 ~ /^[0-9]+$/) synth[$2 + 0] = 1
    next
  }
  function is_env_block(   msg) {
    msg = $5; sub(/^[ \t]+/, "", msg)
    return (envre != "" && $2 == "META" && $3 == "gate-stop" && $4 == "fail" && msg ~ envre)
  }
  # Substring and anchored-pattern tests, never a JSON parse. They are safe
  # because jq writes both records compactly and escapes every quote inside a
  # string value (\"), so text an agent chose can never form these unescaped
  # sequences, and the hold record has no agent-chosen key.
  function is_verify_hold() {
    return ($2 == "META" && $3 == "human-hold" && $4 == "waiting" &&
      index($0, "\"phase\":\"VERIFY\"") && index($0, "\"parse_status\":\"ok\""))
  }
  function is_route_anchor() {
    return ($2 == "META" && $3 == "phase-route-anchor" && $4 == "info" && $5 ~ /^VERIFY( |$)/)
  }
  function verify_record(   msg) {
    if (!($2 == "META" && $3 == "phase-result" && $4 == "info")) return ""
    msg = substr($0, index($0, "|info|") + 6)
    return msg
  }
  # blocked: EVERY VERIFY phase-result after the anchor says BLOCK and parsed
  # (phase-route.sh reads the first, fleetd classify_phase the last; both
  # must agree) (claimed_verdict comes before
  # extra, parse_status is the last but one key: both fixed by phase-result-parse.sh).
  function is_block_record(msg) {
    return (msg ~ /^\{"schema_version":[0-9]+,"phase":"VERIFY","verifier":"[a-z_]*","claimed_verdict":"BLOCK",/ &&
      msg ~ /,"parse_status":"ok","parse_error":""\}$/)
  }
  # Per-bracket state for a held BLOCK (#1006): the hold counts only with a
  # BLOCK record, both after the last route anchor of the bracket.
  function br_reset() { anch = 0; recd = 0; blk = 0; hold = 0 }
  function br_track(   msg) {
    if (is_route_anchor()) { br_reset(); anch = 1; return }
    if (!anch) return
    msg = verify_record()
    if (msg != "" && msg ~ /^\{"schema_version":[0-9]+,"phase":"VERIFY",/) { blk = (recd ? blk : 1) && is_block_record(msg); recd = 1 }
    if (is_verify_hold()) hold = 1
  }
  function is_synthetic(   msg) {
    msg = $5; sub(/^[ \t]+/, "", msg)
    return ($4 == "fail" && (FNR in synth) && msg ~ synthre)
  }
'

verify_attempt_count() {
  local log="$1" _vf_log _vf_ctl sp
  if ! _verify_files "$log"; then
    echo 99 # refused (two-user deployment): every attempt counts as used
    return 0
  fi
  [ -f "$log" ] || {
    echo 0
    return 0
  }
  sp=$(_verify_start_reset "$log")
  awk -F'|' -v ctlf="$_vf_ctl" -v synthre="$VERIFY_SYNTHETIC_FAIL_RE" -v envre="$VERIFY_ENV_BLOCK_RE" -v rmax="$(_verify_reset_max)" -v sp="$sp" "$_VERIFY_CTL_AWK"'
    function close_br() { if (hasfail && !(blk && hold)) n++; hasfail = 0; envblk = 0; br_reset() }
    ($2 == "VERIFY" && $3 == "verify" && $4 == "waiting") ||
    ($2 == "IMPLEMENT" && $3 == "implement" && ($4 == "waiting" || $4 == "done")) {
      close_br()
    }
    is_env_block() { envblk = 1 }
    { br_track() }
    $2 == "VERIFY" && $3 == "verify" && $4 == "fail" && !is_synthetic() && !envblk { hasfail = 1 }
    FNR == reset_ln { n = 0; hasfail = 0; envblk = 0; br_reset() }
    END { close_br(); print n + 0 }
  ' "$_vf_ctl" "$_vf_log" 2>/dev/null || echo 0
  return 0
}

verify_last_verdict_line() {
  local log="$1" _vf_log _vf_ctl
  _verify_files "$log" || return 0
  [ -f "$log" ] || return 0
  awk -F'|' -v ctlf="$_vf_ctl" -v synthre="$VERIFY_SYNTHETIC_FAIL_RE" -v rmax="$(_verify_reset_max)" "$_VERIFY_CTL_AWK"'
    $2 == "VERIFY" && $3 == "verify" && ($4 == "done" || $4 == "fail") && !is_synthetic() { ln = FNR }
    END { if (ln) print ln }
  ' "$_vf_ctl" "$_vf_log" 2>/dev/null || true
  return 0
}

verify_latest_verdict() {
  local log="$1" ln v=""
  ln=$(verify_last_verdict_line "$log")
  if [ -n "$ln" ] && wz_view "$log"; then
    v=$(sed -n "${ln}p" "$_WZ_PATH" 2>/dev/null | awk -F'|' '{print $4}') || v=""
  fi
  echo "${v:-none}"
  return 0
}

verify_latest_env_block() {
  local log="$1" ln _vf_log _vf_ctl
  ln=$(verify_last_verdict_line "$log")
  [ -n "$ln" ] && _verify_files "$log" || return 0
  awk -F'|' -v ctlf="$_vf_ctl" -v synthre="$VERIFY_SYNTHETIC_FAIL_RE" -v envre="$VERIFY_ENV_BLOCK_RE" -v rmax="$(_verify_reset_max)" -v last="$ln" "$_VERIFY_CTL_AWK"'
    FNR > last { exit }
    ($2 == "VERIFY" && $3 == "verify" && $4 == "waiting") ||
    ($2 == "IMPLEMENT" && $3 == "implement" && ($4 == "waiting" || $4 == "done")) { code = "" }
    is_env_block() && code == "" { code = $5; sub(/^[ \t]+/, "", code); sub(/[^A-Z_].*$/, "", code) }
    FNR == last { if ($4 == "fail" && code != "") print code; exit }
  ' "$_vf_ctl" "$_vf_log" 2>/dev/null || true
  return 0
}

verify_latest_hold() {
  local log="$1" ln _vf_log _vf_ctl
  ln=$(verify_last_verdict_line "$log")
  [ -n "$ln" ] && _verify_files "$log" || return 0
  awk -F'|' -v ctlf="$_vf_ctl" -v synthre="$VERIFY_SYNTHETIC_FAIL_RE" -v rmax="$(_verify_reset_max)" -v last="$ln" "$_VERIFY_CTL_AWK"'
    function boundary() {
      return ($2 == "VERIFY" && $3 == "verify" && $4 == "waiting") ||
        ($2 == "IMPLEMENT" && $3 == "implement" && ($4 == "waiting" || $4 == "done"))
    }
    FNR > last && boundary() { exit }
    boundary() { br_reset() }
    { br_track() }
    FNR == last { lf = ($4 == "fail") }
    END { if (blk && hold && lf) print "held" }
  ' "$_vf_ctl" "$_vf_log" 2>/dev/null || true
  return 0
}

verify_ctl_record_synthetic() {
  local log="$1" line="$2"
  case "$line" in '' | *[!0-9]*) return 0 ;; esac
  [ -n "$log" ] || return 0
  wz_append "$log.verify-ctl" "synthetic|$line" 2>/dev/null || true
  return 0
}

verify_attempt_lines() {
  local log="$1" _vf_log _vf_ctl sp
  _verify_files "$log" || return 0
  [ -f "$log" ] || return 0
  sp=$(_verify_start_reset "$log")
  # Only a recorded crash close keeps the scope open. An operator stop is a
  # deliberate intervention (the environment may be fixed by hand before the
  # resume), so it ends the scope like a verdict, and so does an honoured
  # reset: neither may let a pre-intervention PASS skip a re-check.
  awk -F'|' -v ctlf="$_vf_ctl" -v synthre="$VERIFY_SYNTHETIC_FAIL_RE" -v rmax="$(_verify_reset_max)" -v sp="$sp" "$_VERIFY_CTL_AWK"'
    function is_crash_close(   msg) {
      msg = $5; sub(/^[ \t]+/, "", msg)
      return is_synthetic() && msg ~ /^zombie-detected:/
    }
    { line[FNR] = $0 }
    ($2 == "VERIFY" && $3 == "verify" && ($4 == "done" || $4 == "fail") && !is_crash_close()) ||
    ($2 == "IMPLEMENT" && $3 == "implement" && ($4 == "waiting" || $4 == "done")) { start = FNR }
    FNR == reset_ln { start = FNR }
    END { for (i = start + 1; i <= FNR; i++) print line[i] }
  ' "$_vf_ctl" "$_vf_log" 2>/dev/null || true
  return 0
}

verify_checkpoint_criterion() {
  verify_attempt_lines "$1" |
    grep -oE '^[^|]*\|VERIFY\|checkpoint\|done\|criterion-[0-9]+-pass' |
    sed -E 's/.*criterion-([0-9]+)-pass$/\1/' | sort -nu | {
    local n=0 c
    while read -r c; do
      [ "$((10#$c))" -eq "$((n + 1))" ] || continue
      n=$((n + 1))
    done
    [ "$n" -eq 0 ] || echo "$n"
  } || true
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}:$#" in
  attempts:2)
    verify_attempt_count "$2"
    ;;
  latest:2)
    verify_latest_verdict "$2"
    ;;
  env-block:2)
    verify_latest_env_block "$2"
    ;;
  hold:2)
    verify_latest_hold "$2"
    ;;
  *:1)
    printf '%s\n' "$(verify_checkpoint_criterion "$1")"
    ;;
  *)
    echo "Usage: verify-checkpoint.sh <LOG_FILE> | attempts <LOG_FILE> | latest <LOG_FILE> | env-block <LOG_FILE>" >&2
    exit 2
    ;;
  esac
fi
