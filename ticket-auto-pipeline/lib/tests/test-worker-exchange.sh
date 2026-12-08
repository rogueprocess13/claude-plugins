#!/usr/bin/env bash
# test-worker-exchange.sh — the worker side of the exchange directory
# (control-state-split): lib/spawn-helper.sh's stop files and background
# ledger, and lib/fence-check.sh, with and without FLEET_WORKER_EXCHANGE_DIR.
#
# Without the setting every path is the one built before. With it (fleetd
# sets it, absolute, for a worker when its control directory is set) the stop
# files and the ledger are in <exchange root>/<tid>/ under short names, and
# the fence is still read from FLEET_STATE_DIR.
# Each case runs in a subshell with its own temporary directory.
# Usage: bash test-worker-exchange.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if ("$@") 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_eq() {
  [ "$1" = "$2" ] || {
    echo "want [$2] got [$1]" >&2
    exit 1
  }
}

_sandbox() {
  R=$(cd "$(mktemp -d)" && pwd -P)
  mkdir -p "$R/state" "$R/ctl" "$R/xch" "$R/tmp"
  unset FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
  unset FLEET_PIPELINE_LOG_DIR FLEETD_WORKSPACE REPOS_ROOT
  export TICKET_TMP_DIR="$R/tmp" TICKET_ID="T-1"
  cd "$R"
  trap 'rm -rf "$R"' EXIT
}

_load() {
  # shellcheck source=/dev/null
  source "$LIB_DIR/spawn-helper.sh"
}

test_without_the_setting_the_paths_are_the_old_ones() {
  _sandbox
  export FLEET_STATE_DIR="$R/state"
  _load
  _eq "$(_worker_stop_file pinger)" "$R/state/ticket-auto-T-1-pinger-stop"
  _eq "$(_worker_stop_file watchdog)" "$R/state/ticket-auto-T-1-watchdog-stop"
  _eq "$(_worker_bg_ledger)" "$R/state/ticket-auto-T-1-bgpids.txt"
  if _worker_exchange_dir >/dev/null; then exit 1; fi
  [ -z "$(ls -A "$R/xch")" ]
}

test_a_relative_setting_is_not_used() {
  _sandbox
  export FLEET_STATE_DIR="$R/state" FLEET_WORKER_EXCHANGE_DIR="xch"
  _load
  _eq "$(_worker_stop_file pinger)" "$R/state/ticket-auto-T-1-pinger-stop"
  _eq "$(_worker_bg_ledger)" "$R/state/ticket-auto-T-1-bgpids.txt"
}

test_with_the_setting_the_files_are_in_the_tickets_exchange_dir() {
  _sandbox
  export FLEET_STATE_DIR="$R/ctl" FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch/"
  _load
  _eq "$(_worker_exchange_dir)" "$R/xch/T-1"
  _eq "$(_worker_stop_file pinger)" "$R/xch/T-1/pinger-stop"
  _eq "$(_worker_stop_file watchdog)" "$R/xch/T-1/watchdog-stop"
  _eq "$(_worker_bg_ledger)" "$R/xch/T-1/bgpids.txt"
  _eq "$(_worker_bg_ledger T-2)" "$R/xch/T-2/bgpids.txt"
  # The directory exists after the first use; nothing is in the control dir.
  [ -d "$R/xch/T-1" ] && [ -z "$(ls -A "$R/ctl")" ]
}

# The exchange setting alone is not read: fleetd reads the exchange directory
# only with its control directory set, so a lone setting would put the files
# where nothing looks.
test_the_exchange_setting_alone_is_not_read() {
  _sandbox
  export FLEET_STATE_DIR="$R/state" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _load
  if _worker_exchange_dir >/dev/null; then exit 1; fi
  _eq "$(_worker_bg_ledger)" "$R/state/ticket-auto-T-1-bgpids.txt"
  case "$(_worker_stop_file pinger)" in "$R/xch"*) exit 1 ;; esac
  export FLEET_CONTROL_STATE_DIR="relative"
  if _worker_exchange_dir >/dev/null; then exit 1; fi
  [ -z "$(ls -A "$R/xch")" ]
}

# The path fleet-intervene.sh touches is the path the worker watches.
test_the_worker_and_the_fleet_script_agree() {
  _sandbox
  local cfg="$LIB_DIR/../../fleet-controller/lib/fleet-config.sh"
  [ -f "$cfg" ] || exit 0
  export FLEET_STATE_DIR="$R/ctl" FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _load
  # shellcheck source=/dev/null
  source "$cfg"
  _eq "$(_worker_stop_file pinger)" "$(_fleet_stop_file T-1 pinger "$R/state")"
  _eq "$(_worker_stop_file watchdog)" "$(_fleet_stop_file T-1 watchdog "$R/state")"
}

test_a_stop_file_path_is_never_empty() {
  _sandbox
  _load
  # The canonical constructor fails (control set, exchange unusable): the
  # worker still gets a path, so its watcher has something to watch.
  _worker_config_sh="stub"
  _fleet_stop_file() { return 1; }
  local got
  got=$(_worker_stop_file pinger)
  [ -n "$got" ] || exit 1
  case "$got" in */ticket-auto-T-1-pinger-stop) ;; *) exit 1 ;; esac
}

test_an_id_that_is_not_a_ticket_id_gets_no_exchange_dir() {
  _sandbox
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _load
  local bad
  for bad in ".." "a/b" "."; do
    if _worker_exchange_dir "$bad" >/dev/null; then exit 1; fi
  done
  [ -z "$(ls -A "$R/xch")" ]
}

test_the_fence_is_read_from_the_state_dir_with_the_setting() {
  _sandbox
  export FLEET_STATE_DIR="$R/ctl" FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch" FLEET_FENCE_ENFORCE=true
  # shellcheck source=/dev/null
  source "$LIB_DIR/fence-check.sh"
  printf '{"fenced_generation": 5}\n' >"$R/ctl/T-1-fence"
  local rc=0
  check_generation_fence T-1 4 "$R/ctl" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || exit 1
  rc=0
  check_generation_fence T-1 6 "$R/ctl" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ]
}

FILTER="${1:-}"
for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
  if [ -z "$FILTER" ] || [[ "$t" == *"$FILTER"* ]]; then
    _run "$t" "$t"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
