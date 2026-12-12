#!/usr/bin/env bash
# test-control-facts.sh — control-recorded-facts slice 3, the bash readers:
# lib/control-facts.sh, autonomy.sh, detect-resume.sh and approve.sh's
# person-side switch. (gate-check.sh's readers are in test-gate-check.sh,
# `test_cf_*`.)
#
# Hermetic: a private HOME (control-facts-off-fixture.sh cff_home), no
# network. Every reader is checked three ways: the facts directory unset
# (today's behaviour), a facts file that makes the result stricter, and a
# file that is missing or unusable (today's behaviour plus one stderr line).
# Also under `set -u` and with lib/control-facts.sh absent (an older synced
# lib).
#
#   bash test-control-facts.sh [filter]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"
# shellcheck source=human-pty.sh
source "$CFF_TESTS_DIR/human-pty.sh"

REPO_ROOT="$(cd "$CFF_PLUGIN_DIR/.." && pwd)"
FILTER="${1:-}"
PASS=0
FAIL=0
WORK=$(mktemp -d)
FAKES=()
_cleanup() {
  local p
  for p in "${FAKES[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null || true; done
  human_pty_cleanup
  rm -rf "$WORK"
}
trap _cleanup EXIT

_run() {
  local name="$1"
  [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  if "$name"; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name"
    FAIL=$((FAIL + 1))
  fi
}

# _facts <dir> <tid> [NAME=value...] — a facts file, state ok unless given.
_facts() {
  local d="$1" tid="$2"
  shift 2
  mkdir -p "$d"
  {
    echo "CONTROL_FACTS_V=1"
    echo "CONTROL_FACTS_STATE=${CF_STATE:-ok}"
    printf '%s\n' "$@"
  } >"$d/$tid.facts"
}

# ── lib/control-facts.sh ────────────────────────────────────────────────────

_lib() {
  # A fresh shell each time: the "one line per ticket" memory is per process.
  bash -uc 'source "$1"; shift; "$@"' _ "$CFF_LIB_DIR/control-facts.sh" "$@"
}

test_load_unset_is_silent_and_reads_nothing() {
  local out err rc=0
  err=$(env -u FLEET_CONTROL_FACTS_DIR bash -uc 'source "$1"; control_facts_load T-1; echo "rc=$? mode=[$CONTROL_MODE]"' _ "$CFF_LIB_DIR/control-facts.sh" 2>&1 >/dev/null) || rc=$?
  out=$(env -u FLEET_CONTROL_FACTS_DIR bash -uc 'source "$1"; control_facts_load T-1; echo "rc=$? mode=[$CONTROL_MODE]"' _ "$CFF_LIB_DIR/control-facts.sh" 2>/dev/null)
  [ "$out" = "rc=1 mode=[]" ] && [ -z "$err" ]
}

test_load_ok_sets_the_names() {
  local d="$WORK/l1" out
  _facts "$d" T-1 CONTROL_MODE=semi-auto CONTROL_CLASS=complex CONTROL_APPROVAL=policy \
    CONTROL_POSITION='STEP_5#1' CONTROL_WORKER_RUNNING=1 CONTROL_PRS=o/r:12
  out=$(FLEET_CONTROL_FACTS_DIR="$d" bash -uc 'source "$1"; control_facts_load T-1 && echo "$CONTROL_MODE $CONTROL_CLASS $CONTROL_APPROVAL $CONTROL_POSITION $CONTROL_WORKER_RUNNING $CONTROL_PRS"' _ "$CFF_LIB_DIR/control-facts.sh" 2>&1)
  [ "$out" = "semi-auto complex policy STEP_5#1 1 o/r:12" ]
}

test_load_unknown_words_are_no_value() {
  local d="$WORK/l2" out
  _facts "$d" T-1 'CONTROL_MODE=auto; rm -rf /' CONTROL_CLASS=huge CONTROL_APPROVAL=yes 'CONTROL_POSITION=$(id)' CONTROL_WORKER_RUNNING=yes
  out=$(FLEET_CONTROL_FACTS_DIR="$d" bash -uc 'source "$1"; control_facts_load T-1 && echo "[$CONTROL_MODE][$CONTROL_CLASS][$CONTROL_APPROVAL][$CONTROL_POSITION][$CONTROL_WORKER_RUNNING]"' _ "$CFF_LIB_DIR/control-facts.sh" 2>&1)
  [ "$out" = "[][][][][0]" ]
}

test_load_missing_unusable_is_today_plus_one_line() {
  local d="$WORK/l3" out n
  mkdir -p "$d"
  # Missing: one line, even when asked twice in one process.
  out=$(FLEET_CONTROL_FACTS_DIR="$d" bash -uc 'source "$1"; control_facts_load T-1; control_facts_load T-1; echo "rc=$?"' _ "$CFF_LIB_DIR/control-facts.sh" 2>&1)
  n=$(grep -c '^control-facts: ' <<<"$out")
  [ "$n" -eq 1 ] && grep -q '^rc=1$' <<<"$out" || return 1
  # Another version, `unavailable`, no version line, a link: rc 1, names empty.
  printf 'CONTROL_FACTS_V=2\nCONTROL_FACTS_STATE=ok\nCONTROL_MODE=manual\n' >"$d/T-2.facts"
  CF_STATE=unavailable _facts "$d" T-3 CONTROL_MODE=manual
  printf 'CONTROL_FACTS_STATE=ok\nCONTROL_MODE=manual\n' >"$d/T-4.facts"
  _facts "$WORK/l3b" T-5 CONTROL_MODE=manual
  ln -s "$WORK/l3b/T-5.facts" "$d/T-5.facts"
  local t
  for t in T-2 T-3 T-4 T-5; do
    out=$(FLEET_CONTROL_FACTS_DIR="$d" bash -uc 'source "$1"; control_facts_load "$2"; echo "rc=$? [$CONTROL_MODE]"' _ "$CFF_LIB_DIR/control-facts.sh" "$t" 2>&1)
    grep -q '^rc=1 \[\]$' <<<"$out" && [ "$(grep -c '^control-facts: ' <<<"$out")" -eq 1 ] || {
      echo "$t: $out"
      return 1
    }
  done
}

test_past_gate() {
  local p
  for p in STEP_4 STEP_4_5 STEP_4_6 STEP_5 'STEP_5#2' STEP_5_5 STEP_6 PR_ITERATE; do
    _lib control_facts_past_gate "$p" || {
      echo "$p should be past the gate"
      return 1
    }
  done
  for p in "" STEP_1 STEP_2 STEP_2_2 STEP_2_5 STEP_3 STEP_3_5 GATE_HELD done STEP_40; do
    ! _lib control_facts_past_gate "$p" || {
      echo "$p should not be past the gate"
      return 1
    }
  done
}

test_control_root_rule() {
  local out
  out=$(env -u FLEET_CONTROL_STATE_DIR -u FLEET_STATE_DIR -u FLEETD_WORKSPACE bash -c 'source "$1"; control_facts_control_root /r/' _ "$CFF_LIB_DIR/control-facts.sh")
  [ "$out" = "/r" ] || return 1
  out=$(env -u FLEET_CONTROL_STATE_DIR FLEETD_WORKSPACE=/w FLEET_STATE_DIR=/s bash -c 'source "$1"; control_facts_control_root /r' _ "$CFF_LIB_DIR/control-facts.sh")
  [ "$out" = "/s" ] || return 1
  out=$(FLEET_CONTROL_STATE_DIR=/c/ FLEET_STATE_DIR=/s bash -c 'source "$1"; control_facts_control_root /r' _ "$CFF_LIB_DIR/control-facts.sh")
  [ "$out" = "/c" ] || return 1
  # A relative control setting: fleetd refuses to start, nothing found.
  ! FLEET_CONTROL_STATE_DIR=rel bash -c 'source "$1"; control_facts_control_root /r' _ "$CFF_LIB_DIR/control-facts.sh" >/dev/null
}

# A process whose command line names fleetd/__main__.py, as the live check
# wants. Sets FAKE_PID and FAKE_START. Run in this shell (never in a
# command substitution), so the EXIT trap stops it.
FAKE_PID=""
FAKE_START=""
_fake_fleetd() {
  local d="$1" stat rest
  mkdir -p "$d/fleetd"
  printf 'import time\ntime.sleep(600)\n' >"$d/fleetd/__main__.py"
  python3 "$d/fleetd/__main__.py" </dev/null >/dev/null 2>&1 &
  FAKE_PID=$!
  FAKES+=("$FAKE_PID")
  sleep 0.2
  stat=$(cat "/proc/$FAKE_PID/stat")
  rest="${stat##*) }"
  FAKE_START=$(awk '{print $20}' <<<"$rest")
}

test_switch_live_only_for_a_live_fleetd() {
  [ -r /proc/self/stat ] || return 0
  local d="$WORK/sw"
  mkdir -p "$d"
  _fake_fleetd "$d"
  local pid="$FAKE_PID" start="$FAKE_START"
  printf 'FLEETD_PID=%s\nFLEETD_START=%s\n' "$pid" "$start" >"$d/on"
  _lib control_facts_switch_live "$d/on" || return 1
  # Wrong start time (a pid reused), our own shell (not fleetd), a dead pid.
  printf 'FLEETD_PID=%s\nFLEETD_START=1\n' "$pid" >"$d/on2"
  ! _lib control_facts_switch_live "$d/on2" || return 1
  printf 'FLEETD_PID=%s\nFLEETD_START=%s\n' "$$" "$start" >"$d/on3"
  ! _lib control_facts_switch_live "$d/on3" || return 1
  printf 'FLEETD_PID=999999999\nFLEETD_START=%s\n' "$start" >"$d/on4"
  ! _lib control_facts_switch_live "$d/on4" || return 1
  ! _lib control_facts_switch_live "$d/absent"
}

# ── autonomy.sh ─────────────────────────────────────────────────────────────

_eff() { bash -u "$1/autonomy.sh" effective "$2" 2>/dev/null; }

test_autonomy_control_mode_only_tightens() {
  local d="$WORK/a1" log="$WORK/a1/T-7-pipeline.log"
  mkdir -p "$d"
  printf '2026|META|autonomy|info|auto\n' >"$log"
  [ "$(env -u FLEET_CONTROL_FACTS_DIR bash -u "$CFF_LIB_DIR/autonomy.sh" effective "$log")" = auto ] || return 1
  _facts "$d/f" T-7 CONTROL_MODE=manual
  [ "$(FLEET_CONTROL_FACTS_DIR="$d/f" _eff "$CFF_LIB_DIR" "$log")" = manual ] || return 1
  # Looser control mode: the log's stricter one stands.
  printf '2026|META|autonomy|info|semi-auto\n' >"$log"
  _facts "$d/f" T-7 CONTROL_MODE=auto
  [ "$(FLEET_CONTROL_FACTS_DIR="$d/f" _eff "$CFF_LIB_DIR" "$log")" = semi-auto ] || return 1
  # The ticket is the log's: TICKET_ID is not read (auto-merge.sh sources
  # autonomy.sh and its env-file read list stays as it is).
  _facts "$d/f" T-8 CONTROL_MODE=manual
  [ "$(TICKET_ID=T-8 FLEET_CONTROL_FACTS_DIR="$d/f" _eff "$CFF_LIB_DIR" "$log")" = semi-auto ]
}

# A facts file of an older epoch, or one renamed from another ticket, can
# only tighten (over-tightening is accepted; fleetd rewrites the file at the
# next boundary).
test_stale_or_renamed_file_only_tightens() {
  local d="$WORK/a5" log="$WORK/a5/T-5-pipeline.log" m
  mkdir -p "$d"
  for m in auto semi-auto manual; do
    printf '2026|META|autonomy|info|%s\n' "$m" >"$log"
    # Another ticket's file renamed to this one, with every possible mode.
    for c in auto semi-auto manual; do
      _facts "$d/f" T-5 CONTROL_MODE="$c" CONTROL_FACTS_GEN=1 CONTROL_FACTS_REV=99
      local got
      got=$(FLEET_CONTROL_FACTS_DIR="$d/f" _eff "$CFF_LIB_DIR" "$log")
      # Never looser than the log's own mode.
      case "$m:$got" in
      auto:*) ;;
      semi-auto:semi-auto | semi-auto:manual) ;;
      manual:manual) ;;
      *)
        echo "log $m, file $c: $got"
        return 1
        ;;
      esac
    done
  done
}

