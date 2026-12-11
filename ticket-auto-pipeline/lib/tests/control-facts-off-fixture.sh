#!/usr/bin/env bash
# control-facts-off-fixture.sh — shared plumbing for the frozen fixtures of
# control-recorded-facts slice 0 (not a test; sourced by the
# test-control-facts-off-*.sh files).
#
# Each fixture records what a pipeline script does today, on main, before any
# caller learns about control facts. Later slices run the same cases with
# FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset and must get the same
# bytes. So the fixture is evidence of the old behaviour, never computed from
# the code under test.
#
# A test file sets:
#   CFF_NAME     fixture name (a file `<name>` or a folder `<name>/` under
#                fixtures/control-facts-off/)
#   CFF_KIND     file | dir
#   CFF_SOURCES  the scripts (paths relative to the plugin root) whose
#                behaviour is frozen; their sums are kept beside the fixture
#   _cff_record  a function that writes the recording to "$1" (a file or a
#                folder, as CFF_KIND says)
# and then calls `cff_main "$@"`:
#   test-control-facts-off-X.sh            compare with the fixture
#   test-control-facts-off-X.sh --print    print the recording, compare nothing
#   test-control-facts-off-X.sh --record   rewrite the fixture. Refused when a
#       frozen script differs from the one the fixture was recorded from,
#       unless --allow-changed-source is given: recording from changed code
#       freezes the change, not the evidence.
#
# Hermetic: no network (linear_graphql and curl are stubbed to fail), no
# tracker, a private HOME, every path under one scratch folder that is
# replaced by @WS@ in the recording.

CFF_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFF_LIB_DIR="$(cd "$CFF_TESTS_DIR/.." && pwd)"
CFF_PLUGIN_DIR="$(cd "$CFF_LIB_DIR/.." && pwd)"
CFF_FIX_ROOT="$CFF_TESTS_DIR/fixtures/control-facts-off"

# The settings this change adds, and the agent and worker names the
# person-only writers refuse: never inherited by a recording.
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR
unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION
unset FLEET_SCRIPT_ROOT FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
unset LOG_FILE TAP_LOG HB_LOG_FILE TICKET_ID REPOS_ROOT FLEET_STATE_DIR
unset FLEET_PIPELINE_LOG_DIR TICKET_TMP_DIR MERGE_POLICY BASE_BRANCH
export TZ=UTC LC_ALL=C

