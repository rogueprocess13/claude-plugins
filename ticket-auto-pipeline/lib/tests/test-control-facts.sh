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
# Fake fleetd pids, one per line. A file, not an array: _rj starts fakes in
# a subshell (inside a command substitution), whose array changes never
# reach this shell's EXIT trap, so those fakes outlived the run.
FAKES_FILE="$WORK/fake-fleetd.pids"
_cleanup() {
  local p
  if [ -f "$FAKES_FILE" ]; then
    while read -r p; do
      # Only a fake of this run: a pid can be reused once its fake is gone.
      [ -n "$p" ] && grep -qF "$WORK/" "/proc/$p/cmdline" 2>/dev/null &&
        kill "$p" 2>/dev/null || true
    done <"$FAKES_FILE"
  fi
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
# command substitution) or in a subshell: the pid goes to FAKES_FILE, so
# the EXIT trap stops it either way.
FAKE_PID=""
FAKE_START=""
_fake_fleetd() {
  local d="$1" stat rest
  mkdir -p "$d/fleetd"
  printf 'import time\ntime.sleep(600)\n' >"$d/fleetd/__main__.py"
  python3 "$d/fleetd/__main__.py" </dev/null >/dev/null 2>&1 &
  FAKE_PID=$!
  printf '%s\n' "$FAKE_PID" >>"$FAKES_FILE"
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

# ── Slice 4b: approve.sh's question step ───────────────────────────────────
FC_DIR="$REPO_ROOT/fleet-controller"
# _qkey <bullet line> — the 12-character key prefix fleetd gives its text.
_qkey() {
  python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from fleetd import facts; print(facts.question_key(facts.normalise_question(sys.argv[2]))[:12])' "$FC_DIR" "$1"
}
# The question tests keep the ticket dir under REPOS_ROOT, where fleetd's
# facts (and terminal_decision.py questions) look for notes.md.
_apf_build_q() {
  _apf_build "$1" || return 1
  mv "$1/$APF--test" "$1/repos/"
}
_apf_ready_live() {
  local t="$1"
  _apf_build_q "$t" || return 1
  _apf_live "$t"
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0
  [ "$(_apf_run "$t")" = 0 ] || return 1
  grep -q '^already_approved=false' "$t/shown"
}
_apf_outbox_approvals() { grep -c '"human-approved"' "$1/logs/$APF-outbox.jsonl" 2>/dev/null || true; }
_apf_decisions() { cat "$1/repos/control-ledger"/*.jsonl 2>/dev/null | jq -c 'select(.kind == "decision")' 2>/dev/null || true; }
_apf_mf() { cat "$1/repos/.ticket-auto/initiatives/_adhoc/tickets/$APF/planner/manifest.json"; }

# F11c2: a person approved; a worker appended a question; approve.sh asks
# once and records the release (ext.questions, via question-release) and
# questions_ack; no flow.sh call, no second human-approved event.
test_approve_release_on_an_approved_ticket() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-a" q k rc before
  _apf_ready_live "$t" || return 1
  mkdir -p "$t/repos/control-ledger"
  q='- [needs-human] Which currency applies to refunds?'
  printf '\n## Open Questions\n%s\n' "$q" >>"$t/repos/$APF--test/notes.md"
  k=$(_qkey "$q")
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k"
  before=$(_apf_outbox_approvals "$t")
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -q '^already_approved=true' "$t/shown" &&
    grep -q "Open questions for $APF (1):" "$t/shown" &&
    grep -qF "  $k  Which currency applies to refunds?" "$t/shown" &&
    grep -q "Type $APF to confirm" "$t/shown" &&
    grep -q '^control_decision=recorded' "$t/shown" &&
    grep -q '^questions_released=1' "$t/shown" || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
  [ "$(_apf_mf "$t" | jq -c '.questions_ack.keys')" = "[\"$k\"]" ] &&
    [ "$(_apf_mf "$t" | jq -r 'has("questions_unreleased")')" = false ] || {
    echo "manifest: $(_apf_mf "$t")"
    return 1
  }
  [ "$(_apf_outbox_approvals "$t")" = "$before" ] || {
    echo "a second human-approved event"
    return 1
  }
  _apf_decisions "$t" | jq -e --arg k "$k" --arg tid "$APF" \
    'select(.ext.via == "question-release" and .ext.questions == [$k])' >/dev/null || {
    echo "decisions: $(_apf_decisions "$t")"
    return 1
  }
}

# Review of #1002: a release the ledger refuses (the plan changed while the
# question was on screen, PLAN_CHANGED) writes no questions_ack, so fleetd's
# manifest path cannot release what the ledger refused.
test_approve_release_refused_writes_no_ack() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-r" q k rc=0
  _apf_ready_live "$t" || return 1
  mkdir -p "$t/repos/control-ledger"
  q='- [needs-human] Which currency applies to refunds?'
  printf '\n## Open Questions\n%s\n' "$q" >>"$t/repos/$APF--test/notes.md"
  k=$(_qkey "$q")
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k"
  HUMAN_PTY_BEFORE_ANSWER="printf '\n## Extra\nchanged on screen\n' >>'$t/repos/$APF--test/notes.md'" \
    _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  sed -i 's/\x1b\[[0-9;]*m//g' "$t/shown"
  [ "$rc" = 0 ] && grep -q '^control_decision=failed' "$t/shown" &&
    grep -q 'no question was released' "$t/shown" &&
    grep -q '^questions_released=0' "$t/shown" || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
  [ "$(_apf_mf "$t" | jq -r 'has("questions_ack")')" = false ] || {
    echo "manifest: $(_apf_mf "$t")"
    return 1
  }
  [ -z "$(_apf_decisions "$t")" ]
}

# S6 (review of #1002): the release step on an already-approved ticket with
# a wrong answer: no questions_ack and no decision in the ledger.
test_approve_release_wrong_answer_records_nothing() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-w" q k rc=0 before
  _apf_ready_live "$t" || return 1
  mkdir -p "$t/repos/control-ledger"
  q='- [needs-human] Which currency applies to refunds?'
  printf '\n## Open Questions\n%s\n' "$q" >>"$t/repos/$APF--test/notes.md"
  k=$(_qkey "$q")
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k"
  before=$(_apf_manifest "$t")
  _tenv "$t" human_pty "NOT-$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  sed -i 's/\x1b\[[0-9;]*m//g' "$t/shown"
  grep -q "Open questions for $APF (1):" "$t/shown" &&
    ! grep -q '^questions_released=1' "$t/shown" &&
    [ "$(_apf_mf "$t" | jq -r 'has("questions_ack")')" = false ] &&
    [ "$before" = "$(_apf_manifest "$t")" ] &&
    [ -z "$(_apf_decisions "$t")" ] || {
    echo "rc=$rc"
    cat "$t/shown"
    echo "manifest: $(_apf_mf "$t")"
    echo "decisions: $(_apf_decisions "$t")"
    return 1
  }
}

# The manifest's questions_unreleased alone (no count in the facts file)
# also opens the step; a worker running records nothing (exit 21).
test_approve_release_worker_running_records_nothing() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-b" rc before
  _apf_ready_live "$t" || return 1
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$t/repos/$APF--test/notes.md"
  local mp="$t/repos/.ticket-auto/initiatives/_adhoc/tickets/$APF/planner/manifest.json"
  jq '.questions_unreleased = 1' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=1
  before=$(_apf_manifest "$t")
  rc=$(_apf_run "$t")
  [ "$rc" = 21 ] && grep -q "a worker of $APF is running" "$t/shown" &&
    [ "$before" = "$(_apf_manifest "$t")" ] || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# A worker that starts while the questions are on screen: nothing written.
test_approve_release_worker_started_during_the_prompt() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-c" rc=0 before
  _apf_ready_live "$t" || return 1
  mkdir -p "$t/repos/control-ledger"
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$t/repos/$APF--test/notes.md"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1
  before=$(_apf_manifest "$t")
  HUMAN_PTY_BEFORE_ANSWER="printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_WORKER_RUNNING=1\n' >'$t/repos/ticket-facts/$APF.facts'" \
    _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  [ "$rc" = 21 ] && [ "$before" = "$(_apf_manifest "$t")" ] && [ -z "$(_apf_decisions "$t")" ] || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# F11m2: a prefix planted in CONTROL_OPEN_KEYS with no bullet and no stored
# text is shown (marked) and goes into questions_ack; no ledger directory:
# no control_decision line, questions_ack still written.
test_approve_planted_prefix_shown_and_acknowledged() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-d" rc
  _apf_ready_live "$t" || return 1
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 CONTROL_OPEN_KEYS=aaaaaaaaaaaa
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -qx '  aaaaaaaaaaaa (no longer an open bullet in notes.md)' <(tr -d '\r' <"$t/shown") &&
    ! grep -q 'control_decision' "$t/shown" &&
    grep -q '^questions_released=1' "$t/shown" &&
    [ "$(_apf_mf "$t" | jq -c '.questions_ack.keys')" = '["aaaaaaaaaaaa"]' ] || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# F19: a deleted bullet, a reworded one and a short one struck with an
# answer tail: all three keys shown with the mark (plus the reworded text
# as a new bullet), all acknowledged.
test_approve_deleted_reworded_struck_shown_with_the_mark() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-e" rc k1 k2 k3 k4
  _apf_ready_live "$t" || return 1
  k1=$(_qkey '- [needs-human] Should archived handovers be included?')
  k2=$(_qkey '- [needs-human] Which currency applies to refunds?')
  k3=$(_qkey '- [needs-human] Q2?')
  k4=$(_qkey '- [needs-human] Which currency do refunds use?')
  printf '\n## Open Questions\n- [needs-human] Which currency do refunds use?\n- ~~[needs-human] Q2?~~ yes\n' >>"$t/repos/$APF--test/notes.md"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=3 "CONTROL_OPEN_KEYS=$k1,$k2,$k3"
  rc=$(_apf_run "$t")
  local shown
  shown=$(tr -d '\r' <"$t/shown")
  [ "$rc" = 0 ] && grep -q "Open questions for $APF (4):" <<<"$shown" &&
    [ "$(grep -c '(no longer an open bullet in notes.md)' <<<"$shown")" = 3 ] &&
    grep -qx "  $k4  Which currency do refunds use?" <<<"$shown" &&
    [ "$(_apf_mf "$t" | jq -c '.questions_ack.keys | sort')" = "$(jq -nc --arg a "$k1" --arg b "$k2" --arg c "$k3" --arg d "$k4" '[$a,$b,$c,$d] | sort')" ] || {
    echo "rc=$rc"
    cat "$t/shown"
    _apf_mf "$t"
    return 1
  }
}

# Two folders (the ticket dir in the tickets root, where approve.sh runs,
# and none under REPOS_ROOT): a recorded question and a new bullet. The
# listing and plan-approval's check of it read the same notes.md, so the
# release goes through. Before 0.223.1 the listing read REPOS_ROOT only,
# missed the new bullet, and the check refused every time (stuck).
test_approve_two_folders_lists_what_plan_approval_checks() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-two" rc k1 k2
  _apf_build "$t" || return 1
  _apf_live "$t"
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0
  [ "$(_apf_run "$t")" = 0 ] && grep -q "^already_approved=false" "$t/shown" || {
    echo "first run:"
    cat "$t/shown"
    return 1
  }
  mkdir -p "$t/repos/control-ledger"
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n- [needs-human] And which rounding rule?\n' >>"$t/$APF--test/notes.md"
  k1=$(_qkey '- [needs-human] Which currency applies?')
  k2=$(_qkey '- [needs-human] And which rounding rule?')
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k1"
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -q "Open questions for $APF (2):" "$t/shown" &&
    grep -qF "  $k2  And which rounding rule?" "$t/shown" &&
    ! grep -q 'changed while they were on screen' "$t/shown" &&
    grep -q '^questions_released=2' "$t/shown" || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# The list changes while it is on screen: no decision, no questions_ack.
test_approve_questions_changed_records_no_release() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-f" rc=0 k
  _apf_ready_live "$t" || return 1
  mkdir -p "$t/repos/control-ledger"
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$t/repos/$APF--test/notes.md"
  k=$(_qkey '- [needs-human] Which currency applies?')
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k"
  HUMAN_PTY_BEFORE_ANSWER="printf -- '- [needs-human] And which rounding rule?\n' >>'$t/repos/$APF--test/notes.md'" \
    _tenv "$t" human_pty "$APF" bash "$APPROVE_SH" "$APF" >"$t/shown" 2>&1 || rc=$?
  [ "$rc" = 0 ] && grep -q 'changed while they were on screen' "$t/shown" &&
    grep -q '^questions_released=0' "$t/shown" &&
    [ "$(_apf_mf "$t" | jq -r 'has("questions_ack")')" = false ] &&
    ! _apf_decisions "$t" | grep -q 'question-release' || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# A fresh approval with questions open: the block is shown, the decision
# carries ext.questions, questions_ack is written.
test_approve_fresh_with_questions() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-g" rc k
  _apf_build_q "$t" || return 1
  _apf_live "$t"
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$t/home/.claude/skills/lib/.plugin-root"
  mkdir -p "$t/repos/control-ledger"
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$t/repos/$APF--test/notes.md"
  k=$(_qkey '- [needs-human] Which currency applies?')
  _facts "$t/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=0 CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=$k"
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -q '^already_approved=false' "$t/shown" &&
    grep -q "Open questions for $APF (1):" "$t/shown" &&
    grep -q '^control_decision=recorded' "$t/shown" &&
    grep -q '^questions_released=1' "$t/shown" &&
    [ "$(_apf_mf "$t" | jq -c '.questions_ack.keys')" = "[\"$k\"]" ] &&
    _apf_decisions "$t" | jq -e --arg k "$k" 'select(.ext.questions == [$k] and (.ext.via // "") != "question-release")' >/dev/null || {
    echo "rc=$rc"
    cat "$t/shown"
    _apf_decisions "$t"
    return 1
  }
}

# Already approved, unreleased count but fleetd lists nothing: no prompt,
# an empty questions_ack clears the gate's count.
test_approve_empty_list_clears_the_count() {
  [ -r /proc/self/stat ] || return 0
  local t="$WORK/q-h" rc
  _apf_ready_live "$t" || return 1
  local mp="$t/repos/.ticket-auto/initiatives/_adhoc/tickets/$APF/planner/manifest.json"
  jq '.questions_unreleased = 2' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
  rc=$(_apf_run "$t")
  [ "$rc" = 0 ] && grep -q 'no open question of' "$t/shown" &&
    ! grep -q 'Type .* to confirm' "$t/shown" &&
    grep -q '^questions_released=0' "$t/shown" &&
    [ "$(_apf_mf "$t" | jq -c '.questions_ack.keys')" = '[]' ] &&
    [ "$(_apf_mf "$t" | jq -r 'has("questions_unreleased")')" = false ] || {
    echo "rc=$rc"
    cat "$t/shown"
    return 1
  }
}

# F11l: flag off, a manifest with questions_unreleased on a ticket already
# approved, a stale switch (dead pid): output, exit and manifest as with no
# switch at all.
test_approve_stale_switch_with_questions_unreleased() {
  local a="$WORK/q-la" b="$WORK/q-lb" ra rb x mp
  for x in "$a" "$b"; do
    _apf_build "$x" || return 1
    [ "$(_apf_run "$x")" = 0 ] || return 1
    mp="$x/repos/.ticket-auto/initiatives/_adhoc/tickets/$APF/planner/manifest.json"
    jq '.questions_unreleased = 2' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
    printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$x/$APF--test/notes.md"
  done
  printf 'FLEETD_PID=999999999\nFLEETD_START=12\n' >"$b/repos/control-facts.on"
  mkdir -p "$b/repos/control-ledger"
  _facts "$b/repos/ticket-facts" "$APF" CONTROL_OPEN_UNRELEASED=2 CONTROL_OPEN_KEYS=aaaaaaaaaaaa
  ra=$(_apf_run "$a")
  rb=$(_apf_run "$b")
  [ "$ra" = 0 ] && [ "$ra" = "$rb" ] && grep -q '^already_approved=true' "$a/shown" || {
    echo "exit $ra vs $rb"
    return 1
  }
  diff <(sed "s#$a#@W@#g" "$a/shown") <(sed "s#$b#@W@#g" "$b/shown") || {
    echo "terminal differs"
    return 1
  }
  [ "$(_apf_manifest "$a" | sed "s#$a#@W@#g")" = "$(_apf_manifest "$b" | sed "s#$b#@W@#g")" ] &&
    [ -z "$(ls -A "$b/repos/control-ledger")" ]
}

# approve.sh with lib/control-facts.sh absent (an older synced lib) and a
# live switch: today's output.
test_approve_without_the_lib_is_today() {
  [ -r /proc/self/stat ] || return 0
  local a="$WORK/q-ma" b="$WORK/q-mb" ra rb
  _apf_build "$a" && _apf_build "$b" || return 1
  _apf_live "$b"
  rm -f "$b/home/.claude/skills/lib/control-facts.sh"
  _facts "$b/repos/ticket-facts" "$APF" CONTROL_WORKER_RUNNING=1 CONTROL_OPEN_UNRELEASED=1
  # approve.sh also looks beside itself; a copy of the skill dir without the
  # lib next to it makes the lib truly absent.
  mkdir -p "$b/skill/skills/ticket-approve"
  cp "$APPROVE_SH" "$b/skill/skills/ticket-approve/approve.sh"
  ra=$(_apf_run "$a")
  local rc=0
  _tenv "$b" human_pty "$APF" bash "$b/skill/skills/ticket-approve/approve.sh" "$APF" >"$b/shown" 2>&1 || rc=$?
  sed -i 's/\x1b\[[0-9;]*m//g' "$b/shown"
  [ "$ra" = 0 ] && [ "$rc" = 0 ] &&
    diff <(sed "s#$a#@W@#g" "$a/shown") <(sed "s#$b#@W@#g" "$b/shown") >/dev/null || {
    echo "rc $ra vs $rc"
    diff <(sed "s#$a#@W@#g" "$a/shown") <(sed "s#$b#@W@#g" "$b/shown")
    return 1
  }
}

# ── Slice 4b: reject.sh (F20, F20b, F22, D3a) ──────────────────────────────
REJECT_TEST="$CFF_TESTS_DIR/test-control-facts-off-reject.sh"
# _rj <dir> <setup> — in a subshell with the frozen fixture's helpers: build
# the reject-approve case, run <setup> (a function name here), run reject.sh
# as the fixture does; prints the recording.
_rj() {
  local t="$1" setup="$2"
  (
    # shellcheck source=test-control-facts-off-reject.sh
    _hp="$HUMAN_PTY_DIR"
    REJECT_FIXTURE_LIB=1 source "$REJECT_TEST"
    HUMAN_PTY_DIR="$_hp"
    rm -rf "$t"
    mkdir -p "$t"
    reject_fixture_build "$t" approve || exit 1
    "$setup" "$t"
    reject_fixture_run "$t" reject-approve approve tid pty
  )
}
_rj_none() { :; }
_rj_leftover() { mkdir -p "$1/repos/control-ledger" "$1/repos/ticket-facts"; }
_rj_stale() {
  printf 'FLEETD_PID=999999999\nFLEETD_START=12\n' >"$1/repos/control-facts.on"
  mkdir -p "$1/repos/control-ledger"
}
_rj_live_common() {
  _fake_fleetd "$1/fake"
  printf 'FLEETD_PID=%s\nFLEETD_START=%s\n' "$FAKE_PID" "$FAKE_START" >"$1/repos/control-facts.on"
  printf '%s\n' "$CFF_PLUGIN_DIR" >"$1/home/.claude/skills/lib/.plugin-root"
}
_rj_live() {
  _rj_live_common "$1"
  mkdir -p "$1/repos/control-ledger"
}
_rj_live_noledger() { _rj_live_common "$1"; }
_rj_fixture() { cat "$CFF_FIX_ROOT/reject/reject-approve.txt"; }
_rj_mp() { echo "$1/repos/.ticket-auto/initiatives/_adhoc/tickets/RJF-1/planner/manifest.json"; }

# F20 + F22: no switch, with and without a leftover ledger directory: the
# frozen recording, byte for byte.
test_reject_flag_off_matches_the_fixture() {
  local out
  out=$(_rj "$WORK/rj-a" _rj_none)
  diff <(_rj_fixture) <(printf '%s\n' "$out") >/dev/null || {
    echo "no switch differs"
    diff <(_rj_fixture) <(printf '%s\n' "$out")
    return 1
  }
  out=$(_rj "$WORK/rj-b" _rj_leftover)
  diff <(_rj_fixture) <(printf '%s\n' "$out") >/dev/null &&
    [ -z "$(ls -A "$WORK/rj-b/repos/control-ledger")" ] || {
    echo "leftover ledger differs"
    diff <(_rj_fixture) <(printf '%s\n' "$out")
    return 1
  }
}

# F20b: a stale switch: the rejection stands as today, one stderr line, no
# decision, no last_reject.
test_reject_stale_switch_one_line_nothing_new() {
  local out
  out=$(_rj "$WORK/rj-c" _rj_stale)
  diff <(_rj_fixture) <(printf '%s\n' "$out" | grep -v 'fleetd is not running with control facts') >/dev/null &&
    [ "$(grep -c '^ticket-reject: fleetd is not running with control facts; the class was not reset' <<<"$out")" = 1 ] &&
    [ "$(jq -r 'has("last_reject")' "$(_rj_mp "$WORK/rj-c")")" = false ] &&
    [ -z "$(ls -A "$WORK/rj-c/repos/control-ledger")" ] || {
    echo "$out"
    return 1
  }
}

# A live switch with a ledger: a plan-approval decision with answer reject
# in the ledger, last_reject in the manifest, control_decision=recorded.
# R2-1 (round 2 of the slice 4b review): the decision carries the stage
# reject.sh read before human-reject (`ext.stage`, Approve here).
test_reject_live_records_decision_and_last_reject() {
  [ -r /proc/self/stat ] || return 0
  local out t="$WORK/rj-d"
  out=$(_rj "$t" _rj_live)
  grep -q '^## exit$' <<<"$out" && [ "$(sed -n '/^## exit$/{n;p;}' <<<"$out")" = 0 ] &&
    grep -q '^control_decision=recorded' <<<"$out" &&
    [[ "$(jq -r '.last_reject.at // empty' "$(_rj_mp "$t")")" =~ ^[0-9]{4}-.*Z$ ]] &&
    cat "$t/repos/control-ledger"/*.jsonl | jq -e 'select(.kind == "decision" and .ticket == "RJF-1" and .answer == "reject" and .ext.stage == "Approve")' >/dev/null || {
    echo "$out"
    cat "$t/repos/control-ledger"/*.jsonl 2>/dev/null
    return 1
  }
}

# A live switch with no ledger directory: last_reject written, the entry
# silent, the terminal as the fixture.
test_reject_live_no_ledger_writes_last_reject_only() {
  [ -r /proc/self/stat ] || return 0
  local out t="$WORK/rj-e"
  out=$(_rj "$t" _rj_live_noledger)
  [ -n "$(jq -r '.last_reject.at // empty' "$(_rj_mp "$t")")" ] &&
    ! grep -q 'control_decision' <<<"$out" &&
    diff <(_rj_fixture | sed -n '/^## terminal$/,/^## manifest after$/p') \
      <(printf '%s\n' "$out" | sed -n '/^## terminal$/,/^## manifest after$/p') >/dev/null || {
    echo "$out"
    return 1
  }
}

# S4 (review of #1002): a live switch and a running worker: the rejection
# stands (exit 0), one line says fleetd does not count it.
_rj_live_running() {
  _rj_live "$1"
  _facts "$1/repos/ticket-facts" RJF-1 CONTROL_WORKER_RUNNING=1
}
test_reject_with_a_running_worker_says_one_line() {
  [ -r /proc/self/stat ] || return 0
  local out t="$WORK/rj-f"
  out=$(_rj "$t" _rj_live_running)
  [ "$(sed -n '/^## exit$/{n;p;}' <<<"$out")" = 0 ] &&
    [ "$(grep -c '^ticket-reject: a worker of RJF-1 is running; fleetd does not count this rejection' <<<"$out")" = 1 ] || {
    echo "$out"
    return 1
  }
  # No running worker: no such line.
  out=$(_rj "$WORK/rj-g" _rj_live)
  ! grep -q 'a worker of RJF-1 is running' <<<"$out" || {
    echo "$out"
    return 1
  }
}

# reject.sh with lib/control-facts.sh absent and a live switch: the frozen
# recording (nothing new), and reject.sh under `set -u` with the names unset.
test_reject_without_the_lib_and_under_nounset() {
  [ -r /proc/self/stat ] || return 0
  local out t="$WORK/rj-f"
  _rj_nolib() {
    _rj_live "$1"
    rm -f "$1/home/.claude/skills/lib/control-facts.sh"
    mkdir -p "$1/skill/skills/ticket-reject"
    cp "$CFF_PLUGIN_DIR/skills/ticket-reject/reject.sh" "$1/skill/skills/ticket-reject/reject.sh"
  }
  out=$(
    # shellcheck source=test-control-facts-off-reject.sh
    _hp="$HUMAN_PTY_DIR"
    REJECT_FIXTURE_LIB=1 source "$REJECT_TEST"
    HUMAN_PTY_DIR="$_hp"
    rm -rf "$t"
    mkdir -p "$t"
    reject_fixture_build "$t" approve || exit 1
    _rj_nolib "$t"
    REJECT_SH="$t/skill/skills/ticket-reject/reject.sh"
    reject_fixture_run "$t" reject-approve approve tid pty
  )
  diff <(_rj_fixture) <(printf '%s\n' "$out") >/dev/null || {
    echo "no lib differs"
    diff <(_rj_fixture) <(printf '%s\n' "$out")
    return 1
  }
  local u="$WORK/rj-g"
  out=$(
    _hp="$HUMAN_PTY_DIR"
    REJECT_FIXTURE_LIB=1 source "$REJECT_TEST"
    HUMAN_PTY_DIR="$_hp"
    rm -rf "$u"
    mkdir -p "$u"
    reject_fixture_build "$u" approve || exit 1
    REJECT_SH_ORIG="$REJECT_SH"
    printf '#!/usr/bin/env bash\nset -u\nunset CONTROL_DECISION TERMINAL_DECISION CODE\nsource "%s" "$@"\n' "$REJECT_SH_ORIG" >"$u/nounset.sh"
    REJECT_SH="$u/nounset.sh"
    reject_fixture_run "$u" reject-approve approve tid pty
  )
  diff <(_rj_fixture) <(printf '%s\n' "$out") >/dev/null || {
    echo "set -u differs"
    diff <(_rj_fixture) <(printf '%s\n' "$out")
    return 1
  }
}

# worker-zone.sh is not beside control-facts.sh (a sync copies it late, or
# the synced lib is an older one). Nobody can then say which user control
# is, so nothing is "control's own": no enforced mark, no copy of the plan,
# no answers file, with a deployment file and without one. The stand-in
# functions name the deployment file by its fixed path, so the copy under
# test names a scratch file.
test_without_worker_zone_nothing_is_controls_own() {
  local lib="$WORK/nozone" x="$WORK/nozone-x" dep="$WORK/nozone-deployment.json" out want state
  # shellcheck disable=SC2016 # the text of the child shell
  local code='source "$1/control-facts.sh"
    declare -f _wz_absent >/dev/null && ! declare -f _wz_deployment >/dev/null || echo "not the stand-in functions"
    wz_managed; managed=$?
    control_facts_load T-1; rc=$?
    copy=$(control_plan_copy T-1); copy_rc=$?
    answers=$(control_answers_file T-1); answers_rc=$?
    echo "managed=$managed rc=$rc enforced=[${CONTROL_ENFORCED:-}] mode=[$CONTROL_MODE] copy=[$copy]$copy_rc answers=[$answers]$answers_rc"'
  mkdir -p "$lib" "$x/T-1.plan"
  cp "$CFF_LIB_DIR/ticket-tmp.sh" "$lib/"
  sed "s#/etc/fleet-controller/deployment.json#$dep#g" "$CFF_LIB_DIR/control-facts.sh" >"$lib/control-facts.sh"
  [ "$(grep -cF "$dep" "$lib/control-facts.sh")" -ge 2 ] || return 1
  _facts "$x" T-1 CONTROL_MODE=manual CONTROL_ENFORCED=1
  echo '{"answers":[],"rejection":null}' >"$x/answers.json"
  chmod -R go-w "$x"
  for state in absent managed one-user; do
    rm -f "$dep"
    case "$state" in
    managed) printf '{"version": 1, "two_user": true, "managed": true, "worker_uid": %s, "control_uid": %s}\n' "$((EUID + 1))" "$EUID" >"$dep" ;;
    one-user) echo '{"version": 1, "two_user": false, "managed": false}' >"$dep" ;;
    esac
    # Without the file nothing is managed; with one, whatever it says, the
    # stand-in cannot read it and answers "managed".
    want="managed=0"
    [ "$state" != absent ] || want="managed=1"
    want="$want rc=0 enforced=[] mode=[manual] copy=[]1 answers=[]1"
    out=$(env -u CLAUDE_SKILLS_LIB FLEET_CONTROL_FACTS_DIR="$x" bash -uc "$code" _ "$lib" 2>&1)
    [ "$out" = "$want" ] || {
      echo "deployment file $state: '$out', not '$want'"
      return 1
    }
  done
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
  test_approve_plan_changed_on_screen_records_no_decision \
  test_approve_release_on_an_approved_ticket \
  test_approve_release_refused_writes_no_ack \
  test_approve_release_wrong_answer_records_nothing \
  test_approve_release_worker_running_records_nothing \
  test_approve_release_worker_started_during_the_prompt \
  test_approve_planted_prefix_shown_and_acknowledged \
  test_approve_deleted_reworded_struck_shown_with_the_mark \
  test_approve_questions_changed_records_no_release \
  test_approve_two_folders_lists_what_plan_approval_checks \
  test_approve_fresh_with_questions \
  test_approve_empty_list_clears_the_count \
  test_approve_stale_switch_with_questions_unreleased \
  test_approve_without_the_lib_is_today \
  test_reject_flag_off_matches_the_fixture \
  test_reject_stale_switch_one_line_nothing_new \
  test_reject_live_records_decision_and_last_reject \
  test_reject_live_no_ledger_writes_last_reject_only \
  test_reject_with_a_running_worker_says_one_line \
  test_reject_without_the_lib_and_under_nounset \
  test_without_worker_zone_nothing_is_controls_own; do
  _run "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
