#!/usr/bin/env bash
# test-autonomy.sh — unit tests for lib/autonomy.sh, the one reader of a
# ticket's autonomy mode (auto-mode-no-complexity-hold, design D1): the
# strictest META|autonomy line in the pipeline log wins, so a line appended
# later can tighten a ticket and never loosen it.
# Usage: bash test-autonomy.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$LIB_DIR/autonomy.sh"

PASS=0
FAIL=0
FILTER="${1:-}"

_run() {
  local name="$1"
  [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  if "$name" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_ws=$(mktemp -d)
trap 'rm -rf "$_ws"' EXIT
_n=0

# _log <mode>... — a pipeline log with one META|autonomy line per argument,
# in order, between ordinary lines. Prints its path.
_log() {
  _n=$((_n + 1))
  local f="$_ws/TEST-$_n-pipeline.log" m
  echo '2026-01-01T00:00:00Z|META|schema|info|1' >"$f"
  for m in "$@"; do
    printf '2026-01-01T00:00:01Z|META|autonomy|info|%s\n' "$m" >>"$f"
    echo '2026-01-01T00:00:02Z|APPRAISE|appraise|done|ok' >>"$f"
  done
  echo "$f"
}

# _eff <expected> <mode>... — the function and the CLI both give <expected>.
_eff() {
  local want="$1" f got cli
  shift
  f=$(_log "$@")
  got=$(autonomy_effective "$f")
  cli=$(bash "$LIB_DIR/autonomy.sh" effective "$f")
  [ "$got" = "$want" ] && [ "$cli" = "$want" ] || {
    echo "modes [$*]: expected $want, got function=$got cli=$cli"
    return 1
  }
}

test_single_line_is_returned() {
  _eff auto auto && _eff semi-auto semi-auto && _eff manual manual
}

# Scenario "A later looser line changes nothing".
test_later_looser_line_changes_nothing() {
  _eff semi-auto semi-auto auto &&
    _eff manual manual auto &&
    _eff manual manual semi-auto &&
    _eff manual manual semi-auto auto
}

# Scenario "A later stricter line tightens the mode".
test_later_stricter_line_tightens() {
  _eff manual auto manual &&
    _eff semi-auto auto semi-auto &&
    _eff manual semi-auto manual &&
    _eff manual auto semi-auto manual
}

# An agent appends META|autonomy|info|auto after the real line: nothing gained.
test_forged_trailing_auto_gains_nothing() {
  _eff semi-auto semi-auto auto &&
    _eff semi-auto auto semi-auto auto &&
    _eff semi-auto semi-auto auto auto auto &&
    _eff manual manual auto auto
}

test_repeated_same_mode() {
  _eff auto auto auto auto && _eff semi-auto semi-auto semi-auto
}

# Scenario "No line or no log".
test_no_line_is_manual() {
  local f="$_ws/noline.log"
  printf '2026-01-01T00:00:00Z|META|schema|info|1\n2026-01-01T00:00:01Z|GATE|gate|start|\n' >"$f"
  [ "$(autonomy_effective "$f")" = "manual" ] &&
    [ "$(bash "$LIB_DIR/autonomy.sh" effective "$f")" = "manual" ]
}
test_empty_log_is_manual() {
  local f="$_ws/empty.log"
  : >"$f"
  [ "$(autonomy_effective "$f")" = "manual" ]
}
test_missing_log_is_manual() {
  [ "$(autonomy_effective "$_ws/no-such.log")" = "manual" ] &&
    [ "$(autonomy_effective "")" = "manual" ] &&
    [ "$(autonomy_effective)" = "manual" ] &&
    [ "$(autonomy_effective "$_ws")" = "manual" ] &&
    [ "$(bash "$LIB_DIR/autonomy.sh" effective "$_ws/no-such.log")" = "manual" ]
}
test_unreadable_log_is_manual() {
  local f
  f=$(_log auto)
  chmod 000 "$f"
  local got
  got=$(autonomy_effective "$f")
  chmod 600 "$f"
  # root reads any file: the case cannot be made there.
  [ "$(id -u)" = "0" ] || [ "$got" = "manual" ]
}

# An unknown value is manual, alone or beside a real line, wherever it stands.
test_garbage_value_is_manual() {
  _eff manual garbage &&
    _eff manual "" &&
    _eff manual AUTO &&
    _eff manual Auto &&
    _eff manual "auto-ish" &&
    _eff manual "semi" &&
    _eff manual "auto extra" &&
    _eff manual " auto" &&
    _eff manual auto garbage &&
    _eff manual garbage auto &&
    _eff manual semi-auto "" auto
}

# A pipe in the value: more fields, never one of the three words.
test_pipe_in_value_is_manual() {
  _eff manual "auto|x" &&
    _eff manual "auto|" &&
    _eff manual "manual|auto" &&
    _eff manual "|auto" &&
    _eff manual auto "auto|semi-auto"
}

# Trailing blanks and a CR are not part of the value.
test_trailing_blank_and_cr_are_ignored() {
  local f="$_ws/crlf.log"
  printf '2026-01-01T00:00:01Z|META|autonomy|info|auto\r\n' >"$f"
  [ "$(autonomy_effective "$f")" = "auto" ] || return 1
  printf '2026-01-01T00:00:01Z|META|autonomy|info|semi-auto \t\n' >"$f"
  [ "$(autonomy_effective "$f")" = "semi-auto" ]
}

# Only ISO|META|autonomy|info|<mode> counts: not another status, another
# step, the mode-change line, or the words inside another line's message.
test_only_the_autonomy_info_line_counts() {
  local f="$_ws/others.log"
  cat >"$f" <<'LOGEOF'
2026-01-01T00:00:00Z|META|autonomy|info|auto
2026-01-01T00:00:01Z|META|mode-change|warn|manual (was auto)
2026-01-01T00:00:02Z|META|autonomy|warn|manual
2026-01-01T00:00:03Z|GATE|autonomy|info|manual
2026-01-01T00:00:04Z|META|note|info|META|autonomy|info|manual
2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: pipeline autonomy=manual requires human merge
LOGEOF
  [ "$(autonomy_effective "$f")" = "auto" ] || return 1
  # ...and a line that only mentions `auto` records no mode at all.
  printf '2026-01-01T00:00:04Z|META|note|info|META|autonomy|info|auto\n' >"$f"
  [ "$(autonomy_effective "$f")" = "manual" ] && ! autonomy_recorded "$f"
}

test_recorded() {
  local f
  f=$(_log auto)
  autonomy_recorded "$f" || return 1
  f=$(_log garbage)
  autonomy_recorded "$f" || return 1
  f=$(_log)
  ! autonomy_recorded "$f" && ! autonomy_recorded "$_ws/no-such.log" && ! autonomy_recorded ""
}

test_rank_and_stricter() {
  [ "$(autonomy_rank auto)" = "0" ] && [ "$(autonomy_rank semi-auto)" = "1" ] &&
    [ "$(autonomy_rank manual)" = "2" ] && [ "$(autonomy_rank garbage)" = "2" ] &&
    [ "$(autonomy_rank "")" = "2" ] &&
    autonomy_stricter manual auto && autonomy_stricter manual semi-auto &&
    autonomy_stricter semi-auto auto &&
    ! autonomy_stricter auto semi-auto && ! autonomy_stricter auto manual &&
    ! autonomy_stricter semi-auto manual && ! autonomy_stricter auto auto &&
    ! autonomy_stricter manual manual && autonomy_stricter garbage auto
}

test_always_prints_one_word_and_returns_zero() {
  local f out rc=0
  f=$(_log auto semi-auto)
  out=$(autonomy_effective "$f") || rc=$?
  [ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || return 1
  rc=0
  out=$(autonomy_effective "$_ws/no-such.log") || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "manual" ]
}

# Sourcing the file must not switch on errexit or nounset in the caller.
test_sourcing_sets_no_shell_options() {
  local out
  out=$(bash -c 'source "$1"; false; echo "${UNSET_VAR_X}ok"' _ "$LIB_DIR/autonomy.sh" 2>&1)
  [ "$out" = "ok" ]
}

test_cli_usage_errors() {
  local rc=0
  bash "$LIB_DIR/autonomy.sh" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$LIB_DIR/autonomy.sh" effective >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$LIB_DIR/autonomy.sh" strictest x >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$LIB_DIR/autonomy.sh" effective a b >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
}

for t in \
  test_single_line_is_returned \
  test_later_looser_line_changes_nothing \
  test_later_stricter_line_tightens \
  test_forged_trailing_auto_gains_nothing \
  test_repeated_same_mode \
  test_no_line_is_manual \
  test_empty_log_is_manual \
  test_missing_log_is_manual \
  test_unreadable_log_is_manual \
  test_garbage_value_is_manual \
  test_pipe_in_value_is_manual \
  test_trailing_blank_and_cr_are_ignored \
  test_only_the_autonomy_info_line_counts \
  test_recorded \
  test_rank_and_stricter \
  test_always_prints_one_word_and_returns_zero \
  test_sourcing_sets_no_shell_options \
  test_cli_usage_errors; do
  _run "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
