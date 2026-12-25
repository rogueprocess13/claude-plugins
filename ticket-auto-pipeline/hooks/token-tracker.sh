#!/bin/bash
# Token accounting hook — parses an agent transcript, sums token usage once
# per assistant message (de-duplicated by message.id, GitHub #635), and
# appends META|tokens to the pipeline log. Registered on TWO events, because a
# phase reaches its end two different ways:
#
#   SubagentStop — the router path. The phase runs as a subagent of the
#                  ticket-auto router, and its tokens arrive on
#                  `agent_transcript_path`.
#   Stop         — the fleetd path (design.md D15). A fleetd-dispatched phase
#                  is a top-level `claude -p` session, not a subagent, so
#                  SubagentStop never fires for it. Stop does, and carries
#                  `transcript_path`.
#
# Exactly one of the two is correct for any given spawn, and the spawn-meta
# file says which: fleetd writes `SPAWNED_BY=fleetd`, the router writes no
# such line. Without that discriminator both events would match a
# fleetd-spawned phase — its own subagents stop within the phase's session id —
# and the phase would be counted twice.
#
# Identity resolution: every Claude Code hook payload carries the invoking
# session's session_id (a common field across all hook events). spawn_agent_pre
# stamps that same value (via $CLAUDE_CODE_SESSION_ID) into SESSION_ID= in the
# spawn-meta file it writes for every live pipeline spawn
# ($(ticket_tmp_dir)/ticket-auto-{ID}-spawn-meta.txt). This hook only considers spawn-meta
# files whose SESSION_ID matches the payload's — never the globally newest
# file in the scratch dir, and never an UNKNOWN-phase guess. A subagent stopping with
# no live pipeline spawn for its session resolves nothing and exits 0 without
# writing anywhere. token-tracker-start.sh resolves identity the same way, so
# the two hooks can no longer disagree about which spawn they belong to.
#
# Transcript path resolution: only the payload field belonging to the matched
# event is trusted — `agent_transcript_path` on SubagentStop,
# `transcript_path` on Stop. When the field is absent (named subagent_type
# spawns omit `agent_transcript_path`), token accounting is skipped rather
# than guessed, and never falls back to the other event's field: a missing
# measurement is recoverable, a wrong one silently corrupts every downstream
# aggregate.
#
# Reads the start timestamp for elapsed_ms — written by token-tracker-start.sh
# on the router path, and by fleetd itself before exec on the fleetd path,
# where SubagentStart does not fire either.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# Private per-user scratch dir (GitHub #619). Hooks never create it: no dir
# means no pipeline spawn on this host, so there is nothing to resolve.
_TT_LIB="${BASH_SOURCE[0]%/*}/../lib/ticket-tmp.sh"
# shellcheck source=../lib/ticket-tmp.sh
{ [ -f "$_TT_LIB" ] && source "$_TT_LIB" && ticket_tmp_peek; } || exit 0
SCRATCH="$TICKET_TMP_RESOLVED"

read -r hook_json
SESSION_ID=$(echo "$hook_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('session_id',''))" 2>/dev/null || echo "")
HOOK_EVENT=$(echo "$hook_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('hook_event_name',''))" 2>/dev/null || echo "")
AGENT_TRANSCRIPT=$(echo "$hook_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('agent_transcript_path',''))" 2>/dev/null || echo "")
TOP_TRANSCRIPT=$(echo "$hook_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('transcript_path',''))" 2>/dev/null || echo "")

# No session identity on the payload — nothing to safely attribute to.
[ -z "$SESSION_ID" ] && exit 0

# An unset event name means an older payload shape; treat it as SubagentStop,
# which is what this hook was before it was registered on Stop as well.
[ -z "$HOOK_EVENT" ] && HOOK_EVENT="SubagentStop"

# ── Resolve PHASE / LOG_FILE / TICKET_ID from the one spawn-meta file whose
# SESSION_ID matches this hook's own session. ls -t sorts newest-first so a
# stale spawn-meta from an earlier phase in the same session never wins over
# the current one. ────────────────────────────────────────────────────────
PHASE=""
LOG_FILE=""
TICKET_ID=""
SPAWNED_BY=""
for f in $(ls -t "$SCRATCH"/ticket-auto-*-spawn-meta.txt 2>/dev/null || true); do
  [ -f "$f" ] || continue
  _phase="" _log="" _sid="" _by="" _closed=""
  while IFS='=' read -r key val; do
    case "$key" in
    PHASE) _phase="$val" ;;
    LOG_FILE) _log="$val" ;;
    SESSION_ID) _sid="$val" ;;
    SPAWNED_BY) _by="$val" ;;
    CLOSED) _closed="$val" ;;
    esac
  done <"$f"
  if [ "$_sid" = "$SESSION_ID" ]; then
    # A router spawn that spawn_agent_post closed (the last CLOSED= is 1) is
    # no live spawn: a subagent that stops after it is counted to no phase.
    # fleetd's Stop is left alone: its bracket may close before the Stop.
    [ "$_closed" = "1" ] && [ "$_by" != "fleetd" ] && exit 0
    PHASE="$_phase"
    LOG_FILE="$_log"
    SPAWNED_BY="$_by"
    TICKET_ID=$(basename "$f" | sed 's/ticket-auto-\(.*\)-spawn-meta\.txt/\1/')
    break
  fi
done

