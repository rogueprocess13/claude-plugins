#!/usr/bin/env bash
# ticket-approve: the sole actuator for human approval (tracker-approval-
# by-script). An operator script: a person runs it in their own terminal.
#
#   bash ~/.claude/skills/ticket-approve/approve.sh <TICKET-ID>
#
# Run it from the tickets root. REPOS_ROOT comes from the environment, else
# the ticket's env file, else ./CLAUDE.md. When ./CLAUDE.md declares one and
# the root came from elsewhere, the two must agree, and the ticket's manifest
# must already exist under the root (lib/operator-root.sh; else exit 3,
# nothing recorded). The prompt names the manifest the approval goes into.
#
# It shows the ticket and its current stage on the controlling terminal and
# asks for the ticket id to be typed back. Only a matching answer runs
# `flow.sh <TID> human-approve --provenance human` (Approve -> Ready,
# manifest approved: true / approval_provenance: human) and, when the
# manifest carries the needs-info flag, `flow.sh <TID> needs-info-resolved`.
# Applying the (now unread) `approved` label in the tracker's own UI does not
# approve a ticket: only this script does.
#
# The approval is of a specific plan (lib/plan-binding.sh). The prompt shows
# the plan's short id (12 hex) and its files; right after flow.sh it records
# `approved_plan` (type, and per file the relative path, byte size and
# sha256 of the content with task checkboxes unticked). Every reader of a
# person's approval checks the plan on disk against it: appends pass, any
# other change holds the ticket (PLAN_CHANGED_SINCE_APPROVAL) until a person
# runs this again. No plan, or one that cannot be hashed or shown as plain
# text, is a refusal (exit 7).
#
# One stop for the plan and its Regression Risk (one-approval-action). Before
# the question the prompt also shows, for reading only, the `## Blast Radius`
# targets and the Verification Plan rows notes.md holds (at most 12 rows
# each, a row cut at 160 characters, a row that is not plain text replaced by
# a fixed line), then the plan, and last every version of the ticket's
# Regression Risk no person has acknowledged, in full. With a risk on screen
# the answer to type is the 12-character id of the last version shown, as
# lib/regression-ack.sh asks, not the ticket id. That one answer records the
# approval, the plan binding and one acknowledgement for each version shown
# and for no other (the same manifest record and `gate-released` event
# regression-ack.sh writes, same idempotency key, plus `via: "approve"`).
# Nothing is written before the answer; a plan, a risk section or a list of
# versions that changed while on screen records nothing (exit 6).
# A risk that cannot be read or shown as plain text is never acknowledged
# here: the prompt says so, asks for the ticket id and approves the plan
# only. A ticket already approved for its plan is shown and asked nothing
# about a risk. In both cases the output names regression-ack.sh, which stays
# the way to acknowledge a risk outside this prompt.
# Output: regression_risk=none|acknowledged|outstanding|withheld,
# regression_risk_versions=<n>, and regression_ack_event=written|failed when
# an acknowledgement was attempted.
# Wording only (auto-mode-no-complexity-hold D5): when the ticket's effective
# mode is `auto` (lib/autonomy.sh over its pipeline log; no log, no mode line
# or no autonomy.sh reads as manual), the closing line for `outstanding` or
# `withheld` and the exit-20 message say the risk is recorded and does not
# block the ticket, and name no acknowledgement command: in that mode the
# Regression Risk check does not wait for one. Keys, values, exit codes and
# what is written are the same in every mode.
#
# Who may run it (lib/human-terminal.sh), both refused with exit 4:
#   1. CLAUDE_CODE_SESSION_ID, FLEET_WORKER_PID or FLEET_GENERATION is set
#      (an agent session or a fleetd worker).
#   2. There is no controlling terminal. The prompt is written to and the
#      answer read from /dev/tty, never stdin.
# There is no flag and no variable that skips either check, and flow.sh and
# the manifest writer apply the same refusal for provenance human, so calling
# them directly is no way round. The /ticket-approve skill therefore does not
# run this script: it prints the command for the person to run.
#
# What this guarantees: an unattended agent run, and an agent that only
# unsets the variables, cannot record a human approval. What it does not: a
# process that allocates its own pseudo-terminal and types the id can, and so
# can anything that writes the manifest file directly. Closing that needs a
# store the agent cannot write. The plan binding does not change that: the
# manifest, the record in it included, is still a file an agent can write.
# It binds the approval to one plan version and makes a later rewrite of
# that plan visible and blocking.
#
# Control facts (control-recorded-facts, slice 3). All of this runs only
# when a fleetd with FLEET_CONTROL_FACTS=true is running now: fleetd writes
# <control root>/control-facts.on (its pid and start time) at start and
# removes it at exit. The control root is found as fleetd finds its state
# directory (lib/control-facts.sh control_facts_control_root:
# FLEET_CONTROL_STATE_DIR, else FLEET_STATE_DIR, else FLEETD_WORKSPACE, else
# REPOS_ROOT). With the flag off the only extra work is one stat of that
# file; a stale file (a crash) names a dead or other process and changes
# nothing. With a live switch:
#   - a worker of this ticket running now (CONTROL_WORKER_RUNNING=1 in its
#     facts file), checked before the question and again after the answer:
#     nothing is recorded, one line says to run this again after the worker
#     finishes, exit 21;
#   - before the plan is shown, fleetd/terminal_decision.py plan-id takes the
#     plan's plan-v1 id (found through plugin_root fleet-controller);
#   - after a fresh approval is recorded, terminal_decision.py plan-approval
#     --expect-content-id <that id> records the person's decision in the
#     decision ledger from this terminal; a plan that differs from the one
#     shown records nothing (PLAN_CHANGED). Output
#     `control_decision=recorded` or `control_decision=failed` (and one
#     stderr line); no fleet-controller, no python3 or no ledger directory:
#     nothing printed. The approval in the manifest stands either way, and
#     the gate's rule is unchanged.
#   - open questions (slice 4b, design D3): terminal_decision.py questions
#     lists the open [needs-human] questions fleetd counts (key prefix and
#     text, marked "no longer an open bullet in notes.md" when no open
#     bullet carries it) above the question. A fresh approval's decision
#     carries those prefixes (--questions/--expect-keys) and writes
#     questions_ack {at, keys} into the manifest. On a ticket already
#     approved for this plan, when the facts file's CONTROL_OPEN_UNRELEASED
#     or the manifest's questions_unreleased is above 0, it does not stop at
#     "already approved": it shows the questions, asks the usual question
#     (the ticket id), records a question-release decision (plan-approval
#     --release) and always questions_ack, with no flow.sh trigger and no
#     second human-approved event (#767). An empty list writes an empty
#     questions_ack (clears the gate's count) without asking. A list that
#     changed while on screen records no decision and no questions_ack.
#     Output `questions_released=<n>` (the prefixes acknowledged) when the
#     step ran. A list that cannot be read releases nothing (one line).
# Not a security boundary: fleetd, its workers and the person are one Linux
# user.
#
# Exit: 0 approved (or already approved for this exact plan), 1 usage,
#       2 flow.sh or a library not found, 3 REPOS_ROOT unresolved or disagreeing with
#       ./CLAUDE.md, or no manifest for the ticket under it,
#       4 agent context or no terminal, 5 the manifest does not show the
#       approval after the write, 6 the typed id did not match or the plan
#       changed while on screen (nothing recorded), 7 no plan, or one that
#       cannot be hashed or shown (nothing recorded), 8 the plan binding
#       could not be recorded (the ticket stays held), 20 the plan is
#       approved but the Regression Risk acknowledgement was not recorded
#       (run lib/regression-ack.sh), 21 a worker of the ticket is running
#       under a flag-on fleetd (nothing recorded), else flow.sh's code.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  for _ls_f in "$SCRIPT_DIR/../lib/lib-sync-check.sh" "$SCRIPT_DIR/../../lib/lib-sync-check.sh"; do
    if [ -f "$_ls_f" ]; then
      # shellcheck source=/dev/null
      source "$_ls_f" 2>/dev/null || true
      break
    fi
  done
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi
LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"

