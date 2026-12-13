#!/usr/bin/env bash
# test-control-facts-off-reject.sh — frozen fixture reject/
# (control-recorded-facts slice 4b, task 4.1b; design "Frozen fixtures", D5).
#
# skills/ticket-reject/reject.sh with no ledger directory, run under a
# pseudo-terminal the way a person runs it (lib/tests/human-pty.sh), per case:
# what the terminal showed, the exit code, the manifest after and the outbox.
# Recorded on main before reject.sh learns about control facts; later slices
# must reproduce it with FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR
# unset, also with a leftover ledger directory or a stale control-facts.on
# (design F20, F20b's flag-off half, F22; those cases are run by
# test-control-facts.sh against this fixture).
#
#   test-control-facts-off-reject.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"
# shellcheck source=human-pty.sh
source "$CFF_TESTS_DIR/human-pty.sh"

CFF_NAME=reject
CFF_KIND=dir
CFF_SOURCES="skills/ticket-reject/reject.sh lib/human-terminal.sh lib/operator-root.sh lib/manifest-write.sh skills/ticket-flow/flow.sh"

REJECT_SH="$CFF_PLUGIN_DIR/skills/ticket-reject/reject.sh"
APPROVE_SH="$CFF_PLUGIN_DIR/skills/ticket-approve/approve.sh"
FLOW_SH="$CFF_PLUGIN_DIR/skills/ticket-flow/flow.sh"
TID=RJF-1

# case|manifest|answer|how
#   manifest: none | approve (stage Approve) | approved (a person's approval
#             at Approve) | ready (stage Ready, approved by policy)
#   answer:   tid | wrong
#   how:      pty | no-tty (no terminal) | agent (CLAUDE_CODE_SESSION_ID set)
CASES='reject-approve|approve|tid|pty
reject-approved|approved|tid|pty
reject-ready|ready|tid|pty
wrong-answer|approve|wrong|pty
no-manifest|none|tid|pty
no-terminal|approve|tid|no-tty
agent-session|approve|tid|agent'

_tenv() {
  local t="$1"
  shift
  (
    cd "$t" || exit 1
    unset LOG_FILE TAP_LOG TICKET_ID
    export HOME="$t/home" PATH="$t/home/bin:$PATH" USER=tester \
      FLEET_FENCE_ENFORCE=false OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$t/drivers" \
      CLAUDE_SKILLS_LIB="$t/home/.claude/skills/lib" FLEET_PIPELINE_LOG_DIR="$t/logs" \
      TICKET_FLOW_LOCK_DIR="$t/locks" TICKET_TMP_DIR="$t/tmp" REPOS_ROOT="$t/repos" FLOW_SH="$FLOW_SH"
    "$@"
  )
}

# reject_fixture_build <dir> <manifest> — a ticket workspace for one case.
# Shared with test-control-facts.sh's flag-off reject cases.
reject_fixture_build() {
  local t="$1" mf="$2"
  mkdir -p "$t/logs" "$t/repos" "$t/drivers" "$t/locks" "$t/tmp" "$t/$TID--test"
  chmod 700 "$t/tmp"
  cff_home "$t/home"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$t/drivers/linear.sh"
  chmod +x "$t/drivers/linear.sh"
  printf '# Fix\n\n## Change\nGuard the null case.\n\n## Completion Checklist\n- [ ] change it\n' >"$t/$TID--test/simple-fix.md"
  printf '# Notes\n\n## Complexity\n\n**Score:** 2 — simple\n\n## Session Log\n' >"$t/$TID--test/notes.md"
  printf '2026-07-01T09:00:00Z|META|schema|info|1\n2026-07-01T09:00:00Z|META|autonomy|info|semi-auto\n' >"$t/logs/$TID-pipeline.log"
  [ "$mf" = none ] && return 0
  _tenv "$t" human_env bash -c '
    source "$CLAUDE_SKILLS_LIB/manifest-write.sh"
    ensure_ticket_manifest "$1" >/dev/null 2>&1 || exit 1
    set_ticket_stage "$1" Approve >/dev/null
  ' _ "$TID" || return 1
  case "$mf" in
  approved)
    _tenv "$t" human_pty "$TID" bash "$APPROVE_SH" "$TID" >/dev/null 2>&1 || return 1
    ;;
  ready)
    _tenv "$t" human_env bash -c '
      source "$CLAUDE_SKILLS_LIB/manifest-write.sh"
      set_ticket_approval "$1" true policy >/dev/null 2>&1 || exit 1
      set_ticket_stage "$1" Ready >/dev/null
    ' _ "$TID" || return 1
    ;;
  esac
}

# reject_fixture_run <dir> <case> <manifest> <answer> <how> — runs reject.sh
# and prints the recording of one case.
reject_fixture_run() {
  local t="$1" name="$2" mf="$3" answer="$4" how="$5" ans rc=0 before=0
  local mp="$t/repos/.ticket-auto/initiatives/_adhoc/tickets/$TID/planner/manifest.json"
  [ ! -f "$t/logs/$TID-outbox.jsonl" ] || before=$(wc -l <"$t/logs/$TID-outbox.jsonl")
  printf '# reject.sh with no ledger directory and FLEET_CONTROL_FACTS unset. Recorded by\n'
  printf '# test-control-facts-off-reject.sh --record; never edited by hand.\n'
  printf '# case: %s  manifest: %s  answer: %s  run: %s\n' "$name" "$mf" "$answer" "$how"
  printf '## manifest before\n'
  if [ -f "$mp" ]; then jq -cS . "$mp" | cff_norm "$t"; else echo '(absent)'; fi
  case "$answer" in
  tid) ans="$TID" ;;
  wrong) ans="RJF-2" ;;
  esac
  case "$how" in
  pty) _tenv "$t" human_pty "$ans" bash "$REJECT_SH" "$TID" >"$t/shown" 2>&1 || rc=$? ;;
  no-tty) _tenv "$t" human_env setsid bash "$REJECT_SH" "$TID" </dev/null >"$t/shown" 2>&1 || rc=$? ;;
  agent) _tenv "$t" env CLAUDE_CODE_SESSION_ID=cff-session python3 "$HUMAN_PTY_DIR/pty_run.py" "$ans" bash "$REJECT_SH" "$TID" >"$t/shown" 2>&1 || rc=$? ;;
  esac
  printf '## exit\n%s\n' "$rc"
  printf '## terminal\n'
  # jq colours flow.sh's JSON on a terminal; colour is not behaviour.
  sed 's/\x1b\[[0-9;]*m//g' "$t/shown" | cff_norm "$t"
  printf '## manifest after\n'
  if [ -f "$mp" ]; then jq -cS . "$mp" | cff_norm "$t"; else echo '(absent)'; fi
  printf '## outbox added\n'
  if [ -f "$t/logs/$TID-outbox.jsonl" ]; then
    tail -n +"$((before + 1))" "$t/logs/$TID-outbox.jsonl" | jq -cS 'del(.seq)' | cff_norm "$t"
  fi
}

_cff_record() {
  local out="$1" name mf answer how t
  human_pty_init
  while IFS='|' read -r name mf answer how; do
    t="$CFF_WORK/$name"
    mkdir -p "$t"
    reject_fixture_build "$t" "$mf" || return 1
    reject_fixture_run "$t" "$name" "$mf" "$answer" "$how" >"$out/$name.txt"
  done <<<"$CASES"
  human_pty_cleanup
}

# Sourced by another test for its helpers only.
[ "${REJECT_FIXTURE_LIB:-}" = 1 ] && return 0
cff_main "$@"