# cff_home <dir> — a private HOME whose ~/.claude/skills/lib is this
# checkout's lib, except linear-api.sh, which loads the real file and then
# replaces every network call. get_issue / get_comments answer from
# $CFF_ISSUE_JSON / $CFF_COMMENTS_JSON when set, else fail as a fetch
# failure does. A `curl` and a `gh` on PATH fail, so nothing leaves the host.
cff_home() {
  local home="$1" f
  mkdir -p "$home/.claude/skills/lib" "$home/bin"
  for f in "$CFF_LIB_DIR"/*.sh "$CFF_LIB_DIR"/*.md "$CFF_LIB_DIR"/board-drivers; do
    [ -e "$f" ] || continue
    ln -s "$f" "$home/.claude/skills/lib/$(basename "$f")"
  done
  mkdir -p "$home/.claude/skills/ticket-flow"
  ln -s "$CFF_PLUGIN_DIR/skills/ticket-flow/workflow.json" "$home/.claude/skills/ticket-flow/workflow.json"
  rm -f "$home/.claude/skills/lib/linear-api.sh"
  cat >"$home/.claude/skills/lib/linear-api.sh" <<EOF
# Frozen-fixture stub: the real linear-api.sh, network replaced.
source "$CFF_LIB_DIR/linear-api.sh"
linear_graphql() { echo "cff: no network in a frozen-fixture run" >&2; return 1; }
get_issue() {
  [ -n "\${CFF_ISSUE_JSON:-}" ] && [ -f "\$CFF_ISSUE_JSON" ] || return 1
  cat "\$CFF_ISSUE_JSON"
}
get_comments() {
  [ -n "\${CFF_COMMENTS_JSON:-}" ] && [ -f "\$CFF_COMMENTS_JSON" ] || return 1
  cat "\$CFF_COMMENTS_JSON"
}
get_issue_history() { echo '[]'; }
get_me() { echo '{"id":"u-test","name":"Test Person"}'; }
EOF
  printf '#!/bin/sh\necho "cff: no network" >&2\nexit 7\n' >"$home/bin/curl"
  printf '#!/bin/sh\necho "cff: no gh" >&2\nexit 1\n' >"$home/bin/gh"
  chmod +x "$home/bin/curl" "$home/bin/gh"
}

# cff_norm <ws> — stdin to stdout: the scratch path becomes @WS@, ISO
# timestamps @TS@, epoch-like stamps and pids are left to the caller.
cff_norm() {
  local ws="$1"
  sed -e "s#${ws}#@WS@#g" \
    -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\(\.[0-9]*\)\{0,1\}\(Z\|[+-][0-9][0-9]:\{0,1\}[0-9][0-9]\)\{0,1\}/@TS@/g'
}

# cff_json_norm <ws> — like cff_norm, for a JSON file: keys sorted, one line.
cff_json_norm() {
  local ws="$1"
  jq -cS . 2>/dev/null | cff_norm "$ws"
}

# cff_dump_file <label> <path> <ws> — one block per file: a header line and
# the normalised content, or `(absent)`.
cff_dump_file() {
  local label="$1" path="$2" ws="$3"
  printf '## %s\n' "$label"
  if [ -f "$path" ]; then
    case "$path" in
    *.json) cff_json_norm "$ws" <"$path" ;;
    *) cff_norm "$ws" <"$path" ;;
    esac
  else
    printf '(absent)\n'
  fi
}

_cff_sums() {
  local f
  for f in $CFF_SOURCES; do
    printf '%s  %s\n' "$(sha256sum "$CFF_PLUGIN_DIR/$f" | cut -d' ' -f1)" "$f"
  done
}

cff_main() {
  local mode=check allow_changed=false arg
  for arg in "$@"; do
    case "$arg" in
    --record) mode=record ;;
    --print) mode=print ;;
    --allow-changed-source) allow_changed=true ;;
    *)
      echo "Usage: $(basename "$0") [--print | --record [--allow-changed-source]]" >&2
      exit 2
      ;;
    esac
  done
  command -v jq >/dev/null 2>&1 || {
    echo "SKIP: jq not found"
    exit 0
  }

  local fixture="$CFF_FIX_ROOT/$CFF_NAME" sums="$CFF_FIX_ROOT/$CFF_NAME.src.sha256"
  CFF_WORK=$(mktemp -d "${TMPDIR:-/tmp}/cff-$CFF_NAME.XXXXXX")
  CFF_WORK=$(cd "$CFF_WORK" && pwd -P)
  trap 'rm -rf "$CFF_WORK"' EXIT
  local out="$CFF_WORK/out"
  [ "$CFF_KIND" = dir ] && mkdir -p "$out"

  _cff_record "$out" || {
    echo "FAIL: could not record $CFF_NAME"
    exit 1
  }

  case "$mode" in
  print)
    if [ "$CFF_KIND" = dir ]; then
      (cd "$out" && for f in $(find . -type f | sort); do
        printf '=== %s\n' "$f"
        cat "$f"
      done)
    else
      cat "$out"
    fi
    exit 0
    ;;
  record)
    if [ -f "$sums" ] && ! $allow_changed && ! _cff_sums | cmp -s - "$sums"; then
      echo "REFUSED: a frozen script differs from the one the fixture was recorded from:" >&2
      _cff_sums | diff "$sums" - | sed -n 's/^> [0-9a-f]*  /  /p' >&2
      echo "Recording now would freeze the changed behaviour. Pass --allow-changed-source only for a change the fixture is meant to accept." >&2
      exit 1
    fi
    mkdir -p "$CFF_FIX_ROOT"
    rm -rf "$fixture"
    cp -r "$out" "$fixture"
    _cff_sums >"$sums"
    echo "recorded: $fixture"
    exit 0
    ;;
  esac

  if [ ! -e "$fixture" ]; then
    echo "FAIL: fixture missing: $fixture"
    exit 1
  fi
  if diff -r "$fixture" "$out" >"$CFF_WORK/diff" 2>&1; then
    local n
    if [ "$CFF_KIND" = dir ]; then
      n="$(find "$fixture" -type f | wc -l | tr -d ' ') files"
    else
      n="$(grep -vc '^#' "$fixture") rows"
    fi
    echo "PASS: $CFF_NAME matches the frozen recording ($n) with FLEET_CONTROL_FACTS unset"
    echo "ALL PASSED"
    exit 0
  fi
  echo "FAIL: $CFF_NAME differs from the frozen recording (< recorded, > now):"
  head -200 "$CFF_WORK/diff"
  exit 1
}