usage() {
  echo "Usage: $0 <TICKET-ID>" >&2
  exit 1
}

TICKET_ID="${1:-}"
[ -n "$TICKET_ID" ] || usage
[ $# -eq 1 ] || usage
[[ "$TICKET_ID" =~ ^[A-Z]+-[0-9]+$ ]] || usage

# ── A person, at a terminal ─────────────────────────────────────────────────
# First, before anything is read or written. A missing library is a refusal.
source "$LIB_DIR/human-terminal.sh" 2>/dev/null ||
  source "$SCRIPT_DIR/../../lib/human-terminal.sh" 2>/dev/null || {
  echo "ticket-approve: lib/human-terminal.sh not found — reinstall the plugin" >&2
  exit 2
}
# A managed deployment: the dashboard is the one place (an older synced
# library has no such function; what is recorded here then counts nowhere).
! declare -f managed_refuse >/dev/null 2>&1 || managed_refuse "$TICKET_ID" || exit 4
human_terminal_require "ticket-approve" "approve $TICKET_ID" || exit 4

source "$LIB_DIR/manifest-write.sh"

# REPOS_ROOT in a person's own shell: the environment, else the ticket's env
# file, else the project CLAUDE.md in the current directory. A root that
# disagrees with ./CLAUDE.md is refused (lib/operator-root.sh, GitHub #818):
# a REPOS_ROOT left exported from another project would record the approval
# there while this project's ticket stays held.
source "$LIB_DIR/operator-root.sh" 2>/dev/null ||
  source "$SCRIPT_DIR/../../lib/operator-root.sh" 2>/dev/null || {
  echo "ticket-approve: lib/operator-root.sh not found — reinstall the plugin" >&2
  exit 2
}
operator_resolve_repos_root "ticket-approve" "$TICKET_ID" || exit 3

# ── Resolve flow.sh (standard _flow_sh pattern, lib/skill-preamble-auto.md) ─
# FLOW_SH, if already set by the caller (tests), is respected as-is.

if [ -z "${FLOW_SH:-}" ]; then
  FLOW_SH="$HOME/.claude/skills/ticket-flow/flow.sh"
  if [ ! -f "$FLOW_SH" ]; then
    source "$LIB_DIR/plugin-cache.sh" 2>/dev/null ||
      source "$SCRIPT_DIR/../../lib/plugin-cache.sh" 2>/dev/null || true
    FLOW_SH=$(tap_cache_find ticket-auto-pipeline skills/ticket-flow/flow.sh 2>/dev/null || true)
  fi
fi
if [ -z "$FLOW_SH" ] || [ ! -f "$FLOW_SH" ]; then
  echo "ticket-approve: flow.sh not found — reinstall the plugin" >&2
  exit 2
fi

# The manifest must already exist under the resolved root (GitHub #818). A
# ticket held at the gate always has one: flow.sh wrote it on the way there,
# for a planned and an ad-hoc ticket alike. A missing one means the wrong
# root, so it is an error here, never a create.
MANIFEST_PATH=$(operator_require_manifest "ticket-approve" "$TICKET_ID") || exit 3

# ── Control facts switch (control-recorded-facts, slice 3) ──────────────────
# One stat of <control root>/control-facts.on; everything below that reads
# control state runs only when it names a live flag-on fleetd (header).
CF_LIVE="false"
CF_ROOT=""
source "$LIB_DIR/control-facts.sh" 2>/dev/null ||
  source "$SCRIPT_DIR/../../lib/control-facts.sh" 2>/dev/null || true
if declare -f control_facts_control_root >/dev/null 2>&1; then
  CF_ROOT=$(control_facts_control_root "${REPOS_ROOT:-}") || CF_ROOT=""
  if [ -n "$CF_ROOT" ] && [ -f "$CF_ROOT/control-facts.on" ] &&
    control_facts_switch_live "$CF_ROOT/control-facts.on"; then
    CF_LIVE="true"
  fi
fi

# One approval is one fact (GitHub #767). flow.sh emits an event on every
# invocation by design, so a second /ticket-approve on a ticket this script
# already approved used to write a second `human-approved` record with a new
# idem key. When the manifest already records exactly what this run would
# write — approved, by a human, at Ready — there is nothing to approve:
# report it and fire nothing. Anything that ends the approval (re-claim,
# /ticket-reject, implement-complete) clears the fact or moves the stage, so a
# real re-approval after a re-hold still fires, and a human approving over a
# policy approval still records the new provenance. A manifest still holding
# a pending_event (an earlier emit failed) goes through flow.sh, which
# replays it.
# ── The plan being approved (lib/plan-binding.sh) ───────────────────────────
# A person approves a specific plan. It is found the way the gate finds it
# (the log's artifact record, then simple-fix.md, then the change dir, from
# the current directory), hashed, and shown by its short id and file list.
# No plan, a plan that cannot be hashed, or a file name that is not plain
# text is a refusal: nothing is recorded.
source "$LIB_DIR/plan-binding.sh" 2>/dev/null ||
  source "$SCRIPT_DIR/../../lib/plan-binding.sh" 2>/dev/null || {
  echo "ticket-approve: lib/plan-binding.sh not found — reinstall the plugin" >&2
  exit 2
}
source "$LIB_DIR/log-dir.sh" 2>/dev/null ||
  source "$SCRIPT_DIR/../../lib/log-dir.sh" 2>/dev/null || true
_plan_args=()
if declare -f ticket_log_dir_or >/dev/null 2>&1; then
  _plan_log="$(ticket_log_dir_or "$PWD/logs")/${TICKET_ID}-pipeline.log"
else
  _plan_log="$PWD/logs/${TICKET_ID}-pipeline.log"
fi
[ ! -f "$_plan_log" ] || _plan_args=(--log-file "$_plan_log")
_p_rc=0
PLAN_RECORD=$(plan_binding_compute "$TICKET_ID" "${_plan_args[@]}") || _p_rc=$?
case "$_p_rc" in
0) ;;
12)
  echo "ticket-approve: no plan artifact found for $TICKET_ID (simple-fix.md in its ticket dir, or its openspec change dir). Run this from the tickets root. Nothing was recorded." >&2
  exit 7
  ;;
