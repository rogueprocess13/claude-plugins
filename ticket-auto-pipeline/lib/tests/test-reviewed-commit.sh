#!/usr/bin/env bash
# test-reviewed-commit.sh — reviewed_commit and merge_reviewed_check
# (lib/branch-resolve.sh; merge-at-reviewed-commit, design D3 and D4) on the
# shared fixture logs of fixtures/reviewed-commit/. fleetd's twins answer the
# same rows in fleetd/tests/test_reviewed_commit_parity.py.
# Usage: bash test-reviewed-commit.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FX="$SCRIPT_DIR/fixtures/reviewed-commit"
unset FLEET_CONTROL_FACTS_DIR LOG_FILE TAP_LOG
# shellcheck source=../branch-resolve.sh
source "$LIB_DIR/branch-resolve.sh"
PASS=0
FAIL=0
FILTER="${1:-}"
_run() {
  [ -z "$FILTER" ] || [[ "$1" == *"$FILTER"* ]] || return 0
  if "$1"; then
    echo "PASS: $1"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
  fi
}
A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

test_every_fixture_row() {
  local ok=1 n=0 log repo num want any old got have was
  while IFS=$'\t' read -r log repo num want any old; do
    case "$log" in "" | "#"*) continue ;; esac
    [ "$repo" != - ] || repo=""
    got=$(reviewed_commit "$FX/$log" "$repo" "$num") || got=-
    have=yes
    ! _merge_reviewed_none "$FX/$log" || have=no
    was=no
    ! _merge_reviewed_old_run "$FX/$log" || was=yes
    if [ "$got" != "$want" ] || [ "$have" != "$any" ] || [ "$was" != "$old" ]; then
      echo "  $log $repo $num: want '$want' ($any, old $old), got '$got' ($have, old $was)" >&2
      ok=0
    fi
    n=$((n + 1))
  done <"$FX/expected.tsv"
  [ "$n" -ge 30 ] && [ "$ok" = 1 ]
}

test_check_codes() {
  local ok=1 got
  for got in \
    "ok:$(merge_reviewed_check "$FX/one-record.log" acme/app 12 "$A" main)" \
    "REVIEWED_HEAD_MOVED:$(merge_reviewed_check "$FX/one-record.log" acme/app 12 "$B" main)" \
    "REVIEWED_BASE_MOVED:$(merge_reviewed_check "$FX/one-record.log" acme/app 12 "$A" develop)" \
    "REVIEWED_HEAD_UNREADABLE:$(merge_reviewed_check "$FX/one-record.log" acme/app 12 "" main)" \
    "REVIEWED_HEAD_UNREADABLE:$(merge_reviewed_check "$FX/one-record.log" acme/app 12 "${A^^}" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/before-start.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/other-pr.log" acme/app 12 "$A" main)" \
    "warn-merge:$(merge_reviewed_check "$FX/old-run.log" acme/app 12 "$A" main)" \
    "warn-merge:$(merge_reviewed_check "$FX/version-after-run.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/no-line.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/new-run.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/begin-marker.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/version-change-new.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/version-unreadable.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check "$FX/old-no-run.log" acme/app 12 "$A" main)" \
    "REVIEWED_COMMIT_UNRECORDED:$(merge_reviewed_check /nonexistent acme/app 12 "$A" main)"; do
    [ "${got%%:*}" = "${got#*:}" ] || {
      echo "  want ${got%%:*}, got ${got#*:}" >&2
      ok=0
    }
  done
  merge_reviewed_rereview REVIEWED_HEAD_MOVED && merge_reviewed_rereview REVIEWED_BASE_MOVED &&
    merge_reviewed_rereview REVIEWED_COMMIT_UNRECORDED && ! merge_reviewed_rereview REVIEWED_HEAD_UNREADABLE &&
    ! merge_reviewed_rereview ok && ! merge_reviewed_rereview warn-merge || ok=0
  [ "$ok" = 1 ]
}

# The follow-up release (task 6.8) flips the one value: no line at all is
# then a re-review too.
test_strict_value_rereviews_an_old_log() {
  local got
  got=$(_MERGE_REVIEWED_UNRECORDED=rereview merge_reviewed_check "$FX/old-run.log" acme/app 12 "$A" main)
  [ "$got" = REVIEWED_COMMIT_UNRECORDED ]
}

# Control facts (D7): fleetd's CONTROL_REVIEWED must say the same commit;
# none, `stale`, or an old log with no line: back to review, never warn-merge.
test_control_fact_is_the_stricter() {
  local ok=1 ws got
  ws=$(mktemp -d)
  cp "$FX/one-record.log" "$ws/T-1-pipeline.log"
  cp "$FX/old-run.log" "$ws/T-2-pipeline.log"
  _facts() { printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_REVIEWED=%s\n' "$2" >"$ws/$1.facts"; }
  _facts T-1 "acme/app#12:$A:main"
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-1-pipeline.log" acme/app 12 "$A" main T-1 2>/dev/null)
  [ "$got" = ok ] || ok=0
  _facts T-1 "acme/app#12:stale"
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-1-pipeline.log" acme/app 12 "$A" main T-1 2>/dev/null)
  [ "$got" = REVIEWED_HEAD_MOVED ] || ok=0
  _facts T-1 "acme/app#12:$B:main"
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-1-pipeline.log" acme/app 12 "$A" main T-1 2>/dev/null)
  [ "$got" = REVIEWED_HEAD_MOVED ] || ok=0
  _facts T-1 ""
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-1-pipeline.log" acme/app 12 "$A" main 2>/dev/null)
  [ "$got" = REVIEWED_HEAD_MOVED ] || ok=0
  rm -f "$ws/T-1.facts"
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-1-pipeline.log" acme/app 12 "$A" main T-1 2>/dev/null)
  [ "$got" = REVIEWED_HEAD_MOVED ] || ok=0
  _facts T-2 ""
  got=$(FLEET_CONTROL_FACTS_DIR="$ws" merge_reviewed_check "$ws/T-2-pipeline.log" acme/app 12 "$A" main T-2 2>/dev/null)
  [ "$got" = REVIEWED_COMMIT_UNRECORDED ] || ok=0
  rm -rf "$ws"
  [ "$ok" = 1 ]
}

# Step 3 of the PR review writes the `begin` marker right after the line
# that starts the review run, so a run whose record step fails is never
# taken for an old log (D1 option A).
test_step3_writes_the_begin_marker() {
  local skill="$LIB_DIR/../skills/ticket-pr-review/SKILL.md"
  grep -A1 -x 'bash ~/.claude/skills/lib/plog.sh PR-REVIEW find-pr start "Finding PR"' "$skill" |
    grep -qx 'bash ~/.claude/skills/lib/plog.sh META pr-reviewed info begin'
}

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do _run "$t"; done
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
