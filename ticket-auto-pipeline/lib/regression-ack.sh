#!/usr/bin/env bash
# regression-ack.sh — the one way to acknowledge a ticket's Regression Risk
# (GitHub #771). An operator script: a person runs it in a terminal.
#
# Usage: regression-ack.sh <TICKET_ID> [--note "<why>"] [--notes <notes.md>]
#
# It prints every recorded version of the risk that no person has
# acknowledged yet, each with its risk id, then asks on the terminal for the
# id of the last one shown to be typed back. Only a matching answer records
# an acknowledgement, for every version shown.
#
# An acknowledgement appends, in the ticket's local manifest:
#   regression_acks += {risk, provenance: "human", by, at[, note]}
# and writes one `gate-released` outbox event per risk ({provenance: "human",
# gate: "regression-risk", risk}). It never edits notes.md and writes no
# pipeline-log line (nothing follows a run's outcome line); the gate
# (lib/regression-risk.sh check) logs the acknowledgement, with who and when,
# on the next ticket-implement run. With nothing left to acknowledge it is a
# no-op and asks nothing. `by` is TICKET_ACK_BY, else `git config user.name`,
# else $USER.
#
# Who may run it. Two checks, both refused with exit 4:
#   1. CLAUDE_CODE_SESSION_ID, FLEET_WORKER_PID or FLEET_GENERATION is set
#      (an agent session or a fleetd worker).
#   2. There is no controlling terminal: /dev/tty cannot be opened for
#      reading and writing. The prompt is written to and the answer read
#      from /dev/tty, never stdin, so a pipe or a here-string cannot answer.
#      A Claude Code Bash call and a fleetd worker have no terminal.
# There is no flag and no variable that skips either check.
#
# What is shown is what is acknowledged. The text is an agent's, so three
# rules hold for every version before a byte of it reaches the terminal:
#   - Source. The version notes.md has now is read from notes.md, never from
#     the manifest copy. An earlier version is read from the manifest.
#   - Identity. The text about to be shown is hashed with the gate's own
#     function and must give exactly the risk id it is shown under. A
#     manifest entry whose text does not hash to its id is refused.
#   - Plain text. The text must be valid UTF-8 with no control or invisible
#     character (regression_risk_plain). The section as it stands is refused
#     outright when it is not; nothing of it is printed. An earlier version
#     recorded as not plain has no stored text: it is named, its text is
#     said to be withheld, and nothing an agent wrote is printed for it.
# Nothing is cleaned up and then shown. Any check that cannot run (a missing
# tool, a manifest that does not parse) is a refusal.
#
# What this guarantees: an unattended agent run, and an agent that only
# unsets the variables, cannot acknowledge. What it does not: an agent that
# allocates its own pseudo-terminal (script, expect, python pty) and types
# the id can, and so can anything that writes the manifest file directly.
# And a person who tells an agent to do either has delegated the decision.
# The control raises the bar and makes a bypass a deliberate, visible act;
# it is not a sandbox.
#
# REPOS_ROOT comes from the environment, else the ticket's env file, else
# ./CLAUDE.md. When ./CLAUDE.md declares one and the root came from
# elsewhere, the two must agree, and the ticket's manifest must already exist
# under it (lib/operator-root.sh); either miss is exit 3 with nothing
# recorded. The prompt names the manifest the acknowledgement goes into.
#
# Exit: 0 acknowledged or nothing left to acknowledge, 2 usage, 3 notes.md
#       or manifest not usable, or REPOS_ROOT unresolved or disagreeing, 4 agent context or no terminal, 5 no risk on
#       record, 6 the typed id did not match (nothing recorded), 7 the risk
#       text cannot be shown safely or does not match its id, 1 a tool or a
#       write failed. Only exit 0 with acknowledged=true means it is done.
set -eo pipefail

_RA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  _ls_f="$_RA_DIR/lib-sync-check.sh"
  if [ -f "$_ls_f" ]; then
    # shellcheck source=/dev/null
    source "$_ls_f" 2>/dev/null || true
  fi
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi

usage() {
  echo "Usage: regression-ack.sh <TICKET_ID> [--note \"<why>\"] [--notes <notes.md>]" >&2
  exit 2
}
die() {
  local code="$1"
  shift
  echo "regression-ack: $*" >&2
  exit "$code"
}

tid="" note="" notes=""
while [ $# -gt 0 ]; do
  case "$1" in
  --note | --notes)
    [ $# -ge 2 ] || usage
    case "$1" in
    --note) note="$2" ;;
    --notes) notes="$2" ;;
    esac
    shift 2
    ;;
  -*) usage ;;
  *)
    [ -z "$tid" ] || usage
    tid="$1"
    shift
    ;;
  esac
done
[[ "$tid" =~ ^[A-Z]+-[0-9]+$ ]] || usage

# A managed deployment: the dashboard is the one place, and the risk is in
# the plan shown there.
# shellcheck source=human-terminal.sh
source "$_RA_DIR/human-terminal.sh" 2>/dev/null || true
! declare -f managed_refuse >/dev/null 2>&1 ||
  managed_refuse "$tid" "The risk is part of the plan you approve." || exit 4