2)
  echo "ticket-approve: the plan for $TICKET_ID could not be resolved or hashed (more than one match, or no sha256 tool). Nothing was recorded." >&2
  exit 7
  ;;
3)
  echo "ticket-approve: the plan for $TICKET_ID holds an entry that is not a regular file (a symlink or a device). Nothing was recorded." >&2
  exit 7
  ;;
4)
  echo "ticket-approve: the pipeline log for $TICKET_ID names another plan than the one in its ticket dir or change dir. Find out which is the plan and remove the other, then run this again. Nothing was recorded." >&2
  exit 7
  ;;
*)
  echo "ticket-approve: the plan for $TICKET_ID could not be found (rc $_p_rc). Nothing was recorded." >&2
  exit 7
  ;;
esac
plan_binding_names_plain "$PLAN_RECORD" || {
  echo "ticket-approve: a file or directory name in the plan for $TICKET_ID is not plain text: it holds control or invisible characters, a pipe or a tab, or is not valid UTF-8. Such a name can hide what a terminal shows, so nothing is displayed and nothing is recorded. Have it renamed, then run this again." >&2
  exit 7
}
PLAN_ID=$(plan_binding_short_id "$PLAN_RECORD")

ALREADY_APPROVED="false"
_pending=$(get_ticket_manifest_field "$TICKET_ID" pending_event 2>/dev/null || true)
# ...and only while the plan recorded with that approval is the plan as it
# stands, byte for byte: a plan that changed since, even only by appended
# bytes, or an approval from before plan binding, is approved again.
if { [ -z "$_pending" ] || [ "$_pending" = "null" ]; } &&
  [ "$(get_ticket_manifest_field "$TICKET_ID" approved 2>/dev/null || true)" = "true" ] &&
  [ "$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null || true)" = "human" ] &&
  [ "$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null || true)" = "Ready" ] &&
  plan_binding_matches_exactly "$TICKET_ID" "${_plan_args[@]}"; then
  ALREADY_APPROVED="true"
fi

# ── Confirmation ────────────────────────────────────────────────────────────
# Asked whenever this run would change anything: the approval itself, or the
# needs-info clear below. The stage is the manifest's; it is printed only
# when it is a plain word.
NEEDS_INFO_SET="false"
if declare -f ticket_dispatch_blocked_by_flags >/dev/null 2>&1 &&
  ticket_dispatch_blocked_by_flags "$TICKET_ID" 2>/dev/null; then
  NEEDS_INFO_SET="true"
fi

# ── The Regression Risk (lib/regression-risk.sh) ────────────────────────────
# Read-only here: what there is to acknowledge, checked for display. RISK_MODE
#   none      nothing is waiting for a person
#   ack       every waiting version can be shown; this run may acknowledge them
#   withheld  a risk is waiting and cannot be read or shown: never acknowledged
#             here, the approval is of the plan only
declare -f regression_ack_collect >/dev/null 2>&1 ||
  source "$LIB_DIR/regression-risk.sh" 2>/dev/null || true
declare -f regression_ack_collect >/dev/null 2>&1 ||
  source "$SCRIPT_DIR/../../lib/regression-risk.sh" 2>/dev/null || true
if ! declare -f regression_ack_collect >/dev/null 2>&1 || ! declare -f regression_ack_record >/dev/null 2>&1; then
  echo "ticket-approve: lib/regression-risk.sh not found or out of date — reinstall the plugin" >&2
  exit 2
