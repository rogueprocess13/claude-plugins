#!/usr/bin/env bash
# test-start-point.sh — the router counts from a person's start point
# (dispatch-faults-everywhere, slice R3): lib/start-point.sh,
# detect-resume.sh's three log counters and verify-checkpoint.sh's
# VERIFY_ATTEMPTS.
#
#   - fixtures/start-point/rows.tsv: the row rule, shared with fleetd's
#     start_book.row_ok (R1);
#   - fixtures/start-point/budget.tsv: the shared reset budget of
#     VERIFY_ATTEMPTS, shared with fleetd's resolve_loop_counters (R1);
#   - the guards only the bash side has (worker, generation, managed, form);
#   - detect-resume.sh end to end, with the name set, unset and refused, and
#     in a managed deployment.
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="$(cd -P "$HERE/../.." && pwd)"
FIX="$HERE/fixtures/start-point"
PASSED=0 FAILED=0
ok() { PASSED=$((PASSED + 1)); }
bad() {
  FAILED=$((FAILED + 1))
  echo "FAIL: $1"
}
is() { [ "$2" = "$3" ] && ok || bad "$1: '$2', not '$3'"; }

W=$(mktemp -d) || exit 1
W=$(cd -P "$W" && pwd) || exit 1
trap 'rm -rf "${W:?}"' EXIT
unset FLEET_START_POINT FLEET_WORKER_PID FLEET_GENERATION VERIFY_RESET_MAX \
  FLEET_CONTROL_STATE_DIR FLEET_PIPELINE_LOG_DIR FLEET_CONTROL_FACTS
LOG="$W/logs/T-1-pipeline.log"
mkdir -p "$W/logs"

# sp <ticket> — start_point_line in a fresh shell with this environment.
sp() { bash -c 'source "$0/lib/start-point.sh" && start_point_line "$1" "$2"' "$PLUGIN" "$1" "$LOG" 2>&1; }
# attempts — verify_attempt_count over $LOG in a fresh shell.
attempts() { bash -c 'source "$0/lib/verify-checkpoint.sh" && verify_attempt_count "$1"' "$PLUGIN" "$LOG" 2>&1; }

# ── The row rule (rows.tsv) ──────────────────────────────────────────────────
n=0
while IFS=$'\x1f' read -r name ticket line epoch cap want log; do
  n=$((n + 1))
  printf '%b' "$log" >"$LOG"
  got=$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 VERIFY_RESET_MAX="$cap" \
    FLEET_START_POINT="$ticket:7:$line:$epoch" sp T-1)
  is "rows.tsv $name" "$got" "$want"
done < <(grep -v '^#' "$FIX/rows.tsv" | tr '\t' '\037')
[ "$n" -ge 20 ] && ok || bad "rows.tsv: only $n cases read"

# ── The guards of the bash side ──────────────────────────────────────────────
printf 'T|META|schema|info|1\nT|VERIFY|verify|fail|x\nT|META|ticket-start|info|by=person epoch=1 from-line=2\n' >"$LOG"
export FLEET_WORKER_PID=1 FLEET_GENERATION=7
is "accepted" "$(FLEET_START_POINT=T-1:7:2:1 sp T-1)" 2
is "unset" "$(sp T-1)" 0
is "empty" "$(FLEET_START_POINT='' sp T-1)" 0
is "no FLEET_WORKER_PID" "$(FLEET_WORKER_PID='' FLEET_START_POINT=T-1:7:2:1 sp T-1)" 0
is "other generation" "$(FLEET_START_POINT=T-1:8:2:1 sp T-1)" 0
is "no FLEET_GENERATION" "$(FLEET_GENERATION='' FLEET_START_POINT=T-1:7:2:1 sp T-1)" 0
is "generation with a leading zero" "$(FLEET_GENERATION=07 FLEET_START_POINT=T-1:07:2:1 sp T-1)" 0
for v in garbage T-1 T-1:7 T-1:7:2 T-1:7:2:1:1 :7:2:1 T-1::2:1 T-1:7:-2:1 T-1:7:+2:1 \
  T-1:7:2:-1 'T-1:7: 2:1' 'T-1:7:2:1 ' T-1:7:9999999999:1 T-1:-7:2:1; do
  is "form '$v'" "$(FLEET_START_POINT="$v" sp T-1)" 0
done
is "counted ticket differs" "$(FLEET_START_POINT=T-1:7:2:1 sp T-2)" 0
is "no ticket" "$(FLEET_START_POINT=T-1:7:2:1 sp '')" 0
is "cap not a number counts as 2" "$(VERIFY_RESET_MAX=x FLEET_START_POINT=T-1:7:2:1 sp T-1)" 2
is "a huge cap, no error text" "$(VERIFY_RESET_MAX=99999999999999999999999 FLEET_START_POINT=T-1:7:2:1 sp T-1)" 2
is "no log" "$(LOG=$W/none.log FLEET_START_POINT=T-1:7:2:1 sp T-1)" 0
# A forged audit line alone, with the name unset, changes nothing.
is "forged line, name unset" "$(sp T-1)" 0
unset FLEET_WORKER_PID FLEET_GENERATION

# ── The shared budget (budget.tsv) ───────────────────────────────────────────
n=0
while IFS=$'\x1f' read -r name cap start ctl want log; do
  n=$((n + 1))
  printf '%b' "$log" >"$LOG"
  rm -f "$LOG.verify-ctl"
  [ -z "$ctl" ] || printf '%b' "$ctl" >"$LOG.verify-ctl"
  if [ "$start" = - ]; then
    got=$(VERIFY_RESET_MAX="$cap" attempts)
  else
    got=$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 VERIFY_RESET_MAX="$cap" \
      FLEET_START_POINT="T-1:7:$start" attempts)
  fi
  is "budget.tsv $name" "$got" "$want"