# The warning is said once per shell, also over repeated calls.
test_autonomy_missing_file_said_once_per_shell() {
  local d="$WORK/a6" log="$WORK/a6/T-6-pipeline.log" n
  mkdir -p "$d/f"
  printf '2026|META|autonomy|info|auto\n' >"$log"
  n=$(FLEET_CONTROL_FACTS_DIR="$d/f" bash -c 'source "$1"; autonomy_effective "$2" >/dev/null; autonomy_effective "$2" >/dev/null' _ "$CFF_LIB_DIR/autonomy.sh" "$log" 2>&1 | grep -c '^control-facts: ')
  [ "$n" -eq 1 ]
}

test_autonomy_missing_file_is_the_log_plus_one_line() {
  local d="$WORK/a2" log="$WORK/a2/T-9-pipeline.log" out
  mkdir -p "$d/f"
  printf '2026|META|autonomy|info|auto\n' >"$log"
  out=$(FLEET_CONTROL_FACTS_DIR="$d/f" bash -u "$CFF_LIB_DIR/autonomy.sh" effective "$log" 2>"$d/err")
  [ "$out" = auto ] && [ "$(grep -c '^control-facts: ' "$d/err")" -eq 1 ]
}

test_autonomy_without_the_lib_is_the_log() {
  local d="$WORK/a3" log="$WORK/a3/T-1-pipeline.log"
  mkdir -p "$d/lib"
  cp "$CFF_LIB_DIR/autonomy.sh" "$d/lib/"
  printf '2026|META|autonomy|info|auto\n' >"$log"
  _facts "$d/f" T-1 CONTROL_MODE=manual
  [ "$(FLEET_CONTROL_FACTS_DIR="$d/f" bash -u "$d/lib/autonomy.sh" effective "$log" 2>/dev/null)" = auto ] || return 1
  # S6: one stderr line names the old lib; none with the name unset.
  [ "$(FLEET_CONTROL_FACTS_DIR="$d/f" bash -u "$d/lib/autonomy.sh" effective "$log" 2>&1 >/dev/null | grep -c 'lib/control-facts.sh is not next to')" -eq 1 ] || return 1
  [ -z "$(env -u FLEET_CONTROL_FACTS_DIR bash -u "$d/lib/autonomy.sh" effective "$log" 2>&1 >/dev/null)" ]
}