fi
RISK_MODE="none"
RISK_N=0
RISK_ANSWER=""
_risk_ids=()
_cr=0
regression_ack_collect "$TICKET_ID" 2>/dev/null || _cr=$?
if [ "$_cr" -eq 0 ]; then
  RISK_N=${#RR_ACK_OUTSTANDING[@]}
  if [ "$RISK_N" -gt 0 ]; then
    RISK_ANSWER="${RR_ACK_LAST:0:12}"
    if [ "${RR_ACK_WITHHELD:-1}" -eq 0 ] && [[ "$RISK_ANSWER" =~ ^[0-9a-f]{12}$ ]]; then
      RISK_MODE="ack"
      _risk_ids=("${RR_ACK_OUTSTANDING[@]}")
    else
      RISK_MODE="withheld"
    fi
  fi
elif [ "$_cr" -eq 7 ]; then
  # The section or a recorded version is not plain, or does not match its id.
  RISK_MODE="withheld"
elif [ "$_cr" -ne 5 ]; then
  # It could not be read (no notes.md, a manifest in another shape). Silent
  # only when the manifest shows no risk waiting; a manifest that cannot be
  # asked counts as one waiting.
  _open=$(jq -r '[(.regression_acks // [])[] | select(.provenance == "human") | .risk] as $a
    | [(.regression_risks // [])[] | .risk | select(. as $r | $a | index($r) | not)] | length' \
    "$MANIFEST_PATH" 2>/dev/null) || _open=""
  if [ "$_open" != "0" ]; then
    RISK_MODE="withheld"
    [[ ! "$_open" =~ ^[0-9]+$ ]] || RISK_N="$_open"
  fi
fi
# The effective mode, for the closing text only (see the header). Read-only,
# and never an input to what is asked, recorded or returned.
RISK_TEXT_MODE="manual"
if [ -f "$_plan_log" ]; then
  declare -f autonomy_effective >/dev/null 2>&1 ||
    source "$LIB_DIR/autonomy.sh" 2>/dev/null ||
    source "$SCRIPT_DIR/../../lib/autonomy.sh" 2>/dev/null || true
  if declare -f autonomy_effective >/dev/null 2>&1; then
    RISK_TEXT_MODE=$(autonomy_effective "$_plan_log") || RISK_TEXT_MODE="manual"
  fi
fi
RISK_OUT="none"
RISK_EVENT=""
ACK_FAILED="false"
case "$RISK_MODE" in
ack | withheld) RISK_OUT="outstanding" ;;
esac
[ "$ALREADY_APPROVED" = "true" ] || [ "$RISK_MODE" != "withheld" ] || RISK_OUT="withheld"

# _shown_row <text> — the row as the prompt shows it: the fixed line when it
# is not plain text, cut at 160 characters, else as it is.
_shown_row() {
  local l="$1" c _i
  if ! regression_risk_plain "$l" || [[ "$l" == *$'\t'* ]] || [[ "$l" == *$'\n'* ]]; then
    printf '%s' "  (row not shown: not plain text)"
    return 0
  fi
  if [ "${#l}" -gt 160 ]; then
    c="${l:0:157}"
    # A cut in a byte-counting locale may split a character: step back.
    for _i in 1 2 3; do
      regression_risk_plain "$c" && break
      c="${c%?}"
    done
    l="$c..."
    regression_risk_plain "$l" || l="  (row not shown: not plain text)"
  fi
  printf '%s' "$l"
}

# _reading_rows <notes-parse|vplan-parse> <ticket-dir> — the rows mode of the
# existing parser, in a child shell (notes-parse.sh sets shell options and
# SCRIPT_DIR when sourced). Prints nothing when there is nothing to show.
_reading_rows() {
  local lib="$1" dir="$2" f out
  for f in "$LIB_DIR/$lib.sh" "$SCRIPT_DIR/../../lib/$lib.sh"; do
    [ -f "$f" ] || continue
    if [ "$lib" = "notes-parse" ]; then
      out=$(bash -c 'source "$1" 2>/dev/null; declare -f get_blast_radius_targets >/dev/null 2>&1 || exit 3; get_blast_radius_targets "$2"' \
        _ "$f" "$dir" 2>/dev/null) || continue
    else
      out=$(bash -c 'source "$1" 2>/dev/null; declare -f vplan_rows >/dev/null 2>&1 || exit 3; vplan_rows' \
        _ "$f" <"$dir/notes.md" 2>/dev/null) || continue
    fi
    printf '%s' "$out"
    return 0
  done
  return 0
}

# _reading_lines — fills _reading with the Blast Radius targets and the
# Verification Plan rows of notes.md: at most 12 of each, then a count of the
# rest. A missing notes.md or section adds nothing. For reading only: neither
# is bound by the approval.
_reading=()
_reading_lines() {
  local dir rows row n shown a b c d
  dir=$(resolve_ticket_dir "$TICKET_ID" . 2>/dev/null) || dir=""
  [ -n "$dir" ] || return 0
  if ! wz_view "$dir/notes.md"; then
    _reading+=("notes.md could not be read: its Blast Radius targets and Verification Plan rows are not shown")
    return 0
  fi
  [ -f "$dir/notes.md" ] && [ -r "$dir/notes.md" ] || return 0
  rows=$(_reading_rows notes-parse "$dir") || rows=""
  if [ -n "$rows" ]; then
    n=$(grep -c '' <<<"$rows") || n=0
    _reading+=("Blast radius (notes.md), $n target(s):")
    shown=0
    while IFS= read -r row; do
      [ "$shown" -lt 12 ] || break
      a="${row%%$'\t'*}" row="${row#*$'\t'}"
      b="${row%%$'\t'*}" row="${row#*$'\t'}"
      c="${row%%$'\t'*}" d="${row#*$'\t'}"
      _reading+=("$(_shown_row "  $a: risk ${b:--}, d=1 ${c:--}, d=2 ${d:--}")")
      shown=$((shown + 1))
    done <<<"$rows"
    [ "$n" -le 12 ] || _reading+=("  +$((n - 12)) more in notes.md")
  fi
  rows=$(_reading_rows vplan-parse "$dir") || rows=""
  if [ -n "$rows" ]; then
    n=$(grep -c '' <<<"$rows") || n=0
    _reading+=("Verification Plan (notes.md), $n row(s):")
    shown=0
    while IFS= read -r row; do
      [ "$shown" -lt 12 ] || break
      a="${row%%$'\t'*}" row="${row#*$'\t'}"
      b="${row%%$'\t'*}" c="${row#*$'\t'}"
      _reading+=("$(_shown_row "  ${a:--}. $b (verifiable: $c)")")
      shown=$((shown + 1))
    done <<<"$rows"
    [ "$n" -le 12 ] || _reading+=("  +$((n - 12)) more in notes.md")
  fi
  return 0
}

# The facts directory name is control_state's `facts` kind (ticket-facts);
# test_facts_consumers.py holds the two equal.
CF_FACTS_KIND_DIR="ticket-facts"

# ── Open questions (control-recorded-facts slice 4b, design D3) ─────────────
# Only with a live switch. CF_QNEED: fleetd's facts file counts open
# [needs-human] questions no person has released (CONTROL_OPEN_UNRELEASED),
# or the gate wrote questions_unreleased into the manifest when it held on
# them. On a ticket already approved that is not "nothing to do": this run
# shows the questions and records their release (CF_RELEASE) instead of
# stopping at "already approved".
CF_QNEED="false"
CF_RELEASE="false"
if [ "$CF_LIVE" = "true" ]; then
  if FLEET_CONTROL_FACTS_DIR="$CF_ROOT/$CF_FACTS_KIND_DIR" control_facts_load "$TICKET_ID" 2>/dev/null &&
    [[ "${CONTROL_OPEN_UNRELEASED:-}" =~ ^[0-9]+$ ]] && [ "$CONTROL_OPEN_UNRELEASED" -gt 0 ]; then
    CF_QNEED="true"
  fi
  _cf_qu_rc=0
  _cf_qu=$(get_ticket_manifest_field "$TICKET_ID" questions_unreleased 2>/dev/null) || _cf_qu_rc=$?
  # Refused (two-user deployment): the count is not known, so it is not zero.
  ! manifest_refused "$_cf_qu_rc" || CF_QNEED="true"
  if [[ "$_cf_qu" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$_cf_qu))" -gt 0 ]; then
    CF_QNEED="true"
  fi
fi

# A worker of this ticket running now under a flag-on fleetd: an approval
# made now is recorded by nothing (control-recorded-facts D3). Checked before
# the question and again after the answer. Exit 21 (not 9: flow.sh's
# generation-fence exit 9 passes through this script).
_cf_worker_running() {
  [ "$CF_LIVE" = "true" ] || return 1
  { [ "$ALREADY_APPROVED" != "true" ] || [ "$NEEDS_INFO_SET" = "true" ] || [ "$CF_QNEED" = "true" ]; } || return 1
  FLEET_CONTROL_FACTS_DIR="$CF_ROOT/$CF_FACTS_KIND_DIR" control_facts_load "$TICKET_ID" || return 1
  [ "$CONTROL_WORKER_RUNNING" = "1" ]
}
if _cf_worker_running; then
  echo "ticket-approve: a worker of $TICKET_ID is running; run approve.sh again after it finishes. Nothing was recorded." >&2
  exit 21
fi

# The ledger entry and the plan it will bind to (design D5), only with a live
# switch, for a fresh approval or a question release: fleetd's
# terminal_decision.py, found through plugin_root fleet-controller, and the
# plan's plan-v1 id taken now, before the plan is shown, so the decision
# recorded later names the plan the person read (`--expect-content-id`; a
# plan changed since records nothing).
CF_TD=""
CF_EXPECT=""
_cd_args=()
if [ "$CF_LIVE" = "true" ] && { [ "$ALREADY_APPROVED" != "true" ] || [ "$CF_QNEED" = "true" ]; }; then
  _cd_root=""
  declare -f plugin_root >/dev/null 2>&1 ||
    source "$LIB_DIR/plugin-root.sh" 2>/dev/null ||
    source "$SCRIPT_DIR/../../lib/plugin-root.sh" 2>/dev/null || true
  if declare -f plugin_root >/dev/null 2>&1; then
    _cd_root=$(plugin_root fleet-controller 2>/dev/null) || _cd_root=""
  fi
  if [ -n "$_cd_root" ] && [ -f "$_cd_root/fleetd/terminal_decision.py" ] &&
    command -v python3 >/dev/null 2>&1 && declare -f kv_read >/dev/null 2>&1; then
    CF_TD="$_cd_root/fleetd/terminal_decision.py"
    # The plan this run bound (its record above), so the ledger's decision
    # names the same content; fleetd matches it against the plan it reads.
    _cd_type=$(jq -r '.type // empty' <<<"$PLAN_RECORD" 2>/dev/null) || _cd_type=""
    _cd_dir=$(jq -r '.dir // empty' <<<"$PLAN_RECORD" 2>/dev/null) || _cd_dir=""
    case "$_cd_type" in
    simple-fix) [ -z "$_cd_dir" ] || _cd_args=(--ticket-dir "$_cd_dir" --plan simple-fix) ;;
    openspec)
      _cd_tdir=""
      if declare -f resolve_ticket_dir >/dev/null 2>&1; then
        _cd_tdir=$(resolve_ticket_dir "$TICKET_ID" 2>/dev/null) || _cd_tdir=""
      fi
      [ -z "$_cd_tdir" ] || [ -z "$_cd_dir" ] ||
        _cd_args=(--ticket-dir "$_cd_tdir" --plan openspec --change-dir "$_cd_dir")
      ;;
    esac
    _cd_out=$(python3 "$CF_TD" plan-id --ticket "$TICKET_ID" \
      --repos-root "${REPOS_ROOT:-}" "${_cd_args[@]}" 2>/dev/null) || _cd_out=""
    CONTENT_ID=""
    kv_read CONTENT_ID <<<"$_cd_out" || true
    [[ "$CONTENT_ID" =~ ^[A-Za-z0-9:._-]{8,128}$ ]] && CF_EXPECT="$CONTENT_ID"
  fi
