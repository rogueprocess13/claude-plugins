#!/usr/bin/env bash
# test-control-facts-off-approve.sh — frozen fixture approve/
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# skills/ticket-approve/approve.sh with no ledger directory, run under a
# pseudo-terminal the way a person runs it (lib/tests/human-pty.sh), per case:
# what the terminal showed, the exit code, the manifest after and the outbox.
# Includes a manifest that carries `questions_unreleased` (a field nothing
# writes on main) so a later slice can show approve.sh ignores it with the
# flag off (design F11l). Recorded on main before any caller reads control
# facts; later slices must reproduce it with FLEET_CONTROL_FACTS and
# FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-approve.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"
# shellcheck source=human-pty.sh
source "$CFF_TESTS_DIR/human-pty.sh"

CFF_NAME=approve
CFF_KIND=dir
CFF_SOURCES="skills/ticket-approve/approve.sh lib/human-terminal.sh lib/operator-root.sh lib/plan-binding.sh lib/manifest-write.sh lib/regression-risk.sh skills/ticket-flow/flow.sh"

APPROVE_SH="$CFF_PLUGIN_DIR/skills/ticket-approve/approve.sh"
FLOW_SH="$CFF_PLUGIN_DIR/skills/ticket-flow/flow.sh"
RISK_SH="$CFF_LIB_DIR/regression-risk.sh"
TID=APF-1

# case|manifest|plan|log mode|risk|answer|how
#   manifest: none | approve (stage Approve) | needs-info (Approve + flag) |
#             approved (a person's approval bound to the plan) |
#             approved-edited (the same, plan edited since) |
#             unreleased (Approve + questions_unreleased: 2)
#   plan:     simple | openspec | missing
#   log mode: auto | semi-auto | - (no log)
#   risk:     none | one (a Regression Risk section recorded)
#   answer:   tid | risk (the 12-character risk id) | wrong
#   how:      pty | no-tty (no terminal) | agent (CLAUDE_CODE_SESSION_ID set)
CASES='approve-simple|approve|simple|semi-auto|none|tid|pty
approve-openspec|approve|openspec|semi-auto|none|tid|pty
approve-wrong-answer|approve|simple|semi-auto|none|wrong|pty
approve-needs-info|needs-info|simple|semi-auto|none|tid|pty
already-approved|approved|simple|semi-auto|none|tid|pty
approved-plan-edited|approved-edited|simple|semi-auto|none|tid|pty
risk-semi-auto|approve|simple|semi-auto|one|risk|pty
risk-auto|approve|simple|auto|one|risk|pty
risk-answer-tid|approve|simple|semi-auto|one|tid|pty
no-manifest|none|simple|semi-auto|none|tid|pty
no-plan|approve|missing|semi-auto|none|tid|pty
no-log|approve|simple|-|none|tid|pty
no-terminal|approve|simple|semi-auto|none|tid|no-tty
agent-session|approve|simple|semi-auto|none|tid|agent
questions-unreleased|unreleased|simple|semi-auto|none|tid|pty'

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

_build() {
  local t="$1" mf="$2" plan="$3" mode="$4" risk="$5"
  mkdir -p "$t/logs" "$t/repos" "$t/drivers" "$t/locks" "$t/tmp" "$t/$TID--test"
  chmod 700 "$t/tmp"
  cff_home "$t/home"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$t/drivers/linear.sh"
  chmod +x "$t/drivers/linear.sh"
  case "$plan" in
  simple) printf '# Fix\n\n## Change\nGuard the null case.\n\n## Completion Checklist\n- [ ] change it\n' >"$t/$TID--test/simple-fix.md" ;;
  openspec)
    mkdir -p "$t/openspec/changes/apf-1-rework"
    printf '# Proposal\n\nRework the send flow.\n' >"$t/openspec/changes/apf-1-rework/proposal.md"
    printf '# Tasks\n\n- [ ] 1.1 rework\n' >"$t/openspec/changes/apf-1-rework/tasks.md"
    ;;
  esac
  {
    echo "# Notes"
    echo
    echo "## Blast Radius"
    echo
    echo "| Target | Risk | d=1 | d=2 | Edit |"
    echo "|---|---|---|---|---|"
    echo "| \`src/send.ts\` | LOW | 1 | - | modifying |"
    if [ "$risk" = one ]; then
      echo
      echo "## ⚠️ Regression Risk"
      echo
      echo "| \`src/send.ts\` | APF-0 [local-ticket] | CONFLICT | prior fix guards the null case |"
      echo
      echo "**Status:** UNACKNOWLEDGED"
    fi
    echo
    echo "## Session Log"
  } >"$t/$TID--test/notes.md"
  if [ "$mode" != - ]; then
    printf '2026-07-01T09:00:00Z|META|schema|info|1\n2026-07-01T09:00:00Z|META|autonomy|info|%s\n' "$mode" >"$t/logs/$TID-pipeline.log"
  fi
  [ "$mf" = none ] && return 0
  _tenv "$t" human_env bash -c '
    source "$CLAUDE_SKILLS_LIB/manifest-write.sh"
    ensure_ticket_manifest "$1" >/dev/null 2>&1 || exit 1
    set_ticket_stage "$1" Approve >/dev/null
  ' _ "$TID" || return 1
  local mp="$t/repos/.ticket-auto/initiatives/_adhoc/tickets/$TID/planner/manifest.json"
  case "$mf" in
  needs-info) jq '.flags = ["needs-info"]' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp" ;;
  unreleased) jq '.questions_unreleased = 2' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp" ;;
  approved | approved-edited)
    _tenv "$t" human_pty "$TID" bash "$APPROVE_SH" "$TID" >/dev/null 2>&1 || return 1
    [ "$mf" = approved ] || printf 'Also guard the empty case.\n' >>"$t/$TID--test/simple-fix.md"
    ;;
  esac
  if [ "$risk" = one ]; then
    _tenv "$t" human_env bash "$RISK_SH" record "$TID" "$t/$TID--test/notes.md" >/dev/null 2>&1 || return 1
  fi
}

