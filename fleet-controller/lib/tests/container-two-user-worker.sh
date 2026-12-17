#!/usr/bin/env bash
# container-two-user-worker.sh — what a worker can read of control's files in
# a deployment with two Linux users (control-enforcement E3, task 4.2).
#
# Run by hand, as root, INSIDE a container of the built two-user image, with
# the environment fleetd has there:
#
#   docker exec -u 0 <container> env FLEET_CONTROL_STATE_DIR=... \
#     FLEET_WORKER_EXCHANGE_DIR=... FLEET_PIPELINE_LOG_DIR=... \
#     bash <fleet-controller>/lib/tests/container-two-user-worker.sh
#
# Not a `test-*.sh`, so no test run starts it. It asks nothing of fleetd and
# starts no worker. It makes one ticket folder in the exchange folder and one
# fence file in the control folder, both of the ticket `ZZCHECK-<pid>`, and
# removes them. Exit 0 all as expected, 1 something is not, 2 cannot run here.
set -uo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FILE=/etc/fleet-controller/deployment.json
TID="ZZCHECK-$$"

stop() {
  echo "container-two-user-worker: $1" >&2
  exit 2
}
[ "$(id -u)" = 0 ] || stop "run it as root"
[ -f "$FILE" ] || stop "no $FILE: not a two-user image"
command -v setpriv >/dev/null || stop "no setpriv"
for name in FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR FLEET_PIPELINE_LOG_DIR; do
  case "${!name:-}" in /?*) ;; *) stop "$name is not set to an absolute path" ;; esac
done
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$FILE" "$1"; }
CONTROL=$(field control_uid) && WORKER=$(field worker_uid) ||
  stop "$FILE has no control_uid or worker_uid"
[ "$CONTROL" != "$WORKER" ] || stop "control and the worker are one user"

as() { # <uid> <cmd...> — as that user, with its own groups
  local uid="$1" gid
  shift
  gid=$(getent passwd "$uid" | cut -d: -f4)
  setpriv --reuid "$uid" --regid "${gid:?no such user}" --init-groups -- "$@"
}
BAD=0
check() { # <what> <yes|no> <cmd...> — may the worker do this?
  local what="$1" want="$2" got=no
  shift 2
  if as "$WORKER" "$@" >/dev/null 2>&1; then got=yes; fi
  if [ "$got" = "$want" ]; then
    echo "ok   $what: $got"
  else
    echo "BAD  $what: $got, expected $want"
    BAD=1
  fi
}

X="$FLEET_WORKER_EXCHANGE_DIR/$TID"
FENCE="$FLEET_CONTROL_STATE_DIR/$TID-fence"
cleanup() {
  rm -rf "${FLEET_WORKER_EXCHANGE_DIR:?}/${TID:?}"
  rm -f "${FLEET_CONTROL_STATE_DIR:?}/${TID:?}-fence"
}
trap cleanup EXIT

# Made by fleetd's own code, as control, with the deployment's own file.
as "$CONTROL" env PYTHONPATH="$ROOT" python3 - "$TID" <<'PY' || stop "control could not place its files"
import os
import sys

from fleetd import assurance, control_state, exchange

tid, state = sys.argv[1], os.environ['FLEET_CONTROL_STATE_DIR']
control_state.open_worker_zones(assurance.load(), state)
assert exchange.prepare(state, tid, 1, strict=True)
exchange.place(state, tid, 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\n',
               '{"answers": []}\n',
               {'change/tasks.md': b'- [ ] 1\n', 'notes.md': b'n\n'})
PY
# shellcheck disable=SC2016
as "$CONTROL" bash -c 'printf "{\"fenced_generation\": 9}\n" >"$1"' - "$FENCE" ||
  stop "control could not write a fence"

echo "== What control placed for the worker: it reads, and cannot change"
ls -laR "$X"
for f in "$TID.facts" answers.json "$TID.plan/change/tasks.md" "$TID.plan/notes.md"; do
  check "read $f" yes cat "$X/$f"
  check "write $f" no bash -c 'printf x >>"$1"' - "$X/$f"
  check "chmod $f" no chmod 666 "$X/$f"
done
check "list the plan" yes ls "$X/$TID.plan/change"
check "a new file in the plan" no touch "$X/$TID.plan/change/new"
check "move the plan" no mv "$X/$TID.plan" "$X/mine"
check "remove the facts" no rm -f "$X/$TID.facts"
check "put a file over the answers" no bash -c 'printf x >"$1/mine" && mv -f "$1/mine" "$1/answers.json"' - "$X"
check "a file of its own beside them" yes bash -c 'printf x >"$1/own"' - "$X"

echo "== What the worker's scripts read of it"
LIB=""
for dir in "${FLEET_SCRIPT_ROOT:+$FLEET_SCRIPT_ROOT/lib}" "$ROOT/../ticket-auto-pipeline/lib"; do
  [ -n "$dir" ] && [ -f "$dir/control-facts.sh" ] && LIB="$dir" && break
done
[ -n "$LIB" ] || stop "ticket-auto-pipeline/lib not found"
managed=no
[ "$(field managed)" != True ] || managed=yes
# shellcheck disable=SC2016
check "the plan's copy is taken as control's (managed only)" "$managed" \
  env FLEET_CONTROL_FACTS_DIR="$X" bash -c 'source "$1/control-facts.sh" && control_plan_copy "$2"' - "$LIB" "$TID"

echo "== Control's own folder: closed. None of these is needed by a worker"
check "open the control folder" no ls "$FLEET_CONTROL_STATE_DIR"
check "read the fence" no cat "$FENCE"
for f in "$FLEET_CONTROL_STATE_DIR"/fleet-state.db "$FLEET_CONTROL_STATE_DIR"/*-run.json \
  "$FLEET_CONTROL_STATE_DIR"/*-contract.json "$FLEET_CONTROL_STATE_DIR"/control-facts.on \
  "$FLEET_CONTROL_STATE_DIR"/ticket-facts; do
  [ ! -e "$f" ] || check "read ${f##*/}" no ls -d "$f"
done
# A fence the worker cannot read is "unfenced" for its scripts: no error, and
# a late worker is stopped by fleetd (the spawner), not by this check.
# shellcheck disable=SC2016
said=$(as "$WORKER" env FLEET_GENERATION=1 bash -c '
  source "$1/fence-check.sh" 2>/dev/null
  check_generation_fence "$2" 1 "$3" >/dev/null 2>&1
  echo "rc=$? ${FENCE_CHECK_STATUS:-}"' - "$LIB" "$TID" "$FLEET_CONTROL_STATE_DIR")
echo "     fence-check.sh in a worker: $said"
[ "$said" = "rc=0 unfenced" ] || BAD=1

[ "$BAD" = 0 ] && echo "all as expected" || echo "NOT as expected, see BAD above"
exit "$BAD"