fi

# _cf_questions_list — runs terminal_decision.py questions for the ticket and
# sets CF_Q_KEYS (the comma-separated prefixes), CF_Q_N (how many) and
# CF_Q_SHOWN (one display line per question: the prefix, then the text, cut
# like any other row; marked when no open bullet in notes.md carries it).
# Its output is read as text, never run. rc 1 when it cannot be listed.
CF_Q_KEYS=""
CF_Q_N=0
CF_Q_SHOWN=()
_cf_questions_list() {
  local out QUESTIONS="" KEYS="" line rest prefix mark text n=0
  CF_Q_KEYS=""
  CF_Q_N=0
  CF_Q_SHOWN=()
  [ -n "$CF_TD" ] || return 1
  # The workspace here, in the tickets root, as plan-approval's own check
  # of the listed keys reads it (`--ticket-dir`): both read one notes.md.
  local tdir="" tdir_args=()
  tdir=$(resolve_ticket_dir "$TICKET_ID" . 2>/dev/null) || tdir=""
  [ -z "$tdir" ] || tdir_args=(--ticket-dir "$tdir")
  out=$(python3 "$CF_TD" questions --ticket "$TICKET_ID" --repos-root "${REPOS_ROOT:-}" \
    "${tdir_args[@]}" --facts-dir "$CF_ROOT/$CF_FACTS_KIND_DIR" 2>/dev/null) || return 1
  kv_read QUESTIONS KEYS <<<"$out" || true
  [[ "$QUESTIONS" =~ ^[0-9]{1,6}$ ]] || return 1
  [[ "$KEYS" =~ ^([0-9a-f]{12}(,[0-9a-f]{12})*)?$ ]] || return 1
  while IFS= read -r line; do
    case "$line" in
    Q$'\t'*) ;;
    *) continue ;;
    esac
    rest="${line#Q$'\t'}"
    prefix="${rest%%$'\t'*}" rest="${rest#*$'\t'}"
    mark="${rest%%$'\t'*}" text="${rest#*$'\t'}"
    [[ "$prefix" =~ ^[0-9a-f]{12}$ ]] || return 1
    case "$mark" in
    answered | stored) CF_Q_SHOWN+=("$(_shown_row "  $prefix  $text (no longer an open bullet in notes.md)")") ;;
    prefix) CF_Q_SHOWN+=("  $prefix (no longer an open bullet in notes.md)") ;;
    *) CF_Q_SHOWN+=("$(_shown_row "  $prefix  $text")") ;;
    esac
    n=$((n + 1))
  done <<<"$out"
  [ "$n" -eq "$QUESTIONS" ] || return 1
  CF_Q_KEYS="$KEYS"
  CF_Q_N="$n"
  return 0
}