_cff_record() {
  local out="$1" name mf plan mode risk answer how t ans rc
  human_pty_init
  while IFS='|' read -r name mf plan mode risk answer how; do
    t="$CFF_WORK/$name"
    mkdir -p "$t"
    _build "$t" "$mf" "$plan" "$mode" "$risk" || return 1
    local mp="$t/repos/.ticket-auto/initiatives/_adhoc/tickets/$TID/planner/manifest.json"
    local before=0
    [ ! -f "$t/logs/$TID-outbox.jsonl" ] || before=$(wc -l <"$t/logs/$TID-outbox.jsonl")
    {
      printf '# approve.sh with no ledger directory and FLEET_CONTROL_FACTS unset. Recorded by\n'
      printf '# test-control-facts-off-approve.sh --record; never edited by hand.\n'
      printf '# case: %s  manifest: %s  plan: %s  log mode: %s  risk: %s  answer: %s  run: %s\n' \
        "$name" "$mf" "$plan" "$mode" "$risk" "$answer" "$how"
      printf '## manifest before\n'
      if [ -f "$mp" ]; then jq -cS . "$mp" | cff_norm "$t"; else echo '(absent)'; fi
    } >"$out/$name.txt"
    case "$answer" in
    tid) ans="$TID" ;;
    wrong) ans="APF-2" ;;
    risk) ans=$(_tenv "$t" human_env bash "$RISK_SH" fingerprint "$t/$TID--test/notes.md" 2>/dev/null | cut -c1-12) ;;
    esac
    rc=0
    case "$how" in
    pty) _tenv "$t" human_pty "$ans" bash "$APPROVE_SH" "$TID" >"$t/shown" 2>&1 || rc=$? ;;
    no-tty) _tenv "$t" human_env setsid bash "$APPROVE_SH" "$TID" </dev/null >"$t/shown" 2>&1 || rc=$? ;;
    agent) _tenv "$t" env CLAUDE_CODE_SESSION_ID=cff-session python3 "$HUMAN_PTY_DIR/pty_run.py" "$ans" bash "$APPROVE_SH" "$TID" >"$t/shown" 2>&1 || rc=$? ;;
    esac
    {
      printf '## exit\n%s\n' "$rc"
      printf '## terminal\n'
      # jq colours flow.sh's JSON on a terminal; colour is not behaviour.
      if [ -n "$ans" ] && [ "$answer" = risk ]; then
        sed 's/\x1b\[[0-9;]*m//g' "$t/shown" | cff_norm "$t" | sed "s/$ans/@RISK@/g"
      else
        sed 's/\x1b\[[0-9;]*m//g' "$t/shown" | cff_norm "$t"
      fi
      printf '## manifest after\n'
      if [ -f "$mp" ]; then jq -cS . "$mp" | cff_norm "$t"; else echo '(absent)'; fi
      printf '## outbox added\n'
      if [ -f "$t/logs/$TID-outbox.jsonl" ]; then
        tail -n +"$((before + 1))" "$t/logs/$TID-outbox.jsonl" | jq -cS 'del(.seq)' | cff_norm "$t"
      fi
    } >>"$out/$name.txt"
  done <<<"$CASES"
  human_pty_cleanup
}

cff_main "$@"