done < <(grep -v '^#' "$FIX/budget.tsv" | tr '\t' '\037')
[ "$n" -ge 10 ] && ok || bad "budget.tsv: only $n cases read"
rm -f "$LOG.verify-ctl"

# The verify checkpoint scope ends at an honoured start point too: a pass
# before a person's start is not skipped after it.
printf '%s\n' 'T|VERIFY|verify|waiting|' 'T|VERIFY|checkpoint|done|criterion-1-pass' \
  'T|META|ticket-start|info|by=person epoch=1 from-line=2' >"$LOG"
crit() { bash -c 'source "$0/lib/verify-checkpoint.sh" && verify_checkpoint_criterion "$1"' "$PLUGIN" "$LOG"; }
is "checkpoint, name unset" "$(crit)" 1
is "checkpoint after a start" "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:2:1 crit)" ""

# ticket-verify skips criteria 1..N, so a criterion with no pass line ends N.
printf 'T|VERIFY|checkpoint|done|criterion-%s-pass\n' 2 >"$LOG"
is "checkpoint, criterion 1 missing" "$(crit)" ""
printf 'T|VERIFY|checkpoint|done|criterion-%s-pass\n' 1 2 4 >"$LOG"
is "checkpoint, criterion 3 missing" "$(crit)" 2

# ── detect-resume.sh end to end ──────────────────────────────────────────────
# Lines 1-7 before the start, 8 the audit line, 9-12 after it.
DR_LOG='T|META|schema|info|1
T|PR-REVIEW|pr-review|done|WARN a
T|PR-REVIEW|pr-reconcile|done|cycle#1
T|GATE|reconcile|done|cycle#1|held: a
T|VERIFY|verify|waiting|
T|VERIFY|verify|fail|a
T|PR-REVIEW|pr-review|done|WARN b
T|META|ticket-start|info|by=person epoch=1 from-line=7
T|PR-REVIEW|pr-review|done|WARN c
T|GATE|reconcile|done|cycle#2
T|VERIFY|verify|waiting|
T|VERIFY|verify|fail|b'
# counters <plugin dir> — the four counters, one line.
counters() {
  local d out
  d=$(mktemp -d "$W/dr.XXXXXX")
  mkdir -p "$d/logs"
  printf '%s\n' "$DR_LOG" | sed 's/^T|/2026-12-18T10:00:00Z|/' >"$d/logs/T-1-pipeline.log"
  out=$(cd "$d" && CLAUDE_SKILLS_LIB="$1/lib" HOME="$W/home" bash "$1/skills/ticket-detect-resume/detect-resume.sh" T-1 2>/dev/null)
  printf '%s\n' "$out" | awk '$1 ~ /^(VERIFY_ATTEMPTS|ITERATION|RECONCILE_CYCLE|PR_FEEDBACK_CYCLE):$/ { printf "%s%s=%s", s, $1, $2; s = " " } END { print "" }'
}
WHOLE="VERIFY_ATTEMPTS:=2 ITERATION:=3 RECONCILE_CYCLE:=2 PR_FEEDBACK_CYCLE:=1"
AFTER="VERIFY_ATTEMPTS:=1 ITERATION:=1 RECONCILE_CYCLE:=1 PR_FEEDBACK_CYCLE:=0"
mkdir -p "$W/home"
is "detect-resume, name unset" "$(counters "$PLUGIN")" "$WHOLE"
is "detect-resume, unset, worker" "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 counters "$PLUGIN")" "$WHOLE"
is "detect-resume, start point" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:7:1 counters "$PLUGIN")" "$AFTER"
is "detect-resume, hand run" "$(FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:7:1 counters "$PLUGIN")" "$WHOLE"
is "detect-resume, other ticket" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-2:7:7:1 counters "$PLUGIN")" "$WHOLE"
is "detect-resume, other generation" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:6:7:1 counters "$PLUGIN")" "$WHOLE"
is "detect-resume, no matching audit line" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:6:1 counters "$PLUGIN")" "$WHOLE"
is "detect-resume, epoch over the cap" \
  "$(VERIFY_RESET_MAX=0 FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:7:1 counters "$PLUGIN")" "$WHOLE"

# A managed deployment: a copy whose worker-zone.sh reads $W/deployment.json.
mkdir -p "$W/p"
cp -r "$PLUGIN/lib" "$PLUGIN/skills" "$PLUGIN/.claude-plugin" "$W/p/"
sed -i "s#^_WZ_DEPLOYMENT=.*#_WZ_DEPLOYMENT=$W/deployment.json#
s#^_WZ_ROOT_UID=0\$#_WZ_ROOT_UID=$EUID#
s#^_WZ_TOP=.*#_WZ_TOP=$W#" "$W/p/lib/worker-zone.sh"
is "copy, no deployment file" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:7:1 counters "$W/p")" "$AFTER"
printf '{"version": 1, "two_user": true, "managed": true, "worker_uid": %s, "control_uid": %s}\n' \
  "$EUID" "$EUID" >"$W/deployment.json"
chmod 644 "$W/deployment.json"
is "detect-resume, managed" \
  "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:7:1 counters "$W/p")" "$WHOLE"
printf 'T|META|ticket-start|info|by=person epoch=1 from-line=1\n' >"$LOG"
is "start_point_line, managed" "$(FLEET_WORKER_PID=1 FLEET_GENERATION=7 FLEET_START_POINT=T-1:7:1:1 \
  bash -c 'source "$0/lib/start-point.sh" && start_point_line T-1 "$1"' "$W/p" "$LOG" 2>&1)" 0

echo "test-start-point: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