# No matching live pipeline spawn for this session — nothing to log.
[ -z "$TICKET_ID" ] && exit 0
[ -z "$PHASE" ] && exit 0
[ -z "$LOG_FILE" ] && exit 0
ticket_tmp_valid_id "$TICKET_ID" || exit 0
# A spawn-meta LOG_FILE is only ever a pipeline log; anything else is not
# ours to write next to (GitHub #619).
case "$LOG_FILE" in *-pipeline.log) ;; *) exit 0 ;; esac

# ── Pick the transcript this event is actually authoritative for. ──────────
# Wrong pairing is worse than no pairing: a Stop firing against a router spawn
# would attribute the router's whole turn to whichever phase is open, and a
# SubagentStop firing against a fleetd spawn would add a sub-subagent's tokens
# on top of the Stop that is about to count the same session in full.
if [ "$SPAWNED_BY" = "fleetd" ]; then
  [ "$HOOK_EVENT" = "Stop" ] || exit 0
  TRANSCRIPT="$TOP_TRANSCRIPT"
else
  [ "$HOOK_EVENT" = "SubagentStop" ] || exit 0
  TRANSCRIPT="$AGENT_TRANSCRIPT"
fi

# Pick the most recent start file for this phase. Unique suffixes per spawn
# prevent sub-sub-agent overwrite races; ls -t ensures correct pairing.
# The candidate list comes from find -print0, not a bare glob, so a TICKET_ID
# or PHASE containing shell metacharacters is never re-expanded by the shell.
START_FILE=""
_start_files=()
while IFS= read -r -d '' _sf; do
  _start_files+=("$_sf")
done < <(find "$SCRATCH" -maxdepth 1 -name "ticket-auto-${TICKET_ID}-start-${PHASE}-*.ts" -print0 2>/dev/null || true)
if [ "${#_start_files[@]}" -gt 0 ]; then
  START_FILE=$(ls -t -- "${_start_files[@]}" 2>/dev/null | head -1 || true)
fi

if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  TOKEN_LINE=$(python3 -c '
import json, sys
# One streamed assistant message spans several transcript lines (one per
# content block), and every line repeats the usage of that message. Count each
# message once: key by message.id, else the line uuid, else the line itself;
# the last line of a key wins, because it carries the final output_tokens
# (GitHub #635; same rule as ticket-planner/lib/planner-run-telemetry.sh).
usage_by_key = {}
with open(sys.argv[1]) as f:
    for n, line in enumerate(f):
        try:
            msg = json.loads(line)
        except Exception:
            continue
        if not isinstance(msg, dict) or msg.get("type") != "assistant":
            continue
        m = msg.get("message") or {}
        key = m.get("id") or msg.get("uuid") or ("line", n)
        usage_by_key[key] = m.get("usage") or {}
input_t = output_t = cache_read = cache_create = 0
for u in usage_by_key.values():
    input_t += u.get("input_tokens") or 0
    output_t += u.get("output_tokens") or 0
    cache_read += u.get("cache_read_input_tokens") or 0
    cache_create += u.get("cache_creation_input_tokens") or 0
print(f"{input_t}/{output_t}/{cache_read + cache_create}/{cache_read}/{cache_create}")
' "$TRANSCRIPT" 2>/dev/null)
  if [ -n "$TOKEN_LINE" ]; then
    TOKENS=$(echo "$TOKEN_LINE" | cut -d/ -f1-3)
    CACHE_READ=$(echo "$TOKEN_LINE" | cut -d/ -f4)
    CACHE_CREATE=$(echo "$TOKEN_LINE" | cut -d/ -f5)
    ELAPSED=""
    # A start file is used once. Two users (two-user-split P4): fleetd wrote
    # it, in a sticky folder, so this hook cannot remove it. It then leaves
    # its own mark beside it, and a start file with a mark that is not older
    # gives no second elapsed time. Neither step may end the hook: the token
    # lines below are the measurement.
    if [ -f "$START_FILE" ] && [ ! "$START_FILE.used" -ot "$START_FILE" ] && [ -e "$START_FILE.used" ]; then
      :
    elif [ -f "$START_FILE" ]; then
      START_NS=$(cat "$START_FILE" 2>/dev/null || true)
      NOW_NS=$(date +%s%N)
      case "$START_NS" in
      '' | *[!0-9]*) ;;
      *) ELAPSED="|elapsed_ms=$(((NOW_NS - START_NS) / 1000000))" ;;
      esac
      if ! rm -f "$START_FILE" 2>/dev/null; then
        (umask 077 && : >"$START_FILE.used") 2>/dev/null || true
      fi
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|tokens|info|${PHASE}:${TOKENS}${ELAPSED}" >>"$LOG_FILE"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|cache-tokens|info|${PHASE}:${CACHE_READ}/${CACHE_CREATE}" >>"$LOG_FILE"
    echo "tokens logged: ${PHASE} ${TOKENS}" >&2
  fi
fi

# Clean up leftover start files (>5 min old) for this ticket and phase, from
# crashed spawns or SubagentStop hooks that never matched one. Deliberately
# outside the "start file found" branch above: the accumulation this prevents
# is worst exactly when matching keeps failing, which is when the old nested
# placement never ran. Bounded to this ticket+phase; the SessionStart sweep
# (hooks/tmp-sweep.sh) is the host-wide backstop for everything else.
find "$SCRATCH" -maxdepth 1 -name "ticket-auto-${TICKET_ID}-start-${PHASE}-*.ts" -mmin +5 -delete 2>/dev/null || true
find "$SCRATCH" -maxdepth 1 -name "ticket-auto-${TICKET_ID}-start-${PHASE}-*.ts.used" -mmin +5 -delete 2>/dev/null || true

# Best-effort telemetry — never block the agent that triggered this hook.
exit 0