# _cf_keys_sorted <comma list> — the prefixes one per line, sorted.
_cf_keys_sorted() { printf '%s\n' "${1//,/$'\n'}" | LC_ALL=C sort | grep -v '^$' || true; }

CF_Q_LISTED="false"
CF_Q_OUT=""
if [ -n "$CF_TD" ]; then
  if _cf_questions_list; then
    CF_Q_LISTED="true"
  elif [ "$CF_QNEED" = "true" ]; then
    echo "ticket-approve: the open questions of $TICKET_ID could not be listed (fleet-controller's terminal_decision.py questions failed); no question is released by this run." >&2
  fi
elif [ "$CF_QNEED" = "true" ]; then
  echo "ticket-approve: the open questions of $TICKET_ID could not be listed (fleet-controller's terminal_decision.py or python3 not found); no question is released by this run." >&2
fi
# A ticket already approved with questions waiting: release them (a list to
# show), or, when fleetd's list is empty, clear the gate's count with an
# empty questions_ack (fleetd releases nothing from an empty list).
if [ "$ALREADY_APPROVED" = "true" ] && [ "$CF_QNEED" = "true" ] && [ "$CF_Q_LISTED" = "true" ]; then
  if [ "$CF_Q_N" -gt 0 ]; then
    CF_RELEASE="true"
  else
    echo "ticket-approve: no open question of $TICKET_ID is waiting for a release; the gate's count is cleared."
    _qa_rc=0
    set_ticket_questions_ack "$TICKET_ID" "" || _qa_rc=$?
    if [ "$_qa_rc" -eq 0 ]; then
      CF_Q_OUT="0"
    else
      echo "ticket-approve: questions_ack could not be written (exit $_qa_rc)." >&2
    fi
  fi
fi

if [ "$ALREADY_APPROVED" != "true" ] || [ "$NEEDS_INFO_SET" = "true" ] || [ "$CF_RELEASE" = "true" ]; then
  _stage=$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null || true)
  [[ "$_stage" =~ ^[A-Za-z]+$ ]] || _stage="unknown"
  _lines=("Approve $TICKET_ID — current stage: $_stage.")
  _lines+=("Recording in: $MANIFEST_PATH (REPOS_ROOT from the $OPERATOR_ROOT_SOURCE)")
  if [ "$ALREADY_APPROVED" = "true" ] && [ "$CF_RELEASE" = "true" ]; then
    _lines+=("It is already approved. This releases its open questions below, so the gate can pass.")
    [ "$NEEDS_INFO_SET" != "true" ] || _lines+=("It also clears the needs-info flag.")
  elif [ "$ALREADY_APPROVED" = "true" ]; then
    _lines+=("It is already approved. This clears its needs-info flag.")
  else
    _lines+=("This records your approval of its plan and moves it to Ready.")
    [ "$_stage" = "Approve" ] || _lines+=("Note: it is not at the Approve stage. Check that this is the ticket you mean.")
    [ "$NEEDS_INFO_SET" != "true" ] || _lines+=("It also clears the needs-info flag.")
  fi
  # What the person is deciding on, in this order: blast radius, Verification
  # Plan, the plan, and last the Regression Risk, directly above the question.
  # None of it on the already-approved path: that prompt is about needs-info.
  _expect="$TICKET_ID"
  if [ "$ALREADY_APPROVED" != "true" ]; then
    _reading_lines || true
    [ "${#_reading[@]}" -eq 0 ] || _lines+=("${_reading[@]}")
  fi
  _lines+=("Plan: $(jq -r '.type' <<<"$PLAN_RECORD") $PLAN_ID in $(jq -r '.dir' <<<"$PLAN_RECORD"), $(jq -r '.files | length' <<<"$PLAN_RECORD") file(s):")
  while IFS= read -r _pl; do
    _lines+=("  $_pl")
  done < <(jq -r '.files[] | "\(.path) (\(.size) bytes)"' <<<"$PLAN_RECORD")
  [ "$ALREADY_APPROVED" = "true" ] || _lines+=("Your approval is bound to this plan: a later edit to it holds the ticket until you approve again.")
  _lines+=("Read the plan and the appraisal comment first; answer open questions before you approve.")
  # Slice 4b: the open questions fleetd counts, with their key prefixes. The
  # text is the worker's, shown as data. Your answer releases these and no
  # other; an approval made while a worker ran releases nothing.
  if [ "$CF_Q_LISTED" = "true" ] && [ "$CF_Q_N" -gt 0 ]; then
    _lines+=("" "Open questions for $TICKET_ID ($CF_Q_N):")
    _lines+=("${CF_Q_SHOWN[@]}")
    _lines+=("Your answer releases these questions in fleetd.")
  fi
  if [ "$ALREADY_APPROVED" != "true" ] && [ "$RISK_MODE" = "ack" ]; then
    # Exactly what regression_ack_collect checked, and nothing else: these are
    # the versions this answer acknowledges. Never cut.
    _lines+=("" "Regression risk for $TICKET_ID — $RISK_N version(s) not acknowledged.")
    _lines+=("${RR_ACK_DISPLAY[@]}")
    _lines+=("")
    [ -z "$RR_ACK_WARN_REMOVED" ] || _lines+=("$RR_ACK_WARN_REMOVED")
    [ -z "$RR_ACK_WARN_STALE" ] || _lines+=("$RR_ACK_WARN_STALE")
    _lines+=("Typing $RISK_ANSWER approves the plan for $TICKET_ID and acknowledges the regression risk above ($RISK_N version(s)).")
    _expect="$RISK_ANSWER"
  elif [ "$ALREADY_APPROVED" != "true" ] && [ "$RISK_MODE" = "withheld" ]; then
    _lines+=("A Regression Risk is recorded but cannot be shown. This approval does not acknowledge it.")
  fi
  _c_rc=0
  human_terminal_confirm "$_expect" "${_lines[@]}" || _c_rc=$?
  if [ "$_c_rc" -eq 4 ]; then
    echo "ticket-approve: no terminal. Nothing was recorded." >&2
    exit 4
  elif [ "$_c_rc" -ne 0 ]; then
    echo "ticket-approve: not approved — the id typed did not match. Nothing was recorded." >&2
    exit 6
  fi
  # A worker may have started while the question was on screen.
  if _cf_worker_running; then
    echo "ticket-approve: a worker of $TICKET_ID is running; run approve.sh again after it finishes. Nothing was recorded." >&2
    exit 21
  fi
