#!/usr/bin/env bash
# test-script-root-path-rule.sh — the path rule that ticket-auto-pipeline's
# fence-check.sh and spawn-helper.sh hold in line for a copy run from the
# script root is the rule of fleet-controller's fleet-config.sh.
#
# Run from FLEET_SCRIPT_ROOT the two files source no fleet-config.sh; they
# name the fence file, the worker state folder and the stop files themselves.
# Run from a checkout they source fleet-controller's real fleet-config.sh and
# call _fleet_fence_file, _fleet_state_dir and _fleet_stop_file. Nothing else
# holds the two texts equal, so this test runs both over one table of
# settings and fails on any difference:
#
#   reference   this checkout's ticket-auto-pipeline/lib, which finds the
#               real fleet-controller/lib/fleet-config.sh beside it;
#   root run    a copy of that lib in <root>/lib with FLEET_SCRIPT_ROOT set
#               to <root>, and no fleet-controller beside it.
#
# Compared per row: the fence file check_generation_fence reads,
# _worker_state_dir, and _worker_stop_file for pinger and watchdog.
# Rows: FLEET_CONTROL_STATE_DIR unset, empty, absolute, with trailing
# slashes, relative, "/"; FLEET_STATE_DIR unset, empty, absolute, relative;
# FLEET_WORKER_EXCHANGE_DIR unset, absolute, relative; the caller's state
# dir empty or absolute; FLEET_PIPELINE_LOG_DIR unset or absolute.
#
# It lives in scripts/tests because it needs both plugins' files; a change
# to either plugin runs it (scripts/select-tests.sh: both plugins have the
# `scripts` group in DEPENDENTS).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PIPELINE_LIB="$REPO/ticket-auto-pipeline/lib"
FLEET_CONFIG="$REPO/fleet-controller/lib/fleet-config.sh"

fails=0
fail() {
  echo "FAIL: $*"
  fails=$((fails + 1))
}

for f in "$PIPELINE_LIB/fence-check.sh" "$PIPELINE_LIB/spawn-helper.sh" "$FLEET_CONFIG"; do
  [ -f "$f" ] || {
    echo "FAIL: not found: $f"
    exit 1
  }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/srpr.XXXXXX")"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root/lib" "$WORK/home" "$WORK/cwd" "$WORK/x"
mkdir -m 700 "$WORK/tmp"
cp "$PIPELINE_LIB"/*.sh "$WORK/root/lib/"
[ ! -e "$WORK/fleet-controller" ] || fail "setup: a fleet-controller folder is beside the root"

# The probe: prints the four paths, and whether fleet-config.sh was sourced.
# The fence file is read from the function's own trace, so the path is the
# one the function used, not a second computation.
cat >"$WORK/probe.sh" <<'EOF'
lib="$1"
caller="$2"
cd "$3" || exit 9
fence=$(
  source "$lib/log-dir.sh" 2>/dev/null
  source "$lib/fence-check.sh"
  {
    set -x
    check_generation_fence "$TICKET_ID" "" "$caller"
    set +x
  } 2>&1 | grep -E '^\++ _fence_file=' | tail -1 | sed -E 's/^\++ _fence_file=//'
)
echo "fence=$fence"
(
  source "$lib/spawn-helper.sh" 2>/dev/null
  echo "state=$(_worker_state_dir)"
  echo "pinger=$(_worker_stop_file pinger)"
  echo "watchdog=$(_worker_stop_file watchdog)"
  if declare -f _fleet_state_dir >/dev/null 2>&1; then echo "config=sourced"; else echo "config=none"; fi
)
EOF

UNSET="<unset>"
# probe <lib> <caller> [NAME=value...]
probe() {
  local lib="$1" caller="$2"
  shift 2
  env -i PATH="$PATH" HOME="$WORK/home" LANG=C TICKET_TMP_DIR="$WORK/tmp" TICKET_ID=T-1 "$@" \
    bash "$WORK/probe.sh" "$lib" "$caller" "$WORK/cwd" 2>&1 </dev/null
}

n=0
shown=0
for control in "$UNSET" "" "/abs/c" "/abs/c///" "rel/c" "/"; do
  for state in "$UNSET" "" "/abs/s" "rel/s"; do
    for exchange in "$UNSET" "$WORK/x" "rel/x"; do
      for caller in "" "/caller/dir"; do
        for logdir in "$UNSET" "/abs/logs"; do
          names=()
          [ "$control" = "$UNSET" ] || names+=("FLEET_CONTROL_STATE_DIR=$control")
          [ "$state" = "$UNSET" ] || names+=("FLEET_STATE_DIR=$state")
          [ "$exchange" = "$UNSET" ] || names+=("FLEET_WORKER_EXCHANGE_DIR=$exchange")
          [ "$logdir" = "$UNSET" ] || names+=("FLEET_PIPELINE_LOG_DIR=$logdir")
          row="control=[$control] state=[$state] exchange=[$exchange] caller=[$caller] logdir=[$logdir]"
          want="$(probe "$PIPELINE_LIB" "$caller" "${names[@]}")"
          got="$(probe "$WORK/root/lib" "$caller" "${names[@]}" "FLEET_SCRIPT_ROOT=$WORK/root")"
          n=$((n + 1))
          # Each side must be what its name says, or the row shows nothing.
          case "$want" in *"config=sourced") ;; *) fail "$row: the reference did not source fleet-config.sh: $want" ;; esac
          case "$got" in *"config=none") ;; *) fail "$row: the root run sourced a fleet-config.sh: $got" ;; esac
          case "$want" in fence=?*) ;; *) fail "$row: the reference printed no fence file: $want" ;; esac
          case "$got" in fence=?*) ;; *) fail "$row: the root run printed no fence file: $got" ;; esac
          if [ "${want%config=*}" != "${got%config=*}" ]; then
            fail "$row: the in-line rule differs from fleet-config.sh (< fleet-config.sh, > in line)"
            diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") | sed 's/^/    /'
          fi
          if [ "$shown" -lt 2 ] && [ "$control" = "/abs/c///" ]; then
            shown=$((shown + 1))
            echo "sample: $row"
            printf '%s\n' "$got" | sed 's/^/    /'
          fi
        done
      done
    done
  done
done
[ "$n" -eq 288 ] || fail "$n rows ran, 288 expected"

# The rows are not all one answer: the table tells the settings apart.
a="$(probe "$WORK/root/lib" "" "FLEET_SCRIPT_ROOT=$WORK/root" FLEET_STATE_DIR=/abs/s)"
b="$(probe "$WORK/root/lib" "" "FLEET_SCRIPT_ROOT=$WORK/root" FLEET_STATE_DIR=/abs/s FLEET_CONTROL_STATE_DIR=/abs/c/)"
case "$a" in *"fence=/abs/s/T-1-fence"*"state=/abs/s"*) ;; *) fail "FLEET_STATE_DIR alone is not the fence and state folder: $a" ;; esac
case "$b" in *"fence=/abs/c/T-1-fence"*"state=/abs/c"*) ;; *) fail "an absolute control directory does not win, trailing slash dropped: $b" ;; esac

if [ "$fails" -eq 0 ]; then
  echo "PASS: $n rows: fence file, worker state folder and two stop files are the same from fleet-config.sh and from the in-line rule"
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