# ── detect-resume.sh ────────────────────────────────────────────────────────

TID=DRF-1
# _dr <case dir> <log body> [facts lines...] — RESUME_STEP of one run. The
# facts directory is set only when facts lines are given (`-` alone: set,
# with no file).
_dr() {
  local d="$1" body="$2"
  shift 2
  local root="$d/root" td="$d/root/$TID--test" home="$d/home"
  rm -rf "$d"
  mkdir -p "$td" "$root/logs" "$d/tmp"
  chmod 700 "$d/tmp"
  cff_home "$home"
  printf '# Fix\n\n## Completion Checklist\n- [ ] change it\n' >"$td/simple-fix.md"
  printf '# Notes\n\n## Complexity\n**Score:** complex\n\n## Session Log\n' >"$td/notes.md"
  printf '%s\n' "$body" | sed "s/^T|/2026-07-05T10:00:00Z|/" >"$root/logs/$TID-pipeline.log"
  local facts=()
  if [ $# -gt 0 ]; then
    facts=(FLEET_CONTROL_FACTS_DIR="$d/facts")
    mkdir -p "$d/facts"
    [ "$1" = - ] || _facts "$d/facts" "$TID" "$@"
  fi
  (cd "$root" && env -i HOME="$home" PATH="$home/bin:/usr/bin:/bin" TZ=UTC LC_ALL=C USER=tester \
    REPOS_ROOT="$root" FLEET_PIPELINE_LOG_DIR="$root/logs" TICKET_TMP_DIR="$d/tmp" \
    FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$home/.claude/skills/lib" "${facts[@]}" \
    bash "$CFF_PLUGIN_DIR/skills/ticket-detect-resume/detect-resume.sh" "$TID" 2>"$d/stderr") |
    sed -n 's/^ *RESUME_STEP: *//p'
}

STRAY='T|META|schema|info|1
T|META|autonomy|info|manual
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)'
LATER='T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved
T|IMPLEMENT|implement|done|Smooth'

# T80 (resume): a stray gate-done line routes to STEP_4 today; under the
# flag only fleetd's own position past the gate does.
test_detect_resume_no_gate_skip_from_lines() {
  local s
  s=$(_dr "$WORK/d1" "$STRAY")
  [ "$s" = STEP_4 ] || {
    echo "unset: $s"
    return 1
  }
  s=$(_dr "$WORK/d1" "$STRAY" CONTROL_POSITION=)
  [ "$s" = STEP_3 ] || {
    echo "facts, no position: $s"
    return 1
  }
  s=$(_dr "$WORK/d1" "$STRAY" CONTROL_POSITION=STEP_3)
  [ "$s" = STEP_3 ] || return 1
  s=$(_dr "$WORK/d1" "$STRAY" CONTROL_POSITION=STEP_4)
  [ "$s" = STEP_4 ] || {
    echo "facts at STEP_4: $s"
    return 1
  }
  # A later phase's line is no way past the gate either.
  s=$(_dr "$WORK/d1" "$LATER" CONTROL_POSITION=STEP_2)
  [ "$s" = STEP_3 ] || {
    echo "later line: $s"
    return 1
  }
  s=$(_dr "$WORK/d1" "$LATER" CONTROL_POSITION='STEP_5#0')
  [ "$s" = STEP_4_5 ]
}

test_detect_resume_missing_file_is_today() {
  local s
  s=$(_dr "$WORK/d2" "$STRAY" -)
  [ "$s" = STEP_4 ] && grep -q '^control-facts: ' "$WORK/d2/stderr" || {
    echo "missing file: $s"
    return 1
  }
  s=$(CF_STATE=unavailable _dr "$WORK/d2" "$STRAY" CONTROL_POSITION=)
  [ "$s" = STEP_4 ] || {
    echo "unavailable: $s"
    return 1
  }
  # A home copy without control-facts.sh still finds the plugin's own copy
  # beside detect-resume.sh; the lib-absent case is
  # test_autonomy_without_the_lib_is_the_log.
}

# ── approve.sh: the person-side switch (F11l, F14) ──────────────────────────

APF=APF-1
APPROVE_SH="$CFF_PLUGIN_DIR/skills/ticket-approve/approve.sh"

_tenv() {
  local t="$1"
  shift
  (
    cd "$t" || exit 1
    unset LOG_FILE TAP_LOG TICKET_ID FLEET_STATE_DIR FLEETD_WORKSPACE FLEET_CONTROL_STATE_DIR
    export HOME="$t/home" PATH="$t/home/bin:$PATH" USER=tester \
      FLEET_FENCE_ENFORCE=false OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$t/drivers" \
      CLAUDE_SKILLS_LIB="$t/home/.claude/skills/lib" FLEET_PIPELINE_LOG_DIR="$t/logs" \
      TICKET_FLOW_LOCK_DIR="$t/locks" TICKET_TMP_DIR="$t/tmp" REPOS_ROOT="$t/repos" \
      FLOW_SH="$CFF_PLUGIN_DIR/skills/ticket-flow/flow.sh"
    "$@"
  )
}

_apf_build() {
  local t="$1"
  rm -rf "$t"
  mkdir -p "$t/logs" "$t/repos" "$t/drivers" "$t/locks" "$t/tmp" "$t/$APF--test"
  chmod 700 "$t/tmp"
  cff_home "$t/home"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$t/drivers/linear.sh"
  chmod +x "$t/drivers/linear.sh"
  printf '# Fix\n\n## Change\nGuard the null case.\n\n## Completion Checklist\n- [ ] change it\n' >"$t/$APF--test/simple-fix.md"
  printf '# Notes\n\n## Session Log\n' >"$t/$APF--test/notes.md"
  printf '2026-07-01T09:00:00Z|META|schema|info|1\n2026-07-01T09:00:00Z|META|autonomy|info|semi-auto\n' >"$t/logs/$APF-pipeline.log"
  _tenv "$t" human_env bash -c '
    source "$CLAUDE_SKILLS_LIB/manifest-write.sh"
    ensure_ticket_manifest "$1" >/dev/null 2>&1 || exit 1
    set_ticket_stage "$1" Approve >/dev/null
  ' _ "$APF"
}

_apf_run() {
  local t="$1" rc=0
  _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  sed -i 's/\x1b\[[0-9;]*m//g' "$t/shown"
  echo "$rc"
}

_apf_manifest() { jq -cS 'del(.updated_at, .approved_plan.recorded_at, .last_approval.at)' "$1/repos/.ticket-auto/initiatives/_adhoc/tickets/$APF/planner/manifest.json"; }

# F11l: a stale switch (a dead pid) and a leftover ledger change nothing.
test_approve_stale_switch_changes_nothing() {
  local a="$WORK/ap-a" b="$WORK/ap-b" ra rb
  _apf_build "$a" && _apf_build "$b" || return 1
  printf 'FLEETD_PID=999999999\nFLEETD_START=12\n' >"$b/repos/control-facts.on"
  mkdir -p "$b/repos/control-ledger" "$b/repos/ticket-facts"
  _facts "$b/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=1
  ra=$(_apf_run "$a")
  rb=$(_apf_run "$b")
  [ "$ra" = 0 ] && [ "$ra" = "$rb" ] || {
    echo "exit $ra vs $rb"
    return 1
  }
  diff <(sed "s#$a#@W@#g" "$a/shown") <(sed "s#$b#@W@#g" "$b/shown") >/dev/null || {
    echo "terminal differs"
    return 1
  }
  [ "$(_apf_manifest "$a" | sed "s#$a#@W@#g")" = "$(_apf_manifest "$b" | sed "s#$b#@W@#g")" ] &&
    ! grep -q 'control_decision' "$b/shown" &&
    [ -z "$(ls -A "$b/repos/control-ledger")" ]
}

_apf_live() {
  local t="$1"
  _fake_fleetd "$t/fake"
  printf 'FLEETD_PID=%s\nFLEETD_START=%s\n' "$FAKE_PID" "$FAKE_START" >"$t/repos/control-facts.on"
}

test_approve_running_worker_records_nothing() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/ap-c" rc
  _apf_build "$t" || return 1
  _apf_live "$t"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=1
  local before
  before=$(_apf_manifest "$t")
  rc=$(_apf_run "$t")
  [ "$rc" = 21 ] && grep -q "a worker of $APF is running" "$t/shown" &&
    [ "$before" = "$(_apf_manifest "$t")" ]
}

# S4: a worker that starts while the question is on screen: the answer
# records nothing (checked again after the answer).
test_approve_worker_started_during_the_prompt_records_nothing() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/ap-f" rc before
  _apf_build "$t" || return 1
  _apf_live "$t"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  mkdir -p "$t/repos/control-ledger"
  before=$(_apf_manifest "$t")
  rc=0
  HUMAN_PTY_BEFORE_ANSWER="printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_WORKER_RUNNING=1\n' >'$t/repos/ticket-facts/$APF.facts'" \
    _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  [ "$rc" = 21 ] && grep -q "a worker of $APF is running" "$t/shown" &&
    [ "$before" = "$(_apf_manifest "$t")" ] || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
  ! grep -qh '"kind": *"decision"\|"kind":"decision"' "$t/repos/control-ledger"/*.jsonl 2>/dev/null
}

# F14: with a live switch and a ledger directory, the person's decision is in
# the ledger; with no ledger directory, exactly today's output.
test_approve_records_the_terminal_decision() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/ap-d" rc
  _apf_build "$t" || return 1
  _apf_live "$t"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0
  # The development root, so plugin_root finds this checkout's fleet-controller.
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  mkdir -p "$t/repos/control-ledger"
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -q '^control_decision=recorded' "$t/shown" || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
  grep -h '"kind": *"decision"\|"kind":"decision"' "$t/repos/control-ledger"/*.jsonl | grep -q "\"$APF\"" || {
    echo "no decision record"
    return 1
  }
  # The decision names the plan approve.sh showed (plan-id before the
  # prompt, --expect-content-id at the record).
  local shown_id
  shown_id=$(python3 "$REPO_ROOT/fleet-controller/fleetd/terminal_decision.py" plan-id \
    --ticket "$APF" --ticket-dir "$t/$APF--test" --plan simple-fix | sed -n 's/^CONTENT_ID=//p')
  [ -n "$shown_id" ] && grep -h '"kind": *"decision"\|"kind":"decision"' "$t/repos/control-ledger"/*.jsonl |
    grep -q "$shown_id" || {
    echo "decision not bound to the shown plan ($shown_id)"
    return 1
  }
  # The same run with no ledger directory: no control_decision line.
  local u="$WORK/ap-e"
  _apf_build "$u" || return 1
  _apf_live "$u"
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$u/home/.claude/skills/lib/.plugin-root"
  rc=$(_apf_run "$u")
  [ "$rc" = 0 ] && ! grep -q 'control_decision' "$u/shown" && [ ! -e "$u/repos/control-ledger" ]
}

# SHOULD-FIX 3 (round 2): content the bash plan binding does not hash but
# plan-v1 does (notes.md outside Session Log and Review Notes) changes while
# the question is on screen. The approval stands (the bash binding is the
# pipeline's rule); fleetd's ledger records no decision for a plan the
# person did not read (`--expect-content-id`, PLAN_CHANGED).
test_approve_plan_changed_on_screen_records_no_decision() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/ap-g" rc=0
  _apf_build "$t" || return 1
  _apf_live "$t"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  mkdir -p "$t/repos/control-ledger"
  HUMAN_PTY_BEFORE_ANSWER="printf '\n## Open Questions\n- [ ] which null case?\n' >>'$t/$APF--test/notes.md'" \
    _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  sed -i 's/\x1b\[[0-9;]*m//g' "$t/shown"
  [ "$rc" = 0 ] && grep -q '^approved=true' "$t/shown" &&
    grep -q '^control_decision=failed' "$t/shown" &&
    grep -q 'PLAN_CHANGED' "$t/shown" || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
  ! grep -qh '"kind": *"decision"\|"kind":"decision"' "$t/repos/control-ledger"/*.jsonl 2>/dev/null
}

human_pty_init
for t in test_load_unset_is_silent_and_reads_nothing test_load_ok_sets_the_names \
  test_load_unknown_words_are_no_value test_load_missing_unusable_is_today_plus_one_line \
  test_past_gate test_control_root_rule test_switch_live_only_for_a_live_fleetd \
  test_autonomy_control_mode_only_tightens test_autonomy_missing_file_is_the_log_plus_one_line \
  test_autonomy_without_the_lib_is_the_log test_stale_or_renamed_file_only_tightens \
  test_autonomy_missing_file_said_once_per_shell test_detect_resume_no_gate_skip_from_lines \
  test_detect_resume_missing_file_is_today test_approve_stale_switch_changes_nothing \
  test_approve_running_worker_records_nothing \
  test_approve_worker_started_during_the_prompt_records_nothing \
  test_approve_records_the_terminal_decision \
  test_approve_plan_changed_on_screen_records_no_decision; do
  _run "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