fi

if [ "$ALREADY_APPROVED" != "true" ]; then
  # The plan must still be what was shown: one changed while the person was
  # reading is not what they approved.
  _now=$(plan_binding_compute "$TICKET_ID" "${_plan_args[@]}" 2>/dev/null) || _now=""
  if [ "$_now" != "$PLAN_RECORD" ]; then
    echo "ticket-approve: the plan for $TICKET_ID changed while it was on screen. Nothing was recorded; run this again." >&2
    exit 6
  fi
  # So must the risk: the section, and the list of versions waiting for a
  # person. Checked before the first write, so a change records nothing.
  if [ "$RISK_MODE" = "ack" ]; then
    _u_rc=0
    regression_ack_unchanged "$TICKET_ID" 2>/dev/null || _u_rc=$?
    if [ "$_u_rc" -ne 0 ]; then
      echo "ticket-approve: the Regression Risk for $TICKET_ID changed while it was on screen. Nothing was recorded; run this again." >&2
      exit 6
    fi
  fi
  _rc=0
  bash "$FLOW_SH" "$TICKET_ID" human-approve --provenance human || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    echo "ticket-approve: flow.sh human-approve failed (exit $_rc)" >&2
    exit "$_rc"
  fi
  # flow.sh owns the approval write; the binding is recorded right after it.
  # A failed record is a failed approval: an approval with no binding never
  # passes a gate, so the ticket stays held until this succeeds.
  # Who approved (human-cost-evidence D3): TICKET_APPROVE_BY, else git's
  # user.name, else $USER — the same order regression-ack.sh uses. Stays in
  # the local manifest; nothing sends it to the tracker.
  _by="${TICKET_APPROVE_BY:-}"
  [ -n "$_by" ] || _by=$(git config user.name 2>/dev/null || true)
  [ -n "$_by" ] || _by="${USER:-unknown}"
  _by=$(printf '%s' "$_by" | LC_ALL=C tr -d '\000-\037\177' | tr '|;' '  ') || _by="unknown"
  [ -n "$_by" ] || _by="unknown"
  _b_rc=0
  set_ticket_approved_plan "$TICKET_ID" "$PLAN_RECORD" "$_by" || _b_rc=$?
  if [ "$_b_rc" -ne 0 ]; then
    echo "ticket-approve: the approval was recorded but the plan it is for could not be (exit $_b_rc). The ticket stays held: run this again." >&2
    exit 8
  fi
  # Last, after the approval and its binding (so the outbox reads
  # human-approved, then gate-released): one acknowledgement per risk version
  # that was on screen, and no other. The record step re-reads notes.md and
  # refuses a version it was not given. A failure here leaves the approval
  # standing and the risk open: exit 20 at the end, regression-ack.sh named.
  if [ "$RISK_MODE" = "ack" ]; then
    _k_rc=0
    regression_ack_record "$TICKET_ID" "$_by" "" approve "${_risk_ids[@]}" || _k_rc=$?
    if [ "$_k_rc" -eq 0 ]; then
      RISK_OUT="acknowledged"
      RISK_EVENT="${RR_ACK_EVENT:-failed}"
    else
      RISK_OUT="outstanding"
      RISK_EVENT="failed"
      ACK_FAILED="true"
      ACK_FAILED_MSG="${RR_ACK_MSG:-}"
    fi
  fi
fi

# The person's decision in fleetd's ledger (design D5), only with a live
# switch, after a fresh approval stands in the manifest or for a question
# release on a ticket already approved (`--release`: a plan-approval
# decision with ext.via question-release; no flow.sh trigger and no second
# human-approved event, #767). Slice 4b: the decision carries the question
# prefixes shown (`--questions`), and the list must still be the one shown
# (`--expect-keys`, and a second listing here, which also covers a host with
# no ledger directory): a list that changed records no decision and no
# questions_ack. Its result never changes what was recorded above or the
# exit code.
CF_QSTEP="false"
if [ "$CF_Q_LISTED" = "true" ]; then
  if [ "$CF_RELEASE" = "true" ]; then
    CF_QSTEP="true"
  elif [ "$ALREADY_APPROVED" != "true" ] && { [ "$CF_Q_N" -gt 0 ] || [ "$CF_QNEED" = "true" ]; }; then
    CF_QSTEP="true"
  fi
fi
CF_QCHANGED="false"
_cf_shown_keys="$CF_Q_KEYS"
if [ "$CF_QSTEP" = "true" ]; then
  if ! _cf_questions_list || [ "$(_cf_keys_sorted "$CF_Q_KEYS")" != "$(_cf_keys_sorted "$_cf_shown_keys")" ]; then
    CF_QCHANGED="true"
  fi
