#!/usr/bin/env bash
# run-tests.sh — run the plugin's test commands.
#
# scripts/test-commands.txt holds one command per line. Each runs from the
# repository root with ROOT set to that folder, stdin from /dev/null and its
# output in its own log file. Failed commands are named at the end, with the
# last lines of their logs.
#
# Usage: run-tests.sh [--list] [--shard K/N] [PATH...]
#   --list        print the commands this run would start and exit
#   --shard K/N   run only every Nth command, starting at the Kth (1-based)
#   PATH...       run only the commands that name one of these test files
#   TEST_JOBS     commands at once (default: nproc)
#   TEST_TIMEOUT  seconds per command (default: 1800)
#   TEST_LOG_DIR  where the logs go (default: a new temporary folder)
#
# Exit codes: 0 all passed, 1 at least one failed, 2 usage or no command.
set -euo pipefail

usage() {
  echo "usage: run-tests.sh [--list] [--shard K/N] [PATH...]" >&2
  exit 2
}

LIST=0
SHARD=""
ONLY=()
while [ "$#" -gt 0 ]; do
  case "$1" in
  --list) LIST=1 ;;
  --shard)
    [ "$#" -ge 2 ] || usage
    SHARD="$2"
    shift
    ;;
  -*) usage ;;
  *) ONLY+=("$1") ;;
  esac
  shift
done

SHARD_K=1
SHARD_N=1
if [ -n "$SHARD" ]; then
  [[ "$SHARD" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || usage
  SHARD_K=${BASH_REMATCH[1]}
  SHARD_N=${BASH_REMATCH[2]}
  [ "$SHARD_K" -le "$SHARD_N" ] || usage
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT
cd "$ROOT"
COMMANDS="$ROOT/scripts/test-commands.txt"
[ -f "$COMMANDS" ] || {
  echo "run-tests.sh: no $COMMANDS" >&2
  exit 2
}

CMDS=()
n=0
while IFS= read -r cmd || [ -n "$cmd" ]; do
  case "$cmd" in '' | '#'*) continue ;; esac
  if [ "${#ONLY[@]}" -gt 0 ]; then
    keep=0
    for p in "${ONLY[@]}"; do
      case " $cmd " in *" $p "*) keep=1 ;; esac
    done
    [ "$keep" -eq 1 ] || continue
  fi
  n=$((n + 1))
  [ $(((n - 1) % SHARD_N)) -eq $((SHARD_K - 1)) ] || continue
  CMDS+=("$cmd")
done <"$COMMANDS"

if [ "${#CMDS[@]}" -eq 0 ]; then
  echo "run-tests.sh: no test command selected" >&2
  exit 2
fi
if [ "$LIST" -eq 1 ]; then
  printf '%s\n' "${CMDS[@]}"
  exit 0
fi

JOBS="${TEST_JOBS:-$(nproc 2>/dev/null || echo 2)}"
TIMEOUT="${TEST_TIMEOUT:-1800}"
LOG_DIR="${TEST_LOG_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/run-tests.XXXXXX")}"
mkdir -p "$LOG_DIR"
echo "run-tests.sh: ${#CMDS[@]} command(s), $JOBS at once, logs in $LOG_DIR"

# One command: its log is <index>.log and its exit code <index>.rc. A test
# must not see the session that started the run.
_one() {
  local i="$1" cmd="$2" rc=0
  # trust-ok: the text is a line of this repository's own scripts/test-commands.txt
  env -u CLAUDE_CODE_SESSION_ID timeout "$TIMEOUT" bash -c "$cmd" \
    >"$LOG_DIR/$i.log" 2>&1 </dev/null || rc=$?
  echo "$rc" >"$LOG_DIR/$i.rc"
  if [ "$rc" -eq 0 ]; then echo "PASS  $cmd"; else echo "FAIL  $cmd (exit $rc)"; fi
}

i=0
for cmd in "${CMDS[@]}"; do
  i=$((i + 1))
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n || true; done
  _one "$i" "$cmd" &
done
wait

FAILED=0
i=0
for cmd in "${CMDS[@]}"; do
  i=$((i + 1))
  rc=$(cat "$LOG_DIR/$i.rc" 2>/dev/null || echo 1)
  [ "$rc" -eq 0 ] && continue
  FAILED=$((FAILED + 1))
  echo
  echo "=== FAIL (exit $rc): $cmd"
  tail -n 40 "$LOG_DIR/$i.log" || true
done

echo
echo "run-tests.sh: $((${#CMDS[@]} - FAILED)) passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