if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
  die 4 "refusing to run in an agent or fleetd-worker context (CLAUDE_CODE_SESSION_ID/FLEET_WORKER_PID/FLEET_GENERATION set). A person acknowledges a regression risk; run it in a terminal."
fi
# The controlling terminal, opened once for the prompt and the answer.
if ! { exec 9<>/dev/tty; } 2>/dev/null || ! [ -t 9 ]; then
  die 4 "no terminal. A person acknowledges a regression risk by typing its id at the prompt; run this in an interactive terminal."
fi

# shellcheck source=/dev/null
source "$_RA_DIR/manifest-write.sh" || die 1 "manifest-write.sh could not be loaded"
# shellcheck source=/dev/null
source "$_RA_DIR/regression-risk.sh" || die 1 "regression-risk.sh could not be loaded"

# The operator's own words are stored and later logged: plain, one line.
note=$(printf '%s' "$note" | tr '\n\r|' '   ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//') || die 1 "could not read --note"
[ -z "$note" ] || regression_risk_plain "$note" || die 2 "--note holds control or invisible characters"

# REPOS_ROOT: the environment, else the ticket's env file, else ./CLAUDE.md;
# one that disagrees with ./CLAUDE.md is refused, and the manifest must
# already exist under it (lib/operator-root.sh, GitHub #818). Without this an
# exported REPOS_ROOT from another project got a fresh _adhoc manifest
# created there, holding an acknowledgement this project never sees.
# shellcheck source=/dev/null
source "$_RA_DIR/operator-root.sh" || die 1 "operator-root.sh could not be loaded"
operator_resolve_repos_root "regression-ack" "$tid" || exit 3
manifest_path=$(operator_require_manifest "regression-ack" "$tid") || exit 3

# What there is to acknowledge, read and checked (lib/regression-risk.sh).
# Nothing is written before the answer: the section as it stands is recorded
# by the record step, after the confirmation.
_ra_stop() {
  [ "$RR_ACK_RC" -ne 0 ] || return 0
  [ -z "$RR_ACK_MSG" ] || echo "regression-ack: $RR_ACK_MSG" >&2
  exit "$RR_ACK_RC"
}
regression_ack_collect "$tid" "$notes" || true
_ra_stop
notes="$RR_ACK_NOTES"
outstanding=("${RR_ACK_OUTSTANDING[@]}")

if [ "${#outstanding[@]}" -eq 0 ]; then
  already=true
else
  already=false
  id="${RR_ACK_LAST:0:12}"
  {
    echo
    echo "Regression risk for $tid — ${#outstanding[@]} version(s) not acknowledged."
    printf '%s\n' "${RR_ACK_DISPLAY[@]}"
    echo
    [ -z "$RR_ACK_WARN_REMOVED" ] || echo "$RR_ACK_WARN_REMOVED"
    [ -z "$RR_ACK_WARN_STALE" ] || echo "$RR_ACK_WARN_STALE"
    echo "Recording in: $manifest_path (REPOS_ROOT from the $OPERATOR_ROOT_SOURCE)"
    printf 'Type %s to acknowledge everything shown above (anything else aborts): ' "$id"
  } >&9
  answer=""
  IFS= read -r answer <&9 || answer=""
  # Blanks at the two ends are dropped; a blank inside is another answer.
  answer="${answer#"${answer%%[![:space:]]*}"}"
  answer="${answer%"${answer##*[![:space:]]}"}"
  answer=$(printf '%s' "$answer" | tr 'A-F' 'a-f') || answer=""
  [ "$answer" = "$id" ] || die 6 "not acknowledged — the id typed did not match. Nothing was recorded."

  by="${TICKET_ACK_BY:-}"
  [ -n "$by" ] || by=$(git config user.name 2>/dev/null || true)
  [ -n "$by" ] || by="${USER:-unknown}"

  # Re-reads notes.md, records the section, acknowledges every version shown
  # and writes one gate-released event per version.
  regression_ack_record "$tid" "$by" "$note" "" "${outstanding[@]}" || true
  _ra_stop
  for ((i = 0; i < RR_ACK_EVENTS_FAILED; i++)); do
    echo "regression-ack: outbox event not written (the manifest fact stands)" >&2
  done
fi

# The summary reads the manifest back. Its values are printed only when
# plain; the manifest is a file others can write.
ack=$(regression_risk_ack_json "$tid") || die 1 "the manifest for $tid could not be read back"
[ -n "$ack" ] || die 1 "no human acknowledgement is on record for $tid"
_field() {
  local v
  v=$(jq -r --arg f "$1" '.[$f] // "" | tostring' <<<"$ack" 2>/dev/null) || v=""
  if regression_risk_plain "$v" && [[ "$v" != *$'\n'* ]]; then printf '%s' "$v"; else printf '?'; fi
}
risk_out=$(_field risk)
echo "risk=${risk_out:0:12}"
echo "acknowledged=true"
echo "already_acknowledged=$already"
echo "acknowledged_versions=${#outstanding[@]}"
echo "provenance=$(_field provenance)"
echo "by=$(_field by)"
echo "at=$(_field at)"
echo "Re-run /ticket-auto $tid (or /ticket-implement $tid) to continue."