fi
CONTROL_DECISION=""
if [ -n "$CF_TD" ] && { [ "$ALREADY_APPROVED" != "true" ] || [ "$CF_RELEASE" = "true" ]; }; then
  TERMINAL_DECISION=""
  CODE=""
  _cd_q=()
  if [ "$CF_QSTEP" = "true" ] && [ -n "$_cf_shown_keys" ]; then
    _cd_q=(--questions "$_cf_shown_keys" --expect-keys "$_cf_shown_keys")
  fi
  [ "$CF_RELEASE" != "true" ] || _cd_q+=(--release)
  [ "${#_cd_q[@]}" -eq 0 ] || _cd_q+=(--facts-dir "$CF_ROOT/$CF_FACTS_KIND_DIR")
  if [ "$CF_QCHANGED" = "true" ]; then
    # The entry would refuse it the same way; nothing is asked of it.
    TERMINAL_DECISION="failed"
    CODE="QUESTIONS_CHANGED"
  elif [ -n "$CF_EXPECT" ]; then
    _cd_out=$(python3 "$CF_TD" plan-approval --ticket "$TICKET_ID" \
      --repos-root "${REPOS_ROOT:-}" "${_cd_args[@]}" "${_cd_q[@]}" \
      --expect-content-id "$CF_EXPECT" 2>/dev/null) || true
    kv_read TERMINAL_DECISION CODE <<<"$_cd_out" || true
  else
    # The plan's id could not be taken before it was shown: a decision
    # now could name another plan than the one read, so none is recorded.
    TERMINAL_DECISION="failed"
    CODE="PLAN_ID_UNKNOWN"
  fi
  _cd_code="${CODE//[^A-Z_]/}"
  [ "$_cd_code" != "QUESTIONS_CHANGED" ] || CF_QCHANGED="true"
  case "$TERMINAL_DECISION" in
  recorded) CONTROL_DECISION="recorded" ;;
  failed)
    CONTROL_DECISION="failed"
    if [ "$CF_RELEASE" = "true" ]; then
      echo "ticket-approve: fleetd's ledger did not record the release (${_cd_code:-unknown}); no question was released." >&2
    else
      echo "ticket-approve: fleetd's ledger did not record the decision (${_cd_code:-unknown}); the approval stands in the manifest." >&2
    fi
    ;;
  esac
fi
# questions_ack: the prefixes the person was shown, and questions_unreleased
# cleared, in one write, after a recorded decision or none (no ledger
# directory: fleetd has no ledger to read it from). Never after a decision
# the ledger refused (PLAN_CHANGED and the like: the person was shown
# another plan), and never for a list that changed while on screen.
if [ "$CF_QSTEP" = "true" ]; then
  if [ "$CF_QCHANGED" = "true" ]; then
    echo "ticket-approve: the open questions of $TICKET_ID changed while they were on screen; no question was released. Run approve.sh again to see the new list." >&2
    CF_Q_OUT="0"
  elif [ -z "$CONTROL_DECISION" ] || [ "$CONTROL_DECISION" = "recorded" ]; then
    _qa_rc=0
    set_ticket_questions_ack "$TICKET_ID" "$_cf_shown_keys" || _qa_rc=$?
    if [ "$_qa_rc" -eq 0 ]; then
      CF_Q_OUT=$(_cf_keys_sorted "$_cf_shown_keys" | grep -c . || true)
    else
      CF_Q_OUT="0"
      echo "ticket-approve: questions_ack could not be written (exit $_qa_rc); no question was released." >&2
    fi
  else
    CF_Q_OUT="0"
  fi
fi

APPROVED=$(get_ticket_manifest_field "$TICKET_ID" approved 2>/dev/null || true)
PROVENANCE=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null || true)
STAGE=$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null || true)

echo "approved=${APPROVED:-false}"
echo "approval_provenance=${PROVENANCE:-}"
echo "stage=${STAGE:-}"
echo "already_approved=${ALREADY_APPROVED}"
echo "plan_id=${PLAN_ID}"
echo "regression_risk=${RISK_OUT}"
echo "regression_risk_versions=${RISK_N}"
[ -z "$RISK_EVENT" ] || echo "regression_ack_event=${RISK_EVENT}"
[ -z "$CONTROL_DECISION" ] || echo "control_decision=${CONTROL_DECISION}"
[ -z "$CF_Q_OUT" ] || echo "questions_released=${CF_Q_OUT}"

if [ "$APPROVED" != "true" ]; then
  echo "ticket-approve: manifest does not reflect the approval after flow.sh succeeded" >&2
  exit 5
fi
if ! plan_binding_matches_exactly "$TICKET_ID" "${_plan_args[@]}"; then
  echo "ticket-approve: the manifest does not show the approval bound to plan $PLAN_ID after the write" >&2
  exit 8
fi

# needs-info clear (dor-readiness-gate-foundation task 6.3) — the first call
# site for the needs-info-resolved trigger, declared in workflow.json with
# zero callers before this change. Approval is the moment a human has, by
# definition, just looked at the ticket, so clearing the flag here is what
# lets a ticket gate-stopped at Check 2.7e for FLAG_NEEDS_INFO become
# dispatchable again immediately, regardless of whether its cached `ready`
# object is stale (design.md Decision 8, Decision 3). No-op when the flag
# isn't set.
NEEDS_INFO_CLEARED="false"
if [ "$NEEDS_INFO_SET" = "true" ]; then
  _ni_rc=0
  bash "$FLOW_SH" "$TICKET_ID" needs-info-resolved || _ni_rc=$?
  if [ "$_ni_rc" -eq 0 ]; then
    NEEDS_INFO_CLEARED="true"
  else
    echo "ticket-approve: flow.sh needs-info-resolved failed (exit $_ni_rc) — needs-info flag not cleared" >&2
  fi
fi
echo "needs_info_cleared=${NEEDS_INFO_CLEARED}"
case "$RISK_OUT" in
outstanding | withheld)
  if [ "$RISK_TEXT_MODE" = "auto" ]; then
    echo "A Regression Risk for $TICKET_ID is recorded. In auto mode it does not block the ticket."
  else
    echo "A Regression Risk for $TICKET_ID is not acknowledged. A person acknowledges it with: bash ~/.claude/skills/lib/regression-ack.sh $TICKET_ID"
  fi
  ;;
esac
echo "Re-run /ticket-auto $TICKET_ID to continue."

if [ "$ACK_FAILED" = "true" ]; then
  if [ "$RISK_TEXT_MODE" = "auto" ]; then
    echo "ticket-approve: the plan for $TICKET_ID is approved. Its Regression Risk is recorded and, in auto mode, does not block the ticket; this run did not record it as read${ACK_FAILED_MSG:+ ($ACK_FAILED_MSG)}." >&2
    exit 20
  fi
  echo "ticket-approve: the plan for $TICKET_ID is approved, but its Regression Risk was not acknowledged${ACK_FAILED_MSG:+ ($ACK_FAILED_MSG)}. Run: bash ~/.claude/skills/lib/regression-ack.sh $TICKET_ID" >&2
  exit 20
fi
exit 0
